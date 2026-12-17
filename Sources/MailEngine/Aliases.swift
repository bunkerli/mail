import Foundation

/// What the user decided about an account's aliases.
public struct AliasSettings: Codable, Sendable, Hashable {
    /// Addresses the server doesn't list. `*@example.com` stands for a whole domain.
    public var added: [String] = []
    /// Addresses from the server that are like the main one, and don't count as aliases.
    public var ignored: Set<String> = []
    public init(added: [String] = [], ignored: Set<String> = []) { self.added = added; self.ignored = ignored }

    /// What someone typed as an alias, or `nil` if it isn't an address or `*@domain`.
    public static func address(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("*@") || text.hasPrefix("@") {
            let domain = text.drop { $0 == "*" }
            return AddressList.normalized("any" + domain).map { "*" + $0.dropFirst(3) }
        }
        return AddressList.normalized(text)
    }
}

/// Who really wrote a message that came through an alias, and which alias that was.
public struct AliasOrigin: Sendable, Hashable {
    /// `nil` if the message says itself who sent it.
    public let sender: MailAddress?
    /// The address it was sent to, if it's one of the user's.
    public let alias: String?
    /// Who passed it on, if it wasn't the user's own server.
    public let service: Relay.Service?
}

/// A forwarding service puts its own address in place of the sender's, so that answers go back through
/// it. This is what it says about the real sender.
public struct Relay: Codable, Sendable, Hashable {
    public enum Service: String, Codable, Sendable { case simpleLogin, addy, firefox, duckDuckGo, apple }

    let service: Service
    /// Where the service sent it from, as confirmed by the receiving server.
    let domain: String
    let name: String?
    /// `nil` if the service doesn't say it clearly.
    let email: String?

    private static let domains: [(String, Service)] = [
        ("simplelogin.co", .simpleLogin), ("simplelogin.com", .simpleLogin), ("simplelogin.io", .simpleLogin), ("aleeas.com", .simpleLogin),
        ("slmail.me", .simpleLogin), ("passmail.net", .simpleLogin), ("passmail.com", .simpleLogin),
        ("addy.io", .addy), ("anonaddy.com", .addy), ("anonaddy.me", .addy),
        ("mozmail.com", .firefox), ("relay.firefox.com", .firefox), ("duck.com", .duckDuckGo),
        ("privaterelay.appleid.com", .apple), ("private.icloud.com", .apple), ("icloud.com", .apple),
    ]

    /// Anyone can write a message that looks forwarded, and choose the "real" sender. So the domain has
    /// to belong to the service, or be one that the user has an alias for.
    func isTrusted(_ ownDomains: Set<String>) -> Bool { Self.known(domain) == service || ownDomains.contains(domain) }

    fileprivate static func known(_ domain: String) -> Service? {
        domains.first { domain == $0.0 || domain.hasSuffix("." + $0.0) }?.1
    }

    /// Reads the sender from a forwarded message's `From`, or from addy.io's `X-AnonAddy-Original-Sender`
    /// headers, which come with an alias in `From` when that's all it says. Says nothing about whether it's true.
    static func read(_ from: [MailAddress], originalSender: [String] = []) -> Relay? {
        let found = readFrom(from)
        // A name such as "Orders at example.io" also looks like SimpleLogin's way, but addy.io's header is clearer.
        if let found, found.service != .simpleLogin || found.email == nil || originalSender.isEmpty || known(found.domain) == .simpleLogin { return found }
        // Only one, or someone could have written their own before addy.io added its.
        guard from.count == 1, originalSender.count == 1, let address = AddressList.normalized(from[0].email),
            let domain = address.split(separator: "@").last.map({ $0.lowercased() }), known(domain) ?? .addy == .addy,
            case let stated = AddressList.parse(originalSender[0].trimmingCharacters(in: .whitespacesAndNewlines)).addresses, stated.count == 1,
            let email = AddressList.normalized(stated[0].email)
        else { return nil }
        let name = from[0].name.flatMap { $0.isEmpty || $0 == from[0].email ? nil : String($0.prefix(300)) }
        return Relay(service: .addy, domain: domain, name: name == email ? nil : name, email: email)
    }

