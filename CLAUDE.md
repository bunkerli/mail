# Bunkerli Mail

A native, high-performance mail client. macOS first, iOS later. Targets Stalwart over JMAP and Gmail over IMAP. Other IMAP servers come later.

## Hard rules

### 1. Nothing above O(1) on the UI thread

No performance-heavy code on the main thread. Work there must not grow with the number of messages, mailboxes, or bytes.

- Networking, JSON, MIME, crypto, database access, sorting, filtering, diffing and searching all run off the main actor.
- The main actor only swaps in a finished immutable snapshot, looks up a row by index, and forwards user actions.
- Work bounded by a fixed cap, such as redrawing the rows on screen, is fine. Work proportional to the mailbox is not.
- Don't feed whole-mailbox arrays to SwiftUI `List`/`ForEach` or use diffable data sources for messages: both do O(n) work on the main thread. Use a row count plus lookup by index.
- `@MainActor` is allowed only in `MailPresentation`, `MailUI` and the app targets. A test enforces this.

### 2. Reactive data flow

Data moves one way: server → backend → `MailAccount` actor → immutable snapshot stream → `@Observable` model → view.

- Views never fetch, and never change data directly. They send an intent to the actor and react to the next snapshot.
- Streams keep only the newest snapshot, so a burst of changes can't queue up work for the UI.
- Actions on several rows are one `ListEdit`, so that all of them end up the same. At most 500 rows can be selected (`MessageSelection`), and nothing happens until all of them have loaded.
- A list never shows an empty or half-loaded state on the way to a new one. The old list stays until the new one has its first rows, and then the title, selection and message change with it (`SessionModel.arrive`). Only after a second does a spinner take over.
- A message opens at once, with what its row says: sender, recipients, subject and date (`ReaderPage`). Nothing may wait for the server or for a timer first. Only the text and the attachments' names load afterwards, into the same page, without changing what's above them.
- Nothing flickers while that happens. A placeholder comes in only after 150 ms (`Waiting.moment`), and what a text would push down is out of sight for that long. The text appears once WebKit has drawn it (`MessageBody`).
- Quoted text has a bar for each level, and in the composer a colour (`Quote`, `QuoteColors`). Colours are added only to paragraphs that come into view. Text files are shown as they are.
- In dark mode, View > Message Colors decides how HTML mail looks (`MessageLook`), because most of it is made for a white page. Adjusted, the default, darkens pale backgrounds and lightens text until it's readable. Inverted flips everything but pictures. Original stays white, and then the message must not notice that the system is dark, or its own dark styles make white text on white. Plain text follows the system, and attachments keep their colors.
- That happens in WebKit's process, in a script of ours that runs before anything is drawn. The message's own scripts stay off.
- What can't be loaded is tried again by itself, at once when the connection is back (`MessageModel.load`). Never ask the user to try or select again.
- A click on a row that hasn't loaded isn't lost: the message opens once the row is there, unless the user did something else first.
- A snapshot must be complete on its own. Never send deltas that a consumer could miss.
- User changes apply at once as an overlay on server data. On failure, the overlay is dropped.
- Each account has its own `MailAccount` and `Outbox`. Servers number messages separately, so identify a message by `MessageKey`, never by its id alone.
- Never write `a[b]?.c = await d`. `a` stays open for writing while it waits, and a change to it in that time corrupts memory. Await into a `let` first. A test enforces this.

### 3. The server is the source of truth

Never download the whole mailbox. Local storage is a size-capped cache (200 MB), in `MailCache`: list rows load around the viewport, bodies on open, attachments on request.

Several accounts in one list are merged by `CombinedList`, also only around the viewport. After a long jump it finds the place by asking each server how much mail is newer than some moment.

The sidebar is also where a search is narrowed (`SessionModel.sidebarPlace`). A search starts in All Mail, and choosing another place looks there instead of ending it. Clearing the field leads back, or to the place chosen meanwhile. Only an iPhone has tabs for this, because the sidebar isn't on screen there. A single Gmail account uses Gmail's own All Mail.

The server also decides which messages form a conversation. A list has one row for each (`Conversation`), except in Drafts, in search, or if the user turned it off.

