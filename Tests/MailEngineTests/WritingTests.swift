import Foundation
import Testing

@testable import MailEngine

private let me = MailIdentity(id: "i1", name: "Tess Ter", email: "me@example.com", signature: "")
private let sales = MailIdentity(id: "i2", name: "", email: "sales@example.com", signature: "Sales team")

private func make(_ draft: Draft, _ files: [OutgoingMessage.File] = []) async -> String {
    String(decoding: try! await OutgoingMessage.make(draft, files: files, messageID: "id@example.com", date: Date(timeIntervalSince1970: 0)), as: UTF8.self)
}

@Suite struct Addresses {
    @Test func readsWhatPeopleType() {
        let (found, invalid) = AddressList.parse(
            #" ada@example.com, Bo Li <bo@example.com>; "Lind, \"Jo\"" <jo@example.com>,, <eve@example.com> "# + "\nzoe@bücher.example")
        #expect(invalid.isEmpty)
        #expect(found == [
            .init(name: nil, email: "ada@example.com"), .init(name: "Bo Li", email: "bo@example.com"),
            .init(name: #"Lind, "Jo""#, email: "jo@example.com"), .init(name: nil, email: "eve@example.com"),
            .init(name: nil, email: "zoe@xn--bcher-kva.example"),
        ])
        #expect(AddressList.parse(AddressList.format(found)).addresses == found)
    }

    @Test(arguments: [
        "ada", "@example.com", "ada@", "ada@@example.com", "a b@example.com", "ada@exa mple.com", "ada@-x.com", "ada@x..com", ".a@x.com",
        "Ada <ada@example.com", "ada@example.com>", "ada@[127.0.0.1]", "ada@example.com\u{0}", "Ada <>", "\"ada@example.com",
    ])
    func rejects(_ text: String) {
        let (found, invalid) = AddressList.parse(text)
        #expect(found.isEmpty && invalid.count == 1)
    }
}

@Suite struct OutgoingMessages {
    @Test func plainMessageIsReadableAsIs() async {
        var draft = Draft(from: me)
        draft.to = "ada@example.com"; draft.bcc = "hidden@example.com"; draft.subject = "Lunch?"; draft.text = "Hi Ada,\n\nTomorrow?"
        #expect(await make(draft) == [
            "Date: Thu, 1 Jan 1970 00:00:00 +0000", "From: Tess Ter <me@example.com>", "To: ada@example.com", "Bcc: hidden@example.com",
            "Subject: Lunch?", "Message-ID: <id@example.com>", "MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8",
            "Content-Transfer-Encoding: 7bit", "", "Hi Ada,", "", "Tomorrow?", "",
        ].joined(separator: "\r\n"))
    }

    @Test func otherLanguagesAndFilesSurvive() async {
        var draft = Draft(from: MailIdentity(id: "1", name: "Zoë Müller, Jr.", email: "z@example.com", signature: ""))
        draft.to = "\"Ōno Ken\" <ken@example.com>"
        draft.subject = String(repeating: "日本語のとても長い件名 🎉 ", count: 12)
        draft.text = "Trailing space \nünïcode = 100%\n" + String(repeating: "long ", count: 400) + "\n.\nFrom here\n👩‍👩‍👧‍👦"
        let data = Data((0...255).map { UInt8($0) } + [13, 10, 13, 10])
        let long = String(repeating: "Übersicht ", count: 12) + ".pdf"
        let raw = await make(draft, [
            .init(name: "a \"b\".txt", type: "text/plain", data: data), .init(name: long, type: "bad type\r\nX: y", data: Data()),
        ])
        #expect(raw.utf8.allSatisfy { $0 < 0x80 })
        #expect(raw.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 78 && !$0.contains("\n") && !$0.contains("\r") })

        let message = MIMEPart(Data(raw.utf8))
        #expect(EncodedWords.decode(message.header("subject")!) == draft.subject.trimmingCharacters(in: .whitespaces))
        #expect(EncodedWords.decode(message.header("from")!).contains("Zoë Müller, Jr."))
        let contents = MIMEContents(message, limit: 1 << 20)
        #expect(contents.text.replacing("\r\n", with: "\n").trimmingCharacters(in: .newlines) == draft.text)
        #expect(contents.attachments.map(\.fileName) == ["a \"b\".txt", long])
        #expect(contents.attachments.map(\.type.value) == ["text/plain", "application/octet-stream"])
        #expect(contents.attachments[0].decoded == data)
    }

    /// Text from other people ends up in replies, so none of it may act as a header.
    @Test(arguments: [
        "x\r\nBcc: evil@example.com\r\n\r\nbody", "x\nBcc: evil@example.com\n\nbody", "x\rBcc: evil@example.com", "x\0\u{b}\u{c}y",
        "x\r\nBcc: evil@example.com\r\n\r\nbody\u{0}\u{85}\u{2028}Bcc: evil@example.com",
    ])
    func nothingCanAddAHeaderOrRecipient(_ evil: String) async {
        var draft = Draft(from: MailIdentity(id: "1", name: evil, email: "me@example.com", signature: ""))
        draft.to = "\"\(evil)\" <ada@example.com>"
        draft.subject = evil
        draft.references = [evil, "ok@example.com", "a@b> <evil@x", "no-at-sign"]
        let raw = await make(draft, [.init(name: evil, type: evil, data: Data("x".utf8))])
        let head = raw.components(separatedBy: "\r\n\r\n")[0]
        #expect(!head.replacing("\r\n", with: "").unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f })
        let names = head.components(separatedBy: "\r\n").filter { !$0.hasPrefix(" ") }.map { $0.prefix { $0 != ":" } }
        #expect(names == ["Date", "From", "To", "Subject", "Message-ID", "In-Reply-To", "References", "MIME-Version", "Content-Type"])
        #expect(head.contains("References: <ok@example.com>\r\n"))
        #expect(MIMEContents(MIMEPart(Data(raw.utf8)), limit: 1 << 20).attachments.count == 1)
    }

    @Test func subjectThatLooksEncodedStaysAsTyped() async {
        var draft = Draft(from: me)
        draft.subject = "=?utf-8?B?SGk=?=  two  spaces"
        #expect(EncodedWords.decode(MIMEPart(Data(await make(draft).utf8)).header("subject")!) == draft.subject)
    }
}

