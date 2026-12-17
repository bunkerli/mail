#!/usr/bin/env python3
"""Runs a throwaway Stalwart server for Bunkerli Mail's live tests.

    scripts/test_server.py start   Start from scratch, replacing any earlier test server
    scripts/test_server.py seed [n]  Add sample mail, and n plain messages (default 2,000)
    scripts/test_server.py encrypt   Remake the samples in Tests/Samples that Stalwart itself encrypts
    scripts/test_server.py stop    Delete it and everything in it

It's reachable only from this machine. Passwords are random for every start, and are written to
.test-server.json, which git ignores and the tests read.
"""
import base64, email.message, email.policy, email.utils, json, pathlib, re, secrets, struct, subprocess, sys, time, urllib.request, zlib

IMAGE = "stalwartlabs/stalwart:v1.3.0-alpine@sha256:168a4ce72c244ebf7ce529c0b5bc620af21001676ea904d8f3cebc88bf970959"
NAME = "bunkerli-test-stalwart"
PORT = 18080
IMAP_PORT, SMTP_PORT = 18993, 18465
URL = f"http://127.0.0.1:{PORT}"
DOMAIN = "bunkerli.test"
CONFIG = pathlib.Path(__file__).resolve().parent.parent / ".test-server.json"
SAMPLES = CONFIG.parent / "Tests/Samples"
SECURE_SAMPLES = ["pgp-encrypted-signed.eml", "pgp-signed.eml", "smime-encrypted-signed.eml", "pgp-other-key.eml", "stalwart-pgp.eml"]


def docker(*args, check=True):
    return subprocess.run(["docker", *args], check=check, capture_output=True, text=True)