- A row loads at most the 25 newest messages of its conversation, and the reading pane 50 at a time.
- The reading pane shows the newest message first and always opens at the top (`ConversationScroll`). The engine's lists are oldest first, and `ReaderModel` turns them around.
- New mail must not move what the user is reading. It goes above, the view scrolls along, and a button leads to it (`ReaderPage.arrived`). Drafts and what the user sent don't count as new. A message that fills the pane on the Mac stays until the button is clicked, and answers go to what the user has seen.
- `MailAccount` counts an `epoch` up whenever mail arrives or goes. What it knew about a conversation's messages before that has to be asked for again. An answer from before never replaces one from after (`remember`), and a message that the server names but doesn't have isn't waited for.
- Archive, delete and labels act on the whole conversation. Deleting leaves drafts, and marking as unread or flagged takes only the newest message.
- Messages in Trash and Junk count only there. Moving a conversation to Junk leaves what the user wrote.
- Dropping on a label moves out of the label on screen. With Option it only adds the label.
- Emptying Trash or Junk always asks first. It deletes only what was there when it started, and only messages without another label.

Gmail (`GmailBackend`) answers lists, counts and conversations from an index, because IMAP can't. This is another exception to never going through the whole mailbox.

- `GmailIndex` holds ids, places, dates, flags and labels of every message, and never senders, subjects or text. It collects the newest first, so lists are there at once.
- It's encrypted, in its own file next to the unsent mail. The cache is emptied when its sync position is lost, and that position is found with the index.
- Never trust Google's list of changes alone: its documentation doesn't say whether label changes are in it. Every sync also reads the newest 200 messages again and compares the count.
- After Bunkerli Mail changes a message, it asks for it again before lists are made.
- Only messages in Trash or Spam can be deleted, and only by number (`UID EXPUNGE`). Anywhere else, deleting just takes a label off.
- One broken connection means that all are broken (`GmailAccess`).

### 4. Encryption is automatic and quiet

Encrypt when every recipient has a usable key and the user has one to read their own copy. Otherwise send normally and show "Not encrypted" as a neutral status. Never warn or prompt about it. The server may or may not encrypt mail itself, so never claim that it did without evidence (see `EncryptionSource` below).

Reading encrypted and signed mail:

- Decrypt and parse on the device. Decrypted text stays in memory: never save it, log it or send it to the server. There are two exceptions: what an answer quotes, which the outbox keeps in its encrypted file like any unsent mail, and an attachment that the user downloads, saves or opens in another app.
- Only open a layer that covers the whole message. An encrypted part among others stays an attachment, because the parts around it could leak its contents ("EFAIL").
- Never offer remote images for S/MIME that doesn't notice changes (`MessageSecurity.allowsRemoteContent`). Never allow OpenPGP's old format without protection.
- Show only what a signature covers. The green check mark means a valid signature whose address is the sender's, and nothing else gets it. Hovering over it or the lock names the method.
- The lock on a message is green and says "End-to-end encrypted" if the message was encrypted before it was sent, and grey and says "Encrypted at rest" if the user's mail server did it, but only with evidence (`EncryptionSource`). Before: the sender's DKIM hash still fits the encrypted text, there's a signature inside OpenPGP encryption, or the subject is hidden. By the server: Stalwart's own mark, or a DKIM signature that was right on arrival and no longer fits. Otherwise it's grey and names only the method. Never say "by the sender", because `From` may be false, and don't count a signature inside S/MIME, because the server may have encrypted signed mail.
- rPGP and OpenSSL check the mathematics. Expiry, revocation, purpose and weak methods are our rules, in `Crypto/src/pgp.rs` and `smime.rs`.
- Checking certificates must not use the network. It would tell the signer that the mail was opened.

Writing mail:

- Anything that came out of an encrypted message, including its hidden subject, may leave the device only encrypted (`Draft.needsEncryption`). That goes for drafts too, which are encrypted to the user alone.
- Quote an encrypted message only to the person who really sent it (`ReadableMessage.isSafeToQuote`). Otherwise someone could send the user stolen encrypted text and get it back decrypted.
- Never do less than the window said. If it said "Encrypted" and that stops being possible, don't send.
- Bcc recipients of OpenPGP mail are added without naming their keys. S/MIME can't hide them, so such a message isn't encrypted.
- S/MIME uses the older kind of encryption, because common mail programs can't read the newer one. Its subject stays readable, as everywhere.
- Never make a key without asking. Mail encrypted to it can be read only where the key is.
- Text from people or other messages can't add headers or recipients: `OutgoingMessage` cleans everything it writes.

Finding keys (`KeyFinder`):