@Suite struct Replies {
    private func message(
        from: [MailAddress] = [.init(name: "Ada", email: "ada@example.org")], to: [MailAddress] = [.init(name: nil, email: "Sales@example.com")],
        cc: [MailAddress] = [], replyTo: [MailAddress] = [], subject: String = "Plans", text: String = "One\n\n> Two", html: String? = nil,
        attachments: [MessageContent.Attachment] = []
    ) -> MessageContent {
        MessageContent(
            id: .init(rawValue: "m1"), from: from, to: to, cc: cc, replyTo: replyTo, subject: subject, sentAt: nil, text: text, html: html,
            isTruncated: false, attachments: attachments, protection: .none, raw: nil, messageID: "m1@example.org", references: ["m0@example.org"])
    }
    private func reply(_ content: MessageContent) async -> Draft { await reply(.reply, content) }
    private func reply(_ kind: Draft.Kind, _ content: MessageContent, _ security: MessageSecurity = .init(), outer: String? = nil) async -> Draft {
        await Draft.make(kind, ReadableMessage(content, security: security, outerSubject: outer), from: [me, sales])
    }

    @Test func comesFromTheAddressItWasSentTo() async {
        let draft = await reply(message())
        #expect(draft.from?.id == "i2" && draft.to == "Ada <ada@example.org>" && draft.cc.isEmpty && draft.subject == "Re: Plans")
        #expect(draft.references == ["m0@example.org", "m1@example.org"])
        #expect(draft.text == "\n\n-- \nSales team\n\nAda <ada@example.org> wrote:\n> One\n>\n>> Two")
        #expect(await reply(message(to: [.init(name: nil, email: "list@example.org")])).from?.id == "i1")
    }

    @Test func wildcardIdentityUsesTheExactAddress() async {
        let any = MailIdentity(id: "w", name: "T", email: "*@example.com", signature: "")
        let draft = await Draft.make(.reply, ReadableMessage(message(to: [.init(name: nil, email: "shop@example.com")])), from: [any])
        #expect(draft.from?.email == "shop@example.com" && draft.from?.id == "w")
        #expect(!any.owns("x@evil-example.com") && !any.owns("example.com"))
    }

    @Test func replyAllLeavesOutTheUserAndRepeats() async {
        let content = message(
            to: [.init(name: nil, email: "me@example.com"), .init(name: nil, email: "bo@example.org")],
            cc: [.init(name: nil, email: "ADA@example.org"), .init(name: nil, email: "cy@example.org"), .init(name: nil, email: "sales@example.com")])
        let all = await reply(.replyAll, content)
        #expect(all.to == "Ada <ada@example.org>, bo@example.org" && all.cc == "cy@example.org")
        #expect(await reply(content).to == "Ada <ada@example.org>")
        #expect(await reply(message(replyTo: [.init(name: nil, email: "list@example.org")])).to == "list@example.org")
    }

    @Test func replyingToOneselfGoesToTheSameRecipients() async {
        let draft = await reply(message(from: [.init(name: nil, email: "sales@example.com")], to: [.init(name: nil, email: "ada@example.org")]))
        #expect(draft.to == "ada@example.org" && draft.from?.id == "i2")
    }

