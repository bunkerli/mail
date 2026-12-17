import CryptoKit
import Foundation

/// Finds out whether a message was already encrypted when it arrived, or only then by the user's mail
/// server ("encryption at rest"). Both look the same from outside, so this goes by evidence and otherwise
/// says nothing.
///
/// The sender's mail server signs a hash of the body (DKIM, RFC 6376). If it still fits, the body was
/// encrypted before it was sent: nobody can know in advance what the server's encryption would give.
enum EncryptionSource {
    private static let maxSignatures = 10

    /// `message` is the whole message as it's stored, and `senders` the addresses it's from.
    static func find(_ message: MIMEPart, senders: Set<String>) -> MessageSecurity.Encrypter? {
        let signatures = message.headers("dkim-signature").prefix(maxSignatures).compactMap(Signature.init).filter { signature in
            // One by somebody in between, such as a forwarding service, may have been made after their own encryption.
            senders.count == 1 && senders.allSatisfy { signature.speaks(for: $0) }
        }
        var body = Body(message.body)
        if signatures.contains(where: { body.hash(isRelaxed: $0.isRelaxed) == $0.bodyHash }) { return .sender }
        // Anyone could write this line, but it only makes their own mail look less protected.
        if message.type.value == "multipart/encrypted", message.opening.contains("Automatically encrypted by Stalwart") { return .server }
        // It did fit when the message arrived, so the body was replaced after that.
        let passed = passed(message)
        if signatures.contains(where: { signature in
            // The name in `header.i` can be below the one that signed.
            passed.contains { $0.selector == signature.selector && ("." + $0.domain).hasSuffix("." + signature.domain) }
        }) { return .server }
        return nil
    }

    /// The signatures that the receiving server found to be right.
    private static func passed(_ message: MIMEPart) -> [(domain: String, selector: String)] {
        guard let result = SenderKey.trustedResult(message.headers("authentication-results"), message.headers("received")) else { return [] }
        return result.split(separator: ";").compactMap { part in
            guard part.prefixMatch(of: /\s*dkim=pass\s/) != nil, let selector = part.firstMatch(of: /\sheader\.s=([a-z0-9._-]+)/)?.1 else { return nil }
            let domain = part.firstMatch(of: /\sheader\.d=([a-z0-9.-]+)/)?.1 ?? part.firstMatch(of: /\sheader\.i=(?:"[^"]*|[^\s@"]*)@([a-z0-9.-]+)/)?.1
            return domain.map { (String($0), String(selector)) }
        }
    }

    private struct Signature {
        let domain: String, selector: String, bodyHash: Data, isRelaxed: Bool

        init?(_ header: String) {
            var tags: [String: String] = [:]
            for tag in header.split(separator: ";") {
                guard let equals = tag.firstIndex(of: "=") else { continue }
                tags[tag[..<equals].trimmingCharacters(in: .whitespaces)] = tag[tag.index(after: equals)...].filter { !$0.isWhitespace }
            }
            // With a length, it says nothing about what comes after that. Other hashes are too weak or unknown.
            guard tags["l"] == nil, tags["a"]?.lowercased().hasSuffix("-sha256") == true, let domain = tags["d"]?.lowercased(), domain.contains("."),
                let selector = tags["s"]?.lowercased(), let hash = tags["bh"].flatMap({ Data(base64Encoded: $0) }), hash.count == SHA256.byteCount
            else { return nil }
            (self.domain, self.selector, bodyHash) = (domain, selector, hash)
            isRelaxed = (tags["c"]?.lowercased().split(separator: "/").dropFirst().first ?? "simple") == "relaxed"
        }

        /// Companies often sign for all their names below one domain, and the other way round.
        func speaks(for address: String) -> Bool {
            guard let host = address.split(separator: "@").last.map(String.init) else { return false }
            return host == domain || host.hasSuffix("." + domain) || domain.hasSuffix("." + host)
        }
    }

    /// Hashes the body in the two ways that DKIM allows, once at most.
    private struct Body {
        private let bytes: MIMEPart.Bytes
        private var known: [Bool: Data] = [:]
        init(_ bytes: MIMEPart.Bytes) { self.bytes = bytes }

        mutating func hash(isRelaxed: Bool) -> Data {
            if let hash = known[isRelaxed] { return hash }
            let hash = Data(SHA256.hash(data: EncryptionSource.canonicalBody(bytes, isRelaxed: isRelaxed)))
            known[isRelaxed] = hash
            return hash
        }
    }

    /// RFC 6376, section 3.4. Empty lines at the end don't count, and if relaxed, neither does how wide spaces are.
    static func canonicalBody(_ bytes: MIMEPart.Bytes, isRelaxed: Bool) -> Data {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count + bytes.count / 32 + 2)
        /// Where the result ends without empty lines.
        var end = 0
        var hasSpace = false
        func finishLine() {
            hasSpace = false
            result += [0x0d, 0x0a]
        }
        var position = bytes.startIndex
        while position < bytes.endIndex {
            let byte = bytes[position]
            position += 1
            if byte == 0x0a || byte == 0x0d && position < bytes.endIndex && bytes[position] == 0x0a {
                if byte == 0x0d { position += 1 }
                finishLine()
            } else if isRelaxed, byte == 0x20 || byte == 0x09 {
                hasSpace = true
            } else {
                if hasSpace { result.append(0x20) }
                hasSpace = false
                result.append(byte)
                end = result.count
            }
        }
        result.removeLast(result.count - end)
        if !isRelaxed || !result.isEmpty { result += [0x0d, 0x0a] }
        return Data(result)
    }
}