- In this order: keys the user added, the recipient's own mail domain (WKD), then what came with their mail (Autocrypt and S/MIME signatures). Never ask anyone else, such as a key server.
- Ask only while the user is writing, also if they have no key yet, because the window shows who has one. Never because a message was opened: that would tell its sender.
- The lock next to recipients is green only if this message really goes out encrypted, and grey if they merely have keys.
- A key from a header counts only if the receiving server confirmed the sender (DMARC). Anyone could plant one otherwise, and the real person couldn't read what the user writes. A certificate counts only if a trusted authority vouches for it.
- A failed lookup never removes a key. Only a clear answer from the domain does.

### 5. Aliases show the real sender, and are never given away

- Mail through an alias gets the incognito icon (`AliasRules`), in the open message but not in the list. Aliases are the server's other identities and what the user added. Mail that also went to the main address isn't marked.
- Forwarding services put their own address in place of the sender's (`Relay`). Show the sender they name only if the receiving server confirmed the service's domain (DMARC), and that domain is the service's or one the user added whole (`*@example.com`). Anyone could name a false sender otherwise. addy.io may leave the alias in `From` and name the sender only in `X-AnonAddy-Original-Sender`, which counts only if there's exactly one.
- Answers go back through the service and out from the alias, never straight to the real sender or from the main address.
- The same goes for new messages (`AddressBook`). Suggestions fill in the service's address for someone, and a new message comes from the address the recipients know. One who knows only an alias decides for all of them, until the user chooses an address. Firefox Relay can't start a conversation, so its addresses aren't suggested.
- Suggestions come from all mail except drafts, trash and junk, people the user has written to first, then by the last contact. What's typed is never sent to a server. A name that contains an address is left out, because it could pretend to be someone else.
- For that, `AddressBook` reads only the addresses of every message once, in the background and newest first, and then follows the changes. This is an exception to never going through the whole mailbox. The result is in the encrypted cache, and someone is forgotten with the last message that names them.
- Only mail in Sent counts as written by the user. Anyone can put the user's address in `From`.
- Gmail doesn't refuse a sender it doesn't know: it puts the main address there instead. So Bunkerli Mail refuses first, unless the address is the main one or is in the newest 500 sent messages (`GmailBackend.identities`).

### 6. Unsent mail is never lost or sent twice

- `Outbox` owns every message from the first key press until the server has it. It saves each step to disk before acting on it. Unlike the cache, its file is never trimmed and isn't in the system's cache folder.
- Every upload gets its own `Message-ID`. After a lost answer, look for that id, and for an existing submission, before trying again.
- Trying again after a refused draft saves it. It must never send it.
- Delete a draft's old version only once the new one is on the server. Keep the old one if any of its files couldn't be loaded.
- A new message can move to another account's outbox. The copy has to be saved there before this one goes.
- A sent message waits 10 seconds so the user can take it back (`sendAfter`). Until then nothing is uploaded. Quitting sends it at once, and what can't go then goes at the next start.
- With Gmail, note on disk that a message is going out before the final bytes are sent. If the answer gets lost, look for its `Message-ID` in Sent for a minute before allowing another try.
- SMTP sends to all recipients or to none. `Bcc` is taken out before, because Gmail's documentation doesn't promise to.
- The text view reports edits, not the whole text (`ComposeTextView`), so typing costs the same in a long message.

### 7. Security

- Never follow redirects on authenticated requests. Only use `https`, except for loopback addresses in development. IMAP and SMTP always use TLS from the first byte (`TLSOpener`), with no exception.
- Text from outside goes into IMAP commands only as `.string` or `.data`, never as `.raw`. Otherwise it could end the command and start another.
- Never log credentials, message content or addresses.
- Mail on disk is always encrypted, with names hashed (`EncryptedStore`). The key is in the Keychain with the sign-in. Without a key, keep nothing on disk. Never store searches.
- Attachments are the exception, because Quick Look and other apps need a file (`AttachmentFiles`). Those copies are read-only, marked as downloaded, and deleted when the preview closes and when Bunkerli Mail starts and quits. A preview of decrypted mail never makes one: Bunkerli Mail shows text, pictures and PDFs from memory, and offers no preview for the rest.
- The sender chooses an attachment's name and type, so trust neither (`AttachmentType`). Programs, scripts, disk images and links can only be saved, not opened. Downloads never replace a file and are marked as downloaded (`Downloads`). Files that could load something from the internet don't go to Quick Look.
- Mail deleted on the server is deleted from the cache in the same sync, before the new sync position is saved. Removing an account erases its files.
- Accounts that can't be read from the Keychain must not be overwritten.
- Notifications show the sender and subject at most, never anything from the body, because macOS stores them unencrypted. The user can leave out the subject.
- Debug builds are another app, "Bunkerli Mail Dev", with their own data folder and Keychain items (`KeychainName`). They must never reach the installed app's accounts and keys.
- Private keys live only in the Keychain (`KeyStore`). Removing an account keeps them, since they may be the only copy.
- Adding a third-party dependency needs a reason. Pin its version. So far: rPGP for OpenPGP and OpenSSL for S/MIME, both inside `Crypto/`, because Apple has no public API for either on iOS.

