import CryptoKit
import Foundation
import JMAP

/// Where to ask for the key of someone the user is writing to.
public protocol KeyDirectory: Sendable {
    /// What's published for this address, unchecked. `nil` means nothing is, and an error that
    /// nobody could be asked.
    func openPGPKey(for address: String) async throws -> Data?
}

/// Asks the recipient's own mail domain (a "Web Key Directory"), and nobody else. Their mail server
/// gets the message anyway, so it learns little from being asked.
public struct WebKeyDirectory: KeyDirectory {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let maxBytes = 256 << 10
    private let fetch: Fetch

    public init() {
        let transport = URLSessionTransport()
        self.init { try await transport.data(for: $0, limit: Self.maxBytes) }
    }

    init(fetch: @escaping Fetch) { self.fetch = fetch }

    public func openPGPKey(for address: String) async throws -> Data? {
        for url in Self.urls(for: address) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            // By default it would name the system and its version.
            request.setValue("Bunkerli Mail", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await fetch(request)
                switch response.statusCode {
                case 200: return data
                case 500...: throw URLError(.badServerResponse)
                // A redirect isn't followed: it would take the address somewhere else.
                default: return nil
                }
            } catch let error as URLError where [.cannotFindHost, .dnsLookupFailed].contains(error.code) {
                continue  // Only a missing first server is a reason to ask the second.
            }
        }
        return nil
    }

    /// The two places the standard names, in order.
    static func urls(for address: String) -> [URL] {
        guard let at = address.lastIndex(of: "@") else { return [] }
        let user = address[..<at], domain = address[address.index(after: at)...].lowercased()
        // Names that only mean something on this network, and numeric addresses, aren't mail domains.
        let labels = domain.split(separator: ".")
        guard labels.count > 1, let last = labels.last, !last.allSatisfy(\.isNumber),
            !["localhost", "local", "lan", "home", "internal", "test", "invalid", "onion", "arpa"].contains(last)
        else { return [] }
        let name = zBase32(Insecure.SHA1.hash(data: Data(user.lowercased().utf8)))
        return [("openpgpkey.\(domain)", "/\(domain)"), (domain, "")].compactMap { host, folder in
            var components = URLComponents()
            components.scheme = "https"
            components.host = host
            components.path = "/.well-known/openpgpkey\(folder)/hu/\(name)"
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            components.percentEncodedQuery = "l=" + (user.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
            return components.url
        }
    }

    private static func zBase32(_ bytes: some Sequence<UInt8>) -> String {
        let alphabet = Array("ybndrfg8ejkmcpqxot1uwisza345h769")
        var result = "", buffer = 0, bits = 0
        for byte in bytes {
            buffer = (buffer << 8 | Int(byte)) & 0xffff
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(alphabet[buffer >> bits & 31])
            }
        }
        return result  // A SHA-1 hash divides evenly, so nothing is left over.
    }
}

/// A key that someone's mail program sent along in a header (Autocrypt).
enum SenderKey {
    /// The key, if the message has exactly one for its only sender, and the server that received it
    /// checked that it really comes from the sender's domain. Without that check, anyone could plant
    /// a key, and what the user writes would be unreadable for the real person.
    static func find(from: [MailAddress], autocrypt: [String], results: [String], received: [String]) -> Data? {
        guard from.count == 1, let sender = AddressList.normalized(from[0].email)?.lowercased(),
            isConfirmed(sender.split(separator: "@").last.map(String.init) ?? "", results, received)
        else { return nil }
        let keys = autocrypt.prefix(10).compactMap { key(in: $0, for: sender) }
        return keys.count == 1 ? keys[0] : nil
    }

    /// What the receiving server found out, in lower case. Servers add their own results above anything
    /// the sender wrote, so only the first one counts.
    static func trustedResult(_ results: [String], _ received: [String]) -> String? {
        guard let result = results.first?.lowercased(), let hop = received.first?.lowercased(),
            let server = hop.firstMatch(of: /\sby\s+([a-z0-9.-]+)/)?.1,
            let checker = result.firstMatch(of: /^\s*([a-z0-9.-]+)[\s;]/)?.1, server == checker
        else { return nil }
        return result
    }

    static func isConfirmed(_ domain: String, _ results: [String], _ received: [String]) -> Bool {
        guard let result = trustedResult(results, received),
            // Parts of it repeat what the sender said, such as an address. More than one verdict
            // means that someone has slipped in their own.
            result.matches(of: /(?:^|[^a-z0-9._-])dmarc\s*=/).count == 1,
            let verdict = result.firstMatch(of: /;\s*dmarc=pass(?:\s[^;]*?)?\sheader\.from=([a-z0-9.-]+)(?:[\s;]|$)/)
        else { return false }
        return verdict.1 == domain
    }

    private static func key(in header: String, for sender: String) -> Data? {
        guard header.utf8.count < 64 << 10 else { return nil }
        var address: String?, key: Data?
        for attribute in header.split(separator: ";") {
            guard let equals = attribute.firstIndex(of: "=") else { continue }
            let value = attribute[attribute.index(after: equals)...]
            switch attribute[..<equals].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "addr": address = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            case "keydata": key = Data(base64Encoded: String(value.filter { !$0.isWhitespace }))
            case "prefer-encrypt": break
            // Names without an underscore change the meaning, so a header with unknown ones is void.
            case let name: if !name.hasPrefix("_") { return nil }
            }
        }
        return address == sender ? key : nil
    }
}