    private static func readFrom(_ from: [MailAddress]) -> Relay? {
        guard from.count == 1, let address = AddressList.normalized(from[0].email), let at = address.lastIndex(of: "@") else { return nil }
        let user = address[..<at], domain = address[address.index(after: at)...].lowercased()
        let name = from[0].name.flatMap { $0.isEmpty || $0 == from[0].email ? nil : String($0.prefix(300)) }
        func relay(_ service: Service, _ name: String?, _ email: String?) -> Relay {
            let email = email.flatMap(AddressList.normalized)
            return Relay(service: service, domain: domain, name: name == email ? nil : name, email: email)
        }
        switch known(domain) {
        case .apple:
            // ada_at_example_com_x1y2z3@…, where an underscore may have been any sign. So don't guess.
            return user.contains("_at_") ? relay(.apple, name, nil) : nil
        case .duckDuckGo:
            // ada_at_example.com_alias@duck.com
            guard let marker = user.range(of: "_at_", options: .backwards), let end = user[marker.upperBound...].lastIndex(of: "_") else { return nil }
            return relay(.duckDuckGo, name, "\(user[..<marker.lowerBound])@\(user[marker.upperBound..<end])")
        case .firefox:
            // "Ada <ada@example.com> [via Relay]"
            guard let name, name.hasSuffix("[via Relay]") else { return nil }
            let sender = AddressList.parse(String(name.dropLast(11)).trimmingCharacters(in: .whitespaces)).addresses.first
            return relay(.firefox, sender?.name, sender?.email)
        case .simpleLogin, .addy, nil:
            // alias+ada=example.com@…
            if let plus = user.firstIndex(of: "+"), let equals = user.lastIndex(of: "="), plus < equals {
                return relay(.addy, name, "\(user[user.index(after: plus)..<equals])@\(user[user.index(after: equals)...])")
            }
            // "Ada - ada at example.com", "Ada - ada(a)example.com" or only the second half.
            if let name {
                let dash = name.range(of: " - ", options: .backwards)
                let spelled = dash.map { String(name[$0.upperBound...]) } ?? name
                let email = spelled.replacing("(a)", with: "@").replacing(" at ", with: "@")
                if email != spelled, email.split(separator: "@").last?.contains(".") == true, AddressList.normalized(email) != nil {
                    return relay(.simpleLogin, dash.map { String(name[..<$0.lowerBound]) }, email)
                }
            }
            return known(domain) == .simpleLogin ? relay(.simpleLogin, name, nil) : nil
        }
    }

    /// Adds what the headers say, and drops everything that the receiving server hasn't confirmed.
    func confirmed(results: [String], received: [String], type: String?, originalFrom: String?) -> Relay? {
        guard SenderKey.isConfirmed(domain, results, received) else { return nil }
        guard service == .simpleLogin else { return self }
        // It also sends mail of its own.
        guard type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "forward" else { return nil }
        let stated = originalFrom.flatMap { AddressList.parse($0).addresses.first?.email }
        return Relay(service: service, domain: domain, name: name, email: stated ?? email)
    }
}

extension Relay {
    /// Where an answer to mail from addy.io goes when its `From` is only the alias: `alias+ada=example.org@…`,
    /// which addy.io passes on to ada@example.org from the alias. `nil` for everything else.
    static func replyAddress(for origin: AliasOrigin, from: [MailAddress]) -> MailAddress? {
        guard origin.service == .addy, let sender = origin.sender, from.count == 1, let alias = AddressList.normalized(from[0].email),
            let at = alias.lastIndex(of: "@"), let senderAt = sender.email.lastIndex(of: "@")
        else { return nil }
        // Already the address to answer.
        guard !alias[..<at].contains("=") else { return nil }
        let email = "\(alias[..<at])+\(sender.email[..<senderAt])=\(sender.email[sender.email.index(after: senderAt)...])\(alias[at...])"
        return AddressList.normalized(email).map { MailAddress(name: sender.name, email: $0) }
    }