## Layout

- `Crypto`: a small Rust library around rPGP and OpenSSL, with a C interface (`include/bunkerli_crypto.h`). Which keys may be used is decided in `pgp.rs` (`allows`) and `smime.rs` (`can_encrypt`). `unsafe` stays in `ffi.rs` and one function in `smime.rs`.
- `Sources/MailCrypto`: the only Swift code that calls it.
- `Sources/JMAP`: wire protocol only (RFC 8620, RFC 8621). No caching or policy.
- `Sources/IMAP`: IMAP and SMTP, wire protocol only. A session does one thing at a time, so `GmailAccess` lends each to one user.
- `Sources/MailEngine`: `MailBackend` protocol, JMAP backend, Gmail backend (`GmailBackend`, `GmailMailbox`, `GmailIndex`), caches, sync, MIME parsing (`MIMEPart`), keys, and opening protected mail (`MessageOpener`, `EncryptionSource`), finding keys (`KeyFinder`, `KeyDirectory`), accounts and aliases (`Accounts`, `Aliases`), people to write to (`AddressBook`), several accounts in one list (`CombinedList`), what can be done to messages (`ListEdit`), new mail (`Arrivals`), conversations (`Conversations`), what attachments may do (`AttachmentType`), and writing and sending mail (`Draft`, `OutgoingMessage`, `Outbox`). Has no JMAP or IMAP types in its public models.
- `Sources/MailPresentation`: main-actor models that the UI observes. `AppModel` has the saved accounts, `SessionModel` what the window shows of all of them, `AccountSession` one account in use, `ReaderModel` the open conversation, `PreviewModel` the attachment being looked at, and `MailNotification` what a notification says.
- `Sources/MailUI`: the views. Files starting with `Touch` are for iPhone and iPad, and what's inside `#if os(macOS)` is for the Mac. The rest is shared. `AccountsView` is both the first screen and part of Settings. Messages and the sidebar are `NSTableView`s with their menus in `MessageMenu`, and message bodies are a locked-down `WKWebView`.
- `TouchMessageTable` gives its `UITableView` at most 10,000 rows around those on screen, because `reloadData` does some work for every row.
- WebKit takes long to start, so `MessageBodyController` keeps two empty web views ready. Each shows only one message, to keep messages apart.
- `PrivacyCover` hides everything when the user leaves the iOS app, because iOS stores a picture of it.
- `Tests/Samples`: protected mail made by rPGP, the `openssl` program and Stalwart, with made-up keys. `Crypto/tests/samples` has mail from GnuPG and PGP 10.
- `App-iOS`: the iPhone and iPad app, with its notifications, the number on its icon and background checks (`BGAppRefreshTask`). iOS decides when those run, so notifications can be late. Immediate ones would need a push server.
- iOS ends suspended apps, so there `Arrivals` keeps what it has seen in the encrypted cache. The app can also be started while the device is locked and the Keychain can't be read. Then it waits (`waitsForUnlock`).
- On iOS, answer `UNUserNotificationCenterDelegate` through its completion handlers on the main thread. The `async` forms crash the app.
- The code has no app ID and no signing certificate, and none may be added. Whoever builds it sets `BUNKERLI_APP_ID`, which `project.yml` reads.
- `App` and `project.yml`: the Mac app itself, with what only works in an app: notifications, the Dock icon and quitting. It keeps running without a window, so that new mail is noticed. `StayingConnected` keeps macOS from slowing it down then (App Nap), and connects again after sleep and on another network, where connections end without anyone noticing. `xcodegen` makes `BunkerliMail.xcodeproj`, so don't edit that by hand.

## Commands

