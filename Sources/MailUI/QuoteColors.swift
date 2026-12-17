#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MailEngine

/// Colours what an answer quotes, by how often it was quoted. The text stays as it is, marks included.
///
/// The text view asks for each paragraph as it comes into view, so a long message costs nothing extra.
final class QuoteColors: NSObject, NSTextContentStorageDelegate {
    #if os(macOS)
    private static let colors: [NSColor] = [.systemBlue, .systemPurple, .systemOrange]
    #else
    private static let colors: [UIColor] = [.systemBlue, .systemPurple, .systemOrange]
    #endif
    /// Longer ones are rare, and only their start matters.
    private static let maxStart = 40

    func textContentStorage(_ storage: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        guard let text = storage.textStorage, range.length > 0 else { return nil }
        let start = text.mutableString.substring(with: NSRange(location: range.location, length: min(range.length, Self.maxStart)))
        let level = Quote.marks(in: start).level
        guard level > 0 else { return nil }
        let paragraph = NSMutableAttributedString(attributedString: text.attributedSubstring(from: range))
        paragraph.addAttribute(
            .foregroundColor, value: Self.colors[(level - 1) % Self.colors.count], range: NSRange(location: 0, length: paragraph.length))
        return NSTextParagraph(attributedString: paragraph)
    }
}
