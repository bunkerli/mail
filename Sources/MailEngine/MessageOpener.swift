import Foundation
import MailCrypto
import Security

/// How a message was protected, and what came of opening it.
public struct MessageSecurity: Sendable, Equatable {
    public enum Encryption: String, Codable, Sendable { case none, openPGP, smime }
    public enum Encrypter: Sendable { case sender, server }
    public enum Problem: Sendable { case noKey, damaged, tooLarge }

    public enum Signature: Sendable, Equatable {
        case none
        /// Not looked at, for example because the message couldn't be downloaded.
        case notChecked
        /// The contents are as signed by the sender.
        case valid(by: String)
        /// Correctly signed, but by someone other than the sender.
        case otherSigner(String)
        /// There's no key to check it with.
        case unknownSigner
        /// Nothing vouches for the signer's certificate.
        case untrusted(String)
        /// The contents were changed after signing.
        case changed
        /// Made with an expired or revoked key, or in a way that's too weak.
        case notAccepted
    }

    public var encryption = Encryption.none
    /// Whether it was encrypted before it was sent, or by the user's mail server once it arrived. `nil` if
    /// there's no evidence.
    public var encryptedBy: Encrypter?
    /// Why an encrypted message can't be shown.
    public var problem: Problem?
    public var signature = Signature.none
    /// The kind of signature, if there is one.
    public var signedWith = Encryption.none
    /// False if someone could have added content to the encrypted message without it being noticed.
    /// Loading a picture could then send the message's text to them (the "EFAIL" attack).
    public var allowsRemoteContent = true
}

extension MessageSecurity {
    /// What's known about a message before it's opened.
    public init(encryption: Encryption) { self.init(encryption: encryption, encryptedBy: nil) }
}

/// Turns a message into something to show, decrypting it and checking its signature on the way. The
/// decrypted text stays in memory: it's neither saved nor sent anywhere.
public struct MessageOpener: Sendable {
    /// Larger messages aren't opened. Signed ones are shown without a check well before that, because
    /// checking means downloading the attachments too.
    static let maxEncryptedBytes = 64 << 20
    static let maxSignedBytes = 5 << 20
    static let maxBodyBytes = 512 << 10

    private let account: MailAccount
    private let keys: KeyStore
    /// Remembers the keys that senders include.
    private let finder: KeyFinder?
    /// Certificate authorities to trust in tests, instead of the system's.
    private let anchors: [Data]?

    public init(account: MailAccount, keys: KeyStore, finder: KeyFinder? = nil) {
        self.init(account: account, keys: keys, finder: finder, anchors: nil)
    }
    init(account: MailAccount, keys: KeyStore, finder: KeyFinder? = nil, anchors: [Data]?) {
        self.account = account; self.keys = keys; self.finder = finder; self.anchors = anchors
    }

    @concurrent
    public func open(_ row: MessageRow) async throws -> ReadableMessage {
        let content = try await account.content(of: row.id)
        await finder?.learn(from: content, certificate: nil)
        var message = try await open(row, content)
        message.setOrigin(row)
        return message
    }

    private func open(_ row: MessageRow, _ content: MessageContent) async throws -> ReadableMessage {
        let size = content.attachments.reduce(0) { $0 + $1.size }
        switch content.protection {
        case .none:
            guard !content.isTruncated, let message = Self.inlineMessage(content.text) else { return ReadableMessage(content) }
            return await open(inline: message, content)
        case .signed:
            // Being unable to check a signature is no reason not to show the message.
            let unchecked = ReadableMessage(content, security: .init(signature: .notChecked))
            guard size <= Self.maxSignedBytes, let original = try? await account.original(of: content) else { return unchecked }
            let opened = await open(original, content, receivedAt: row.receivedAt)
            return opened.security.signature == .none ? unchecked : opened
        case .openPGPEncrypted, .smime:
            let encryption = content.protection == .smime ? MessageSecurity.Encryption.smime : .openPGP
            guard size <= Self.maxEncryptedBytes else {
                return ReadableMessage(content, security: .init(encryption: encryption, problem: .tooLarge))
            }
            return await open(try await account.original(of: content), content, receivedAt: row.receivedAt)
        }
    }