```bash
scripts/build_crypto.sh           # Needed once, and after changing Crypto/. Needs Rust. --all adds Intel and iOS
(cd Crypto && cargo test --release)
swift build
swift test                        # Live tests are skipped unless the test server is running
scripts/test_server.py start      # Throwaway Stalwart in Docker, on 127.0.0.1:18080, with IMAP on 18993 and SMTP on 18465
swift test --filter Live
scripts/test_server.py seed 20000 # Sample mail in two accounts: conversation, newsletter, hostile HTML, encrypted, forwarded, plain
scripts/run_app.sh                # Build "Bunkerli Mail Dev" and open it on the test server
scripts/install_app.sh            # Build the real app and put it in Applications
scripts/test_ios.sh               # Use the iOS app in simulators of its own, on the test server with sample mail
BUNKERLI_RENDER=/some/folder swift test --filter WindowTests  # Save pictures of the window, drawn off screen
BUNKERLI_TEST_KEYCHAIN=1 swift test --filter realKeychain     # Uses a temporary entry in the real Keychain
scripts/make_samples.sh && scripts/test_server.py encrypt  # Remake Tests/Samples with new keys
scripts/test_server.py stop
```

If a list comes out empty there, it's a bug: rows must be visible at once, also in a hidden window.

Off screen, WebKit never says that it has drawn, so a text appears only after half a second (`MessageBody`). SwiftUI's buttons ignore clicks there.

In those pictures, the selected sidebar row is black and the sidebar button is white. That comes from drawing system materials off screen.

## What real servers do

Found by testing against Stalwart 1.3. `FakeJMAPServer` imitates the ones that affect the engine.

- `URLSession` reports an event stream as open only when its first data arrives. Stalwart sends nothing until a change or a ping, at most every 30 seconds. Never wait for push before syncing.
- Without sign-in, the session request returns 200 with no accounts, not 401.
- An unknown sync state gives `invalidArguments`, not `cannotCalculateChanges`.
- Every mailbox has `sortOrder` 0.
- An answer that arrives late can join two conversations. Some of their messages then get new ids, which looks like deleted and new mail.
- Thread and Email share one state, and grouping a long list costs nothing extra.
- The server adds keywords of its own, such as `$hasnoattachment`, and lowercases the rest.
- Search matches whole words only, so part of a word finds nothing. Quoted phrases work.
- Aliases appear as separate `Identity` objects. A client can't create one for an address the server doesn't know.
- `Delivered-To` names the alias, also for hidden copies.
- Sending removes `Bcc` from what recipients get, but keeps it in the sent copy. The sender's address isn't checked against the identity.
- An address that doesn't exist is still accepted for sending. Only the submission's `deliveryStatus` says so, and no notice arrives.
- It keeps 500 records of sent mail per account by default, and then refuses to send (`overQuota`). The live tests clear them.
- Submitting the same message twice sends it twice. Searching by `Message-ID` finds nothing.
- It puts its own `Authentication-Results` right below its `Received` line and leaves any that the sender wrote further down. So only the first one counts, and only if both name the same server.
- New mail can be searched only a moment after it arrives.
- With encryption at rest on, the subject stays readable and the body becomes ordinary PGP/MIME or S/MIME. Only PGP/MIME says "Automatically encrypted by Stalwart". Mail that arrives encrypted stays as it is, and the other headers stay too. S/MIME is the kind that doesn't notice changes unless the key has `authenticatedEncryption`.
- Default limits per user are 1,000 requests a minute and 1,000 uploads an hour (both answered with 429), and 100 failed sign-ins a day ban the address. It also accepts only 25 messages an hour from one domain to one address. Sending still succeeds, and only `deliveryStatus` shows the refusal. The test server has these turned off.

### Gmail

From Google's documentation and from its servers before signing in. No test has used a real account yet, so `FakeGmail` assumes the worst where Google says nothing. `LiveIMAPTests` checks plain IMAP and SMTP against Stalwart.

- Mail programs need an app password, which needs 2-Step Verification. A work or school account may not allow them.
- `X-GM-MSGID` and `X-GM-THRID` are the ids of messages and conversations. `X-GM-LABELS` has the labels, in the same odd spelling (UTF-7) as folder names.
- Every message is in All Mail, Trash or Spam, and in exactly one of them. If the user hides All Mail from IMAP, nothing works.
- Folder names depend on the user's language. Find them by their attributes, such as `\Trash`.
- Archiving is taking the inbox label off. There's no archive folder.
- Limits: 100 recipients and 35 MB for a message, 500 messages a day, 15 connections, 2,500 MB of downloads a day.
- `IDLE` reports only new mail in the open folder. For changes made elsewhere, Bunkerli Mail asks every 90 seconds.
- Not documented: whether changed labels count as changes, when the sent copy appears, and whether `Message-ID` is kept. Nothing may depend on them.