    @Test func prefixesDontPileUp() async {
        #expect(await reply(message(subject: "RE: Plans")).subject == "RE: Plans")
        #expect(await reply(.forward, message(subject: "Fw: Plans")).subject == "Fw: Plans")
        #expect(await reply(.forward, message(subject: "Re: Plans")).subject == "Fwd: Re: Plans")
    }

    @Test func forwardStartsANewConversation() async {
        let draft = await reply(.forward, message())
        #expect(draft.to.isEmpty && draft.references.isEmpty && draft.text.contains("From: Ada <ada@example.org>\nSubject: Plans"))
    }

    @Test func encryptedOriginalIsNotQuoted() async {
        for kind in [Draft.Kind.reply, .replyAll, .forward] {
            let draft = await reply(kind, message(subject: "Hidden plans", text: "Hidden text"), .init(encryption: .openPGP), outer: "...")
            #expect(!draft.text.contains("Hidden") && !draft.subject.contains("Hidden") && draft.subject.hasSuffix("...") && draft.leavesOutOriginal)
        }
    }

    @Test func longOriginalIsCut() async {
        let draft = await reply(message(text: String(repeating: "é word\n", count: 200_000)))
        #expect(draft.text.utf8.count < 250_000 && draft.text.hasSuffix("> […]"))
    }

    @Test func htmlBecomesText() async {
        let html = """
            <html><head><title>T</title><style>p { color: red }</style></head><body><!-- <p>no</p> -->
            <p>Hi &amp; <b>welcome</b>,<br>it&#39;s 5 &lt; 6 &euro;&#x1F600;</p><ul><li>One<li>Two</ul><script>bad()</script>Bye &unknown; a < b</body>
            """
        #expect(HTMLText.plain(html) == "Hi & welcome,\nit's 5 < 6 €😀\n- One\n- Two\nBye &unknown; a < b")
        let draft = await reply(message(text: "  ", html: "<p>Only HTML</p>"))
        #expect(draft.text.hasSuffix("> Only HTML"))
    }

    /// Each answer adds one level, also if an HTML message marks them with indented blocks.
    @Test func quotesInHTMLKeepTheirLevels() async {
        let html = """
            <div>Nine it is.</div><br><div class="gmail_quote"><div>Bob wrote:<br></div><blockquote type="cite"><p>Eight?</p><p>Or nine.</p>
            <div>Ada wrote:</div><blockquote>When?<ul><li>Friday</ul></blockquote></blockquote></div>Bye
            """
        #expect(HTMLText.plain(html) == "Nine it is.\n\nBob wrote:\n\n> Eight?\n>\n> Or nine.\n> Ada wrote:\n>> When?\n>> - Friday\nBye")
        #expect(await reply(message(text: "", html: html)).text.contains("\n> Bob wrote:\n>\n>> Eight?\n>>\n>> Or nine.\n>> Ada wrote:\n>>> When?\n"))
    }

    @Test(arguments: [
        ("text", 0, 0), ("", 0, 0), (" > no", 0, 0), (">", 1, 1), ("> a", 1, 2), (">a", 1, 1), (">> a", 2, 3), ("> > a", 2, 4), (">  > a", 1, 2),
        (String(repeating: ">", count: 12), 10, 10),
    ])
    func readsQuoteMarks(_ line: String, _ level: Int, _ length: Int) {
        #expect(Quote.marks(in: line) == (level, length))
    }

    @Test func quotesAreShownAsBlocks() {
        func body(_ document: MessageDocument) -> String { String(decoding: document.html, as: UTF8.self).components(separatedBy: "<body>")[1] }
        let text = "Hi\r\n> One <b>\r\n>> Two https://example.com/a\r\n> \r\n> Three\r\nBye", open = "<blockquote type=\"cite\">"
        #expect(body(MessageDocument(text: text)) == "<pre>Hi\(open)One &lt;b&gt;\(open)Two <a href=\"https://example.com/a\">https://example.com/a</a></blockquote>\nThree</blockquote>Bye</pre>")
        #expect(body(MessageDocument(text: "> a", showsQuotes: false)) == "<pre>&gt; a</pre>", "a file is shown as it is")
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["<", "<!--", "<br>a", "<blockquote>a", "<blockquote>", "&", "<p", "<style>", "&amp", "<a b=\"", " "])
    func hostileHTMLStaysFast(_ piece: String) async {
        let html = String(repeating: piece, count: 100_000)
        let duration = ContinuousClock().measure { _ = HTMLText.plain(html) }
        #expect(duration < .seconds(10))
    }
}