    private func open(_ original: Data, _ content: MessageContent, receivedAt: Date) async -> ReadableMessage {
        var opening = Opening(
            keys: await keys.material(), senders: Set(content.from.map { $0.email.lowercased() }), date: min(receivedAt, .now),
            anchors: anchors)
        guard let root = opening.run(MIMEPart(original)) else { return ReadableMessage(content, security: opening.security) }
        // Only if it's the sender's own and a trusted authority vouches for it.
        if case .valid = opening.security.signature, let certificate = opening.certificate {
            await finder?.learn(from: content, certificate: certificate)
        }
        return Self.readable(root, content, opening.security)
    }

    private func open(inline message: Data, _ content: MessageContent) async -> ReadableMessage {
        var opening = Opening(
            keys: await keys.material(), senders: Set(content.from.map { $0.email.lowercased() }), date: .now, anchors: anchors)
        guard let opened = opening.decryptOpenPGP(message) else { return ReadableMessage(content, security: opening.security) }
        return ReadableMessage(content.replacing(text: Charset.decode(opened, nil)), security: opening.security)
    }

    /// Text that is one encrypted message and nothing else. With anything around it, the two could
    /// come from different people, so it's left alone.
    private static func inlineMessage(_ text: String) -> Data? {
        guard text.utf8.count < 4 << 20 else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("-----BEGIN PGP MESSAGE-----"), text.hasSuffix("-----END PGP MESSAGE-----"),
            text.ranges(of: "-----BEGIN").count == 1
        else { return nil }
        return Data(text.utf8)
    }

    private static func readable(_ root: MIMEPart, _ content: MessageContent, _ security: MessageSecurity) -> ReadableMessage {
        let found = MIMEContents(root, limit: maxBodyBytes)
        var parts: [AttachmentID: MIMEPart] = [:]
        let attachments = found.attachments.enumerated().map { index, part in
            // Different for every message, so a late request can't get another message's file.
            let id = AttachmentID(rawValue: "local \(index) of \(content.id.rawValue)")
            parts[id] = part
            return MessageContent.Attachment(
                id: id, name: part.fileName ?? (part.type.value == "message/rfc822" ? "Message.eml" : nil), type: part.type.value,
                size: part.size, contentID: part.contentID)
        }
        // The real subject is inside, when the sender's mail program protects it.
        var subject = content.subject
        let isGenuine = if case .valid = security.signature { true } else { security.encryption != .none }
        if isGenuine, root.protectsHeaders, let inner = root.header("subject") {
            subject = EncodedWords.decode(inner)
        }
        let opened = MessageContent(
            id: content.id, from: content.from, to: content.to, cc: content.cc, replyTo: content.replyTo, subject: subject,
            sentAt: content.sentAt, text: found.text, html: found.html, isTruncated: found.isTruncated, attachments: attachments,
            protection: content.protection, raw: content.raw, bcc: content.bcc, messageID: content.messageID,
            references: content.references)
        return ReadableMessage(opened, security: security, parts: parts, outerSubject: content.subject)
    }
}

extension MessageContent {
    fileprivate func replacing(text: String) -> MessageContent {
        MessageContent(
            id: id, from: from, to: to, cc: cc, replyTo: replyTo, subject: subject, sentAt: sentAt, text: text, html: nil,
            isTruncated: false, attachments: attachments, protection: .openPGPEncrypted, raw: raw, bcc: bcc, messageID: messageID,
            references: references)
    }
}

/// Peels the protection off one message, from the outside in.
///
/// Only a layer that covers the whole message counts. An encrypted part among others stays a plain
/// attachment, since the parts around it could have been written to leak its contents.
struct Opening {
    private static let maxLayers = 4