def call(user, password, method, args):
    body = {"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:stalwart:jmap"], "methodCalls": [[method, args, "0"]]}
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    request = urllib.request.Request(
        URL + "/jmap/", json.dumps(body).encode(),
        {"Authorization": "Basic " + auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        name, result, _ = json.load(response)["methodResponses"][0]
    problems = name == "error" or result.get("notCreated") or result.get("notUpdated")
    if problems:
        sys.exit(f"{method} failed: {json.dumps(result)}")
    return result


def wait_until_up():
    for _ in range(120):
        try:
            # Without sign-in, Stalwart answers with a session that has no accounts.
            urllib.request.urlopen(URL + "/jmap/session", timeout=2).close()
            return
        except OSError:
            pass
        time.sleep(0.5)
    sys.exit("The server didn't come up:\n" + docker("logs", "--tail", "20", NAME, check=False).stdout)


def start():
    stop()
    docker("run", "-d", "--init", "--name", NAME, "-p", f"127.0.0.1:{PORT}:8080",
           "-p", f"127.0.0.1:{IMAP_PORT}:993", "-p", f"127.0.0.1:{SMTP_PORT}:465",
           "-e", f"STALWART_PUBLIC_URL={URL}", IMAGE)
    wait_until_up()
    logs = docker("logs", NAME)
    setup_password = re.search(r"^\s*password:\s*(\S+)", logs.stdout + logs.stderr, re.M).group(1)
    admin = call("admin", setup_password, "x:Bootstrap/set", {"update": {"singleton": {
        "defaultHostname": "mail." + DOMAIN, "defaultDomain": DOMAIN,
        "requestTlsCertificate": False, "generateDkimKeys": False}}})["updated"]["singleton"]
    docker("restart", NAME)
    wait_until_up()

    login = (admin["username"], admin["secret"])
    # Repeated test runs use up the default limits: 1,000 uploads an hour, 1,000 requests a minute,
    # 100 failed sign-ins a day before the address is banned, and 25 messages an hour to one address.
    for name, settings in {
        "Jmap": {"maxUploadCount": 10_000_000, "uploadQuota": 10**12},
        "Http": {"rateLimitAuthenticated": None, "rateLimitAnonymous": None},
        "Security": {"authBanRate": None},
    }.items():
        call(*login, f"x:{name}/set", {"update": {"singleton": settings}})
    throttles = call(*login, "x:MtaInboundThrottle/get", {"ids": None})["list"]
    call(*login, "x:MtaInboundThrottle/set", {"destroy": [throttle["id"] for throttle in throttles]})
    call(*login, "x:Action/set", {"create": {"reload": {"@type": "ReloadSettings"}}})
    domain = call(*login, "x:Domain/get", {"ids": None})["list"][0]["id"]
    password, second = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
    call(*login, "x:Account/set", {"create": {"test": {
        "@type": "User", "name": "tester", "domainId": domain,
        "credentials": {"0": {"@type": "Password", "secret": password}},
        "aliases": {"0": {"name": "sales", "domainId": domain}}}}})
    # Another account, to see how several look together.
    call(*login, "x:Account/set", {"create": {"second": {
        "@type": "User", "name": "studio", "domainId": domain, "credentials": {"0": {"@type": "Password", "secret": second}}}}})
    CONFIG.touch(mode=0o600)
    CONFIG.write_text(json.dumps(
        {"url": URL + "/jmap/session", "user": "tester@" + DOMAIN, "password": password,
         "user2": "studio@" + DOMAIN, "password2": second, "imapPort": IMAP_PORT, "smtpPort": SMTP_PORT, "cacheKey": base64.b64encode(secrets.token_bytes(32)).decode()}))
    print(f"Stalwart is running at {URL}. Run the live tests with: swift test --filter Live")


def authorization(login):
    return {"Authorization": "Basic " + base64.b64encode(":".join(login).encode()).decode()}


def mail_account(config):
    request = urllib.request.Request(config["url"], headers=authorization((config["user"], config["password"])))
    return json.load(urllib.request.urlopen(request))["primaryAccounts"]["urn:ietf:params:jmap:mail"]


def upload_bytes(login, account, data):
    request = urllib.request.Request(
        f"{URL}/jmap/upload/{account}/", data, authorization(login) | {"Content-Type": "message/rfc822"})
    return json.load(urllib.request.urlopen(request))["blobId"]


def encrypt():
    """Turns on encryption at rest for a moment, with the sample keys, and saves what Stalwart makes of a message."""
    config = json.loads(CONFIG.read_text())
    login, account = (config["user"], config["password"]), mail_account(config)
    message = (
        "From: Mira Holt <mira@example.com>\nTo: me@example.com\nSubject: Boat share\nDate: Mon, 14 Dec 2026 09:30:00 +0000\n"
        "MIME-Version: 1.0\nContent-Type: multipart/mixed; boundary=b\n\n--b\nContent-Type: text/html; charset=utf-8\n\n"
        '<p>The boat is free on <b>Saturday</b>. Café first?</p><img src="https://example.com/boat.png">\n'
        '--b\nContent-Type: text/plain; name="list.txt"\nContent-Disposition: attachment; filename="list.txt"\n\nrope\n--b--\n'
    ).replace("\n", "\r\n").encode()
    keys = {name: {"key": (SAMPLES / file).read_text(), "description": "bunkerli sample"}
            for name, file in {"pgp": "me.pub.asc", "smime": "me.pem"}.items()}
    keys = {name: key["id"] for name, key in call(*login, "x:PublicKey/set", {"create": keys})["created"].items()}
    box = call(*login, "Mailbox/set", {"accountId": account, "create": {"new": {"name": "Encryption samples"}}})["created"]["new"]["id"]

    def protect(setting):
        call(*login, "x:AccountSettings/set", {"update": {"singleton": {"encryptionAtRest": setting}}})

    try:
        for name, key in keys.items():
            for suffix, authenticated in {"": False, "-authenticated": True}.items():
                call(*login, "x:PublicKey/set", {"update": {key: {"authenticatedEncryption": authenticated}}})
                protect({"@type": "Enabled", "publicKey": key, "encryptOnAppend": True})
                stored = call(*login, "Email/import", {"accountId": account, "emails": {"new": {
                    "blobId": upload_bytes(login, account, message), "mailboxIds": {box: True}}}})["created"]["new"]["blobId"]
                request = urllib.request.Request(f"{URL}/jmap/download/{account}/{stored}/message", headers=authorization(login))
                (SAMPLES / f"stalwart-{name}{suffix}.eml").write_bytes(urllib.request.urlopen(request).read())
    finally:
        protect({"@type": "Disabled"})
        call(*login, "x:PublicKey/set", {"destroy": list(keys.values())})
        call(*login, "Mailbox/set", {"accountId": account, "destroy": [box], "onDestroyRemoveEmails": True})
    print("Saved the samples in Tests/Samples.")


def seed(count=2000):
    config = json.loads(CONFIG.read_text())
    login = (config["user"], config["password"])
    account = mail_account(config)
    boxes = {b["role"] or b["name"]: b["id"] for b in call(*login, "Mailbox/get", {"accountId": account, "ids": None})["list"]}
    wanted = {"archive": {"name": "Archive", "role": "archive"}, "Projects": {"name": "Projects"}, "Travel": {"name": "Travel"}}
    missing = {key: box for key, box in wanted.items() if key not in boxes}
    if missing:
        created = call(*login, "Mailbox/set", {"accountId": account, "create": missing})["created"]
        boxes |= {key: box["id"] for key, box in created.items()}

    def upload(message):
        return upload_bytes(login, account, message.as_bytes(policy=email.policy.SMTP))

    def message(sender, subject, text, html=None, to=config["user"]):
        m = email.message.EmailMessage()
        m["From"], m["To"], m["Subject"] = sender, to, subject
        m["Date"], m["Message-ID"] = email.utils.localtime(), email.utils.make_msgid(domain="example.com")
        m.set_content(text)
        if html:
            m.add_alternative(html, subtype="html")
        return m

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    # A plain teal picture, 560 by 120.
    picture = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 560, 120, 8, 2, 0, 0, 0))
               + chunk(b"IDAT", zlib.compress((b"\0" + bytes((45, 125, 130)) * 560) * 120)) + chunk(b"IEND", b""))
    newsletter = message("Fjord Weekly <news@example.com>", "Five quiet harbours", "See the HTML version.", """
        <div style="max-width:560px;margin:auto;font-family:Georgia,serif"><h1 style="color:#14532d">Five quiet harbours</h1>
        <p>Places to tie up for a night when the main ports are full.</p>
        <img src="cid:harbour" width="560" height="120" alt="Harbour"><h2>Getting there</h2>
        <p>Most are a day's sail from Bergen. <a href="https://example.com/harbours">Read the guide</a></p>
        <img src="https://example.com/open.gif" width="1" height="1"></div>""")
    newsletter.get_payload()[1].add_related(picture, "image", "png", cid="<harbour>")
    hostile = message("Account Team <security@example.net>", "Your account needs attention", "Open in a browser.", """
        <p>Please confirm at <a href="http://phishing.example.net/login">https://yourbank.example.com</a></p>
        <script>document.body.innerHTML='SCRIPT RAN'</script><iframe src="https://example.net/frame"></iframe>
        <form action="https://example.net/steal"><input value="type here"><button>Confirm</button></form>""")
    report = message("Priya Raman <priya@example.com>", "Q4 numbers for review",
                     "Hi,\n\nThe report is attached. Revenue is up, but so are hosting costs.\n"
                     "Background: https://example.com/q4?view=full\n\nCan you check page 3 before Thursday?\n\nPriya")
    report.add_attachment(b"%PDF-1.4 sample", maintype="application", subtype="pdf", filename="q4-report.pdf")
    # As it arrives from a forwarding service, with the checks that a receiving server notes down.
    relayed = message('"Ada Byron <ada@example.org> [via Relay]" <x1y2@mozmail.com>', "The harbour plans",
                      "Here are the drawings we talked about.", to="q7w8@mozmail.com")
    relayed["Received"] = f"from relay.example by mail.{DOMAIN}; {email.utils.formatdate()}"
    relayed["Authentication-Results"] = f"mail.{DOMAIN}; dmarc=pass header.from=mozmail.com"
    # One conversation between three people, with an answer in Sent.
    ada, bob, me = "Ada Byron <ada@example.org>", "Bob Okafor <bob@example.org>", f"Tess Ter <{config['user']}>"
    walk = [
        message(ada, "Saturday walk", "Shall we walk along the coast on Saturday? The weather looks good."),
        message(me, "Re: Saturday walk", "Yes! I'd start at the lighthouse.\n\nOn Saturday, Ada Byron wrote:\n> Shall we walk along the coast?", to="ada@example.org, bob@example.org"),
        message(bob, "Re: Saturday walk", "I'm in. Can we start after ten?"),
        message(ada, "Re: Saturday walk", "Ten is fine. I'll bring lunch for everyone."),
    ]
    for i, m in enumerate(walk[1:], 1):
        m["In-Reply-To"], m["References"] = walk[i - 1]["Message-ID"], " ".join(x["Message-ID"] for x in walk[:i])
    samples = [
        (walk[3], ["inbox"], []), (walk[2], ["inbox"], []), (walk[1], ["sent"], ["$seen"]), (walk[0], ["inbox"], ["$seen"]),
        (relayed, ["inbox"], []),
        (message("Corner Books <orders@books.example>", "Your order has shipped", "It should arrive on Wednesday.", to="sales@" + DOMAIN), ["inbox"], []),
        (report, ["inbox", "Projects"], []), (newsletter, ["inbox"], []), (hostile, ["inbox"], []),
        (message("Jonas Lind <jonas@example.com>", "Trains to Lisbon", "I found a night train on the 4th.\nShall I book two beds?"), ["inbox", "Travel"], ["$flagged"]),
        (message("Ada <ada@example.com>", "", "This one has no subject."), ["inbox"], ["$seen"]),
    ]
    now = time.time()
    emails = []
    # Encrypted and signed mail goes up untouched, because any change would break it.
    for i, name in enumerate(SECURE_SAMPLES):
        blob = upload_bytes(login, account, (SAMPLES / name).read_bytes())
        emails.append((blob, ["inbox"], [], now - 600 - i * 900))
    now -= 3600 * 2
    for i, (m, labels, keywords) in enumerate(samples):
        m.replace_header("Date", email.utils.formatdate(now - i * 2700, localtime=True))
        emails.append((upload(m), labels, keywords, now - i * 2700))
    people = ["Mira Holt", "Tom Okafor", "Lena Fischer", "Sam Reyes", "Yuki Mori"]
    topics = ["Standup notes", "Invoice", "Lunch on Friday?", "Design review", "Build finished", "Welcome aboard"]
    for i in range(count):
        who, topic = people[i % 5], topics[i % 6]
        m = message(f"{who} <{who.split()[0].lower()}@example.com>", f"{topic} {i + 1}", f"Sample message number {i + 1}.")
        m.replace_header("Date", email.utils.formatdate(now - 86400 - i * 1800, localtime=True))
        emails.append((upload(m), ["inbox"], ["$seen"] if i % 4 else [], now - 86400 - i * 1800))
    for start_at in range(0, len(emails), 250):
        call(*login, "Email/import", {"accountId": account, "emails": {str(i): {
            "blobId": blob, "mailboxIds": {boxes[x]: True for x in labels}, "keywords": {k: True for k in keywords},
            "receivedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))}
            for i, (blob, labels, keywords, at) in enumerate(emails[start_at:start_at + 250])}})
    seed_second(config, message)
    print(f"Added {len(emails)} messages.")


def seed_second(config, message):
    """Some mail for the other account, in between that of the first."""
    if "user2" not in config:
        return
    login = (config["user2"], config["password2"])
    account = mail_account({"url": config["url"], "user": login[0], "password": login[1]})
    inbox = next(b["id"] for b in call(*login, "Mailbox/get", {"accountId": account, "ids": None})["list"] if b["role"] == "inbox")
    subjects = ["Proofs for the spring catalogue", "Paper samples", "Studio rent", "New enquiry", "Kiln booking"]
    emails = {}
    for i in range(40):
        at = time.time() - 1500 - i * 5400
        m = message("Mina Park <mina@example.org>", f"{subjects[i % 5]}", f"Sample message number {i + 1}.", to=login[0])
        m.replace_header("Date", email.utils.formatdate(at, localtime=True))
        emails[str(i)] = {"blobId": upload_bytes(login, account, m.as_bytes(policy=email.policy.SMTP)), "mailboxIds": {inbox: True},
                          "keywords": {"$seen": True} if i % 3 else {}, "receivedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(at))}
    call(*login, "Email/import", {"accountId": account, "emails": emails})


def stop():
    docker("rm", "-f", "-v", NAME, check=False)
    CONFIG.unlink(missing_ok=True)


if __name__ == "__main__":
    command, *rest = sys.argv[1:] or [""]
    {"start": start, "stop": stop, "seed": seed, "encrypt": encrypt}.get(command, lambda *_: sys.exit(__doc__))(*map(int, rest))
