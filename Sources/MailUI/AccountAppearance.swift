#if os(macOS)
import AppKit
#else
import UIKit
#endif
import MailEngine
import SwiftUI

#if os(macOS)
typealias PlatformColor = NSColor
#else
typealias PlatformColor = UIColor
#endif

extension AccountColor {
    var platformColor: PlatformColor {
        switch self {
        case .blue: .systemBlue
        case .orange: .systemOrange
        case .green: .systemGreen
        case .purple: .systemPurple
        case .pink: .systemPink
        case .teal: .systemTeal
        case .red: .systemRed
        case .brown: .systemBrown
        }
    }

    #if os(macOS)
    var nsColor: NSColor { platformColor }
    var color: Color { Color(nsColor: platformColor) }
    #else
    var color: Color { Color(uiColor: platformColor) }
    #endif
    var name: String { rawValue.capitalized }
}

#if os(macOS)
/// The small colored label that says which account a message belongs to. A plain view, because the
/// message list draws one in every row.
final class AccountTagView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var color = NSColor.systemBlue
    /// On a selected row, where the account's color could be hard to read.
    var isOnAccent = false { didSet { if isOnAccent != oldValue { restyle() } } }

    init() {
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor), heightAnchor.constraint(equalToConstant: 16),
        ])
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ style: AccountStyle) {
        label.stringValue = String(style.name.prefix(40))
        color = style.color.nsColor
        setAccessibilityLabel("Account \(style.name)")
        restyle()
    }

    private func restyle() {
        // A bit darker or lighter than the color itself, so small text stays readable.
        let color = color
        label.textColor = isOnAccent ? .white : NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return color.blended(withFraction: isDark ? 0.35 : 0.4, of: isDark ? .white : .black) ?? color
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        (isOnAccent ? NSColor.white.withAlphaComponent(0.25) : color.withAlphaComponent(0.18)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

struct AccountTag: View {
    let style: AccountStyle

    var body: some View {
        // Lines up with text beside it.
        AccountTagRepresentable(style: style).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
    }
}

private struct AccountTagRepresentable: NSViewRepresentable {
    let style: AccountStyle
    func makeNSView(context: Context) -> AccountTagView { AccountTagView() }
    func updateNSView(_ view: AccountTagView, context: Context) { view.show(style) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AccountTagView, context: Context) -> CGSize? {
        let size = nsView.fittingSize
        return CGSize(width: min(size.width, 160), height: 16)
    }
}
#else
/// The small colored label that says which account a message belongs to.
struct AccountTag: View {
    let style: AccountStyle

    var body: some View {
        Text(style.name.prefix(40)).font(.caption2.weight(.semibold)).lineLimit(1)
            .foregroundStyle(style.color.color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(style.color.color.opacity(0.18), in: .rect(cornerRadius: 5))
            .accessibilityLabel("Account \(style.name)")
    }
}
#endif

/// A hat and glasses. The system has no such symbol.
private enum Incognito {
    static let size = CGSize(width: 16, height: 14), name = "Through an alias"

    /// The origin is at the bottom left.
    static func draw(in context: CGContext) {
        context.setFillColor(gray: 0, alpha: 1)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.move(to: CGPoint(x: 4, y: 8.6))
        context.addLine(to: CGPoint(x: 5.1, y: 12.6))
        context.addCurve(to: CGPoint(x: 6.6, y: 13.2), control1: CGPoint(x: 5.3, y: 13.5), control2: CGPoint(x: 6, y: 13.6))
        context.addCurve(to: CGPoint(x: 9.4, y: 13.2), control1: CGPoint(x: 7.6, y: 12.7), control2: CGPoint(x: 8.4, y: 12.7))
        context.addCurve(to: CGPoint(x: 10.9, y: 12.6), control1: CGPoint(x: 10, y: 13.6), control2: CGPoint(x: 10.7, y: 13.5))
        context.addLine(to: CGPoint(x: 12, y: 8.6))
        context.closePath()
        context.fillPath()
        context.addPath(CGPath(roundedRect: CGRect(x: 0.5, y: 6.9, width: 15, height: 1.4), cornerWidth: 0.7, cornerHeight: 0.7, transform: nil))
        context.fillPath()
        context.addEllipse(in: CGRect(x: 2.4, y: 1, width: 4.2, height: 4.2))
        context.addEllipse(in: CGRect(x: 9.4, y: 1, width: 4.2, height: 4.2))
        context.move(to: CGPoint(x: 6.6, y: 3.4))
        context.addCurve(to: CGPoint(x: 9.4, y: 3.4), control1: CGPoint(x: 7.4, y: 4.3), control2: CGPoint(x: 8.6, y: 4.3))
        context.setLineWidth(1.2)
        context.strokePath()
    }
}

#if os(macOS)
extension NSImage {
    /// Follows the text color, like the system's own symbols.
    static let incognito: NSImage = {
        let image = NSImage(size: Incognito.size, flipped: false) { _ in
            if let context = NSGraphicsContext.current?.cgContext { Incognito.draw(in: context) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = Incognito.name
        return image
    }()
}

extension Image {
    static var incognito: Image { Image(nsImage: .incognito) }
}
#else
extension UIImage {
    /// Follows the text color, like the system's own symbols.
    @MainActor static let incognito: UIImage = {
        let image = UIGraphicsImageRenderer(size: Incognito.size).image { context in
            context.cgContext.translateBy(x: 0, y: Incognito.size.height)
            context.cgContext.scaleBy(x: 1, y: -1)
            Incognito.draw(in: context.cgContext)
        }
        .withRenderingMode(.alwaysTemplate)
        image.accessibilityLabel = Incognito.name
        return image
    }()
}

extension Image {
    @MainActor static var incognito: Image { Image(uiImage: .incognito) }
}
#endif

extension AliasOrigin {
    /// What the incognito icon means for this message.
    var text: String {
        let passedOn = service.map { " and passed on by \($0.name)" } ?? ""
        return alias.map { "Sent to your alias \($0.prefix(100))\(passedOn)" } ?? service.map { "Passed on by \($0.name)" } ?? "Sent to an alias"
    }
}

extension Relay.Service {
    var name: String {
        switch self {
        case .simpleLogin: "SimpleLogin"
        case .addy: "addy.io"
        case .firefox: "Firefox Relay"
        case .duckDuckGo: "DuckDuckGo"
        case .apple: "Hide My Email"
        }
    }
}