    /// "Ada <ada@example.org> via shop@alias.example" for addresses that addy.io passes on, so the user can see who
    /// an answer really reaches. `ownDomain` is where the message is sent from: only addresses there or at addy.io count.
    static func describeRecipients(_ text: String, ownDomain: String?) -> [String] {
        AddressList.parse(text).addresses.prefix(20).compactMap { address -> String? in
            guard let relay = readFrom([address]), relay.service == .addy, let email = relay.email,
                known(relay.domain) == .addy || relay.domain == ownDomain?.lowercased(),
                let at = address.email.lastIndex(of: "@"), let local = address.email[..<at].split(separator: "+").first
            else { return nil }
            let name = relay.name.map { "\($0) " } ?? ""
            return "\(name)<\(email)> via \(local)@\(relay.domain)"
        }
    }

    /// Firefox Relay only passes on answers to its own messages. A new one wouldn't reach anyone.
    static func canStart(with email: String) -> Bool {
        email.split(separator: "@").last.map { known(String($0)) != .firefox } ?? false
    }
}

/// Tells which messages came through an alias.
struct AliasRules: Sendable, Equatable {
    private var addresses: Set<String> = []
    /// Domains where every address is the user's.
    private var domains: Set<String> = []
    private let main: String
    /// Every address of the user's, aliases or not.
    private var own: Set<String> = []

    /// `identities` are the addresses that the server lists.
    init(main: String = "", identities: [MailIdentity] = [], settings: AliasSettings = .init()) {
        self.main = main.lowercased()
        own = Set(identities.map { $0.email.lowercased() } + settings.added + (main.isEmpty ? [] : [main.lowercased()]))
        for address in identities.map({ $0.email.lowercased() }).filter({ !settings.ignored.contains($0) }) + settings.added {
            if address.hasPrefix("*@") { domains.insert(String(address.dropFirst(2))) } else if address != self.main { addresses.insert(address) }
        }
    }

    private func owns(_ address: String) -> Bool {
        address != main && (addresses.contains(address) || address.split(separator: "@").last.map { domains.contains(String($0)) } ?? false)
    }

    var mainAddress: String { main }
    /// Whether someone who knows this address of the user's doesn't know the main one.
    func isAlias(_ address: String) -> Bool { owns(address.lowercased()) }

    func isUser(_ address: String) -> Bool {
        let address = address.lowercased()
        return own.contains(address) || own.contains("*" + address.drop { $0 != "@" })
    }

    func origin(of row: MessageRow) -> AliasOrigin? {
        origin(from: row.from.first?.email, to: row.recipients, deliveredTo: row.deliveredTo, through: row.relay)
    }

    func origin(from: String?, to recipients: [String], deliveredTo: [String], through relay: Relay?) -> AliasOrigin? {
        // What the user sent from an alias didn't come in through it.
        guard let from, case let sender = from.lowercased(), sender != main, !addresses.contains(sender) else { return nil }
        let relay = relay.flatMap { $0.isTrusted(domains) ? $0 : nil }
        // Mail that also went to the main address has already shown the sender who this is.
        let alias = recipients.contains(main) ? nil : (recipients + deliveredTo).first(where: owns)
        if let relay {
            let sender = MailAddress(name: relay.name, email: relay.email ?? from)
            return AliasOrigin(sender: sender, alias: alias ?? recipients.first { $0 != main }, service: relay.service)
        }
        return alias.map { AliasOrigin(sender: nil, alias: $0, service: nil) }
    }
}
