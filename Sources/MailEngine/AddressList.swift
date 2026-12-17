import Foundation

/// Addresses as people type them: `Ada <ada@example.com>, "Lind, Jo" <jo@example.com>; bob@example.com`
enum AddressList {
    /// Also returns the entries that aren't addresses, as typed.
    static func parse(_ text: String) -> (addresses: [MailAddress], invalid: [String]) {
        var addresses: [MailAddress] = [], invalid: [String] = []
        for entry in entries(text) {
            var name: String?, email = Substring(entry)
            if entry.hasSuffix(">"), let start = entry.lastIndex(of: "<") {
                name = unquoted(entry[..<start].trimmingCharacters(in: .whitespaces))
                email = entry[entry.index(after: start)...].dropLast()
            }
            if let email = normalized(email.trimmingCharacters(in: .whitespaces)) {
                addresses.append(MailAddress(name: name.flatMap { $0.isEmpty ? nil : $0 }, email: email))
            } else {
                invalid.append(String(entry.prefix(200)))
            }
        }
        return (addresses, invalid)
    }

    /// The reverse of `parse`.
    static func format(_ addresses: [MailAddress]) -> String {
        addresses.map { address in
            guard let name = address.name, !name.isEmpty, name != address.email else { return address.email }
            let needsQuotes = name.contains { "\",;:<>@()[]\\".contains($0) || $0.isNewline }
            return "\(needsQuotes ? quoted(name) : name) <\(address.email)>"
        }.joined(separator: ", ")
    }

    static func quoted(_ name: String) -> String {
        "\"" + name.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }

    /// `nil` unless it's a plain address. Converts the domain to the form that mail servers use.
    static func normalized(_ email: String) -> String? {
        guard email.utf8.count <= 254, let at = email.lastIndex(of: "@") else { return nil }
        let user = email[..<at], domain = email[email.index(after: at)...]
        let allowed = { (character: Character) in
            character.isASCII && (character.isLetter || character.isNumber || "!#$%&'*+-/=?^_`{|}~.".contains(character))
        }
        guard !user.isEmpty, user.allSatisfy(allowed), !user.hasPrefix("."), !user.hasSuffix("."), !user.contains("..") else { return nil }
        var host = String(domain)
        if !host.allSatisfy(\.isASCII) {
            var components = URLComponents()
            components.host = host
            host = components.encodedHost ?? ""
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isHost = !labels.isEmpty && labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        return isHost ? "\(user)@\(host)" : nil
    }

    /// Takes off the last entry, which may not be finished yet. What comes before it can be put back as it is.
    static func splitLast(_ text: String) -> (before: String, last: String) {
        let last = split(text).last ?? ""
        let before = text.dropLast(last.count)
        let gap = before.isEmpty || before.last?.isNewline == true ? "" : " "
        return (before + gap, last.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func entries(_ text: String) -> [String] {
        split(text).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// At commas, semicolons and line breaks, except inside quotation marks and `<>`.
    private static func split(_ text: String) -> [String] {
        var entries = [""], isQuoted = false, isEscaped = false, isInside = false
        for character in text {
            if !isQuoted, !isInside, character == "," || character == ";" || character.isNewline {
                entries.append("")
                continue
            }
            switch character {
            case "\"" where !isEscaped: isQuoted.toggle()
            case "<" where !isQuoted: isInside = true
            case ">" where !isQuoted: isInside = false
            default: break
            }
            isEscaped = isQuoted && character == "\\" && !isEscaped
            entries[entries.count - 1].append(character)
        }
        return entries
    }

    private static func unquoted(_ name: String) -> String {
        guard name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") else { return name }
        return String(name.dropFirst().dropLast()).replacing(/\\(.)/) { $0.1 }
    }
}