    let keys: KeyStore.Material
    /// Addresses in the message's From line, in lower case.
    let senders: Set<String>
    /// When to judge certificates: one that has expired since then was fine at the time.
    let date: Date
    let anchors: [Data]?
    private(set) var security = MessageSecurity()
    /// The certificate behind `security.signature`.
    private(set) var certificate: Data?
    /// How often it was encrypted.
    private var encryptedLayers = 0

    init(keys: KeyStore.Material, senders: Set<String>, date: Date, anchors: [Data]?) {
        self.keys = keys; self.senders = senders; self.date = date; self.anchors = anchors
    }

    /// Returns the innermost contents, or `nil` with `security.problem` set.
    mutating func run(_ message: MIMEPart) -> MIMEPart? {
        var part = message
        for _ in 0..<Self.maxLayers {
            guard let next = peel(part) else { break }
            part = next
        }
        if security.encryption != .none, security.encryptedBy == nil {
            let source = EncryptionSource.find(message, senders: senders)
            // With something encrypted inside, who did that remains open.
            security.encryptedBy = source == .server && encryptedLayers > 1 ? nil : source
            // Servers leave the subject alone. A sender could pretend this, but not with OpenPGP: there
            // the server's own mark would have been found.
            if source == nil, security.encryption == .openPGP, Self.hidesSubject(message, part) { security.encryptedBy = .sender }
        }
        return security.problem == nil ? part : nil
    }

    private static func hidesSubject(_ message: MIMEPart, _ contents: MIMEPart) -> Bool {
        guard contents.protectsHeaders, let subject = contents.header("subject"), let shown = message.header("subject") else { return false }
        return shown != subject && ["...", "[...]", "Encrypted Message"].contains(EncodedWords.decode(shown))
    }

    /// Returns what's inside, or `nil` if there's no layer left or it can't be opened.
    private mutating func peel(_ part: MIMEPart) -> MIMEPart? {
        switch part.type.value {
        case "multipart/encrypted":
            guard part.parts.count >= 2 else { return fail(.damaged, .openPGP) }
            return decryptOpenPGP(part.parts[1].decoded).map(MIMEPart.init)
        case "application/pkcs7-mime", "application/x-pkcs7-mime":
            let data = part.decoded
            switch SMIME.kind(of: data) {
            case .encrypted: return decryptSMIME(data)
            case .signed: return checkSMIME(data, detached: nil)
            case nil: return fail(.damaged, .smime)
            }
        case "multipart/signed":
            guard part.parts.count >= 2 else { return nil }
            let signed = Self.canonical(part.parts[0].raw), signature = part.parts[1]
            switch signature.type.value {
            case "application/pgp-signature":
                let result = try? OpenPGP.verify(signed, signature: signature.decoded, certificates: keys.pgpCertificates)
                note(result.map(judgeOpenPGP) ?? .unknownSigner, .openPGP)
            case "application/pkcs7-signature", "application/x-pkcs7-signature":
                _ = checkSMIME(signature.decoded, detached: signed)
            default:
                note(.unknownSigner, .none)
            }
            return part.parts[0]
        default:
            return nil
        }
    }

    mutating func decryptOpenPGP(_ data: Data) -> Data? {
        do {
            let opened = try OpenPGP.decrypt(data, with: keys.pgpSecrets, certificates: keys.pgpCertificates)
            if security.encryption == .none { security.encryption = .openPGP }
            encryptedLayers += 1
            let signature = judgeOpenPGP(opened)
            // This signature was made while encrypting, which servers don't do, so it doesn't matter whose
            // it is. With S/MIME it's only inside, like in signed mail that a server has encrypted.
            if signature != .none { security.encryptedBy = .sender }
            note(signature, .openPGP)
            return opened.data
        } catch {
            fail(error, .openPGP)
            return nil
        }
    }

    private mutating func decryptSMIME(_ data: Data) -> MIMEPart? {
        do {
            let opened = try SMIME.decrypt(data, with: keys.smimeIdentities)
            if security.encryption == .none { security.encryption = .smime }
            encryptedLayers += 1
            if !opened.isTamperProof { security.allowsRemoteContent = false }
            return MIMEPart(opened.data)
        } catch {
            fail(error, .smime)
            return nil
        }
    }

