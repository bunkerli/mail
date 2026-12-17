import Foundation

/// How plain text marks what it quotes: each line starts with one ">" for every answer since.
public enum Quote {
    /// Someone could nest them without end. Further marks stay part of the text.
    static let maxLevel = 10

    /// How often a line was quoted, and how long its marks are, counted in UTF-16 like all positions in text
    /// views. Looks only at the start of the line.
    public static func marks(in line: some StringProtocol) -> (level: Int, length: Int) {
        var level = 0, length = 0, position = 0
        for unit in line.utf16 {
            position += 1
            if unit == 0x3e, level < maxLevel {
                level += 1
                length = position
            } else if unit == 0x20, length == position - 1, level > 0 {
                continue  // Some programs write "> >" and some ">>".
            } else {
                break
            }
        }
        // The space before the text belongs to the marks.
        if level > 0, line.utf16.dropFirst(length).first == 0x20 { length += 1 }
        return (level, length)
    }

    /// The line, quoted `level` times.
    static func line(_ line: some StringProtocol, level: Int = 1) -> String {
        guard level > 0 else { return String(line) }
        return String(repeating: ">", count: level) + (line.isEmpty || line.hasPrefix(">") ? "" : " ") + line
    }

    /// Bars at the side, in another colour for each level. Gives way to any style of the message itself.
    static let style: String = {
        let quote = "blockquote[type=cite]", colors = ["#0a84ff", "#bf5af2", "#ff9f0a"]
        let levels = (1...maxLevel).map { level in
            let nested = Array(repeating: quote, count: level).joined(separator: " ")
            return ":where(\(nested)){border-left-color:\(colors[(level - 1) % colors.count])}"
        }
        return ":where(\(quote)){margin:8px 0;padding:0 0 0 10px;border-left:2px solid}" + levels.joined()
    }()
}