    private mutating func checkSMIME(_ data: Data, detached: Data?) -> MIMEPart? {
        do {
            let opened = try SMIME.verify(data, detached: detached)
            if security.signature == .none { certificate = opened.certificates.first }
            note(judgeSMIME(opened), .smime)
            return MIMEPart(opened.data)
        } catch {
            note(.unknownSigner, .smime)
            return detached == nil ? fail(.damaged, security.encryption) : nil
        }
    }

    /// The outermost signature is the one that covers everything shown.
    private mutating func note(_ signature: MessageSecurity.Signature, _ kind: MessageSecurity.Encryption) {
        if security.signature == .none, signature != .none { (security.signature, security.signedWith) = (signature, kind) }
    }

    @discardableResult
    private mutating func fail(_ problem: MessageSecurity.Problem, _ encryption: MessageSecurity.Encryption) -> MIMEPart? {
        security.problem = problem
        if security.encryption == .none { security.encryption = encryption }
        return nil
    }

    private mutating func fail(_ failure: CryptoFailure, _ encryption: MessageSecurity.Encryption) {
        let problem: MessageSecurity.Problem = switch failure {
        case .noKey: .noKey
        case .tooLarge: .tooLarge
        case .wrongPassword, .damaged, .internalError: .damaged
        }
        fail(problem, encryption)
    }

    private func judgeOpenPGP(_ opened: Opened) -> MessageSecurity.Signature {
        switch opened.verdict {
        case .notSigned: .none
        case .unknownKey: .unknownSigner
        case .mismatch: .changed
        case .unacceptable: .notAccepted
        case .valid: signer(opened.signerNames.compactMap(KeyStore.email), fallback: opened.signerNames.first)
        }
    }

    private func judgeSMIME(_ opened: Opened) -> MessageSecurity.Signature {
        switch opened.verdict {
        case .notSigned, .unknownKey: return .unknownSigner
        case .mismatch: return .changed
        case .unacceptable: return .notAccepted
        case .valid:
            guard let certificate = opened.certificates.first else { return .unknownSigner }
            let info = CertificateInfo(certificate)
            let signer = signer(info.emails, fallback: info.name)
            return isTrusted(opened.certificates) ? signer : .untrusted(info.emails.first ?? info.name ?? "someone")
        }
    }

    /// With several senders, a signature by one of them doesn't speak for the others.
    private func signer(_ emails: [String], fallback: String?) -> MessageSecurity.Signature {
        if senders.count == 1, let sender = senders.first, emails.contains(sender) { return .valid(by: sender) }
        return .otherSigner(String((emails.first ?? fallback ?? "someone").prefix(200)))
    }

    /// Asks the system whether a trusted authority vouches for the certificate. Doesn't use the
    /// network, because addresses in the certificate would tell its owner that the mail was opened.
    private func isTrusted(_ certificates: [Data]) -> Bool {
        let chain = certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        let policy = SecPolicyCreateWithProperties(kSecPolicyAppleSMIME, nil)
        var trust: SecTrust?
        guard let policy, SecTrustCreateWithCertificates(chain as CFArray, policy, &trust) == errSecSuccess, let trust,
            SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess, SecTrustSetVerifyDate(trust, date as CFDate) == errSecSuccess
        else { return false }
        if let anchors {
            SecTrustSetAnchorCertificates(trust, anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) } as CFArray)
        }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Signatures are made over CRLF line endings, but some servers store mail with plain ones.
    static func canonical(_ bytes: MIMEPart.Bytes) -> Data {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count + bytes.count / 32)
        var previous: UInt8 = 0
        for byte in bytes {
            if byte == 0x0a, previous != 0x0d { result.append(0x0d) }
            result.append(byte)
            previous = byte
        }
        return Data(result)
    }
}
