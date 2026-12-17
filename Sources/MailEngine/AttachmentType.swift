import Foundation
import UniformTypeIdentifiers

/// What an attachment is, and what's safe to do with it. The sender chose its name and type, so neither
/// is trusted.
public struct AttachmentType: Sendable, Equatable {
    public enum Preview: Sendable, Equatable {
        /// The system's preview, which needs a file.
        case quickLook
        /// Shown by Bunkerli Mail itself, like a message. Nothing is saved, and no one is contacted.
        case text, html, image, pdf
        case unavailable
    }

    /// A file name that can't point to another folder, with an ending that matches what it is.
    public let fileName: String
    public let type: UTType?

    public init(_ attachment: MessageContent.Attachment) {
        // Also drops the signs that turn the writing direction around, which can hide the real ending.
        let visible = (attachment.name ?? "").unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
        let name = String(String.UnicodeScalarView(visible)).replacing("/", with: "-").replacing(":", with: "-")
        let stated = UTType(mimeType: attachment.type.lowercased())
        var ending = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        // Without an ending that means something, other programs wouldn't know what it is.
        if UTType(filenameExtension: ending)?.isDynamic ?? true, stated != .data, let usual = stated?.preferredFilenameExtension {
            if !ending.isEmpty { base += "." + ending }
            ending = usual
        }
        base = String(base.drop { $0 == "." || $0 == " " }.prefix(150))
        if base.isEmpty { base = "Attachment" }
        ending = String(ending.prefix(40))
        fileName = ending.isEmpty ? base : base + "." + ending
        // Other programs go by the ending, so it counts for more than what the message says.
        type = UTType(filenameExtension: ending).flatMap { $0.isDynamic ? nil : $0 } ?? stated
    }

    /// `isDecrypted` means that it came out of an encrypted message, so it mustn't be written to disk
    /// just to look at it.
    public func preview(isDecrypted: Bool) -> Preview {
        guard let type, canOpen else { return .unavailable }
        // Quick Look could load what these refer to, which would tell the sender about it.
        if type.conforms(to: .html) || type.identifier == "public.xhtml" { return .html }
        if type.conforms(to: .svg) { return .image }
        if [.webArchive, .emailMessage].contains(where: type.conforms) || ["org.ietf.mhtml", "com.apple.mail.emlx"].contains(type.identifier) { return .text }
        guard isDecrypted else { return .quickLook }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        return type.conforms(to: .text) ? .text : .unavailable
    }

    /// Whether it may be handed to another app. Programs, scripts, and files that point somewhere else
    /// can only be saved, so that running one is never a single click away.
    public var canOpen: Bool {
        guard let type else { return false }
        let names = [
            "com.apple.installer-package-archive", "com.apple.installer-package", "com.apple.installer-meta-package", "com.apple.terminal.settings",
            "com.apple.terminal.shell-script", "com.apple.shortcut", "com.apple.mobileconfig", "com.apple.configprofile", "com.sun.java-archive",
            "public.iso-image", "com.apple.safari.bookmark", "com.apple.mobileprovision", "com.apple.provisionprofile",
            "com.apple.web-internet-location", "com.apple.internet-location", "com.apple.file-internet-location", "com.apple.automator-workflow",
        ].compactMap { UTType($0) }
        let risky: [UTType] = [.executable, .script, .application, .diskImage, .internetLocation, .bundle, .framework, .symbolicLink, .aliasFile] + names
        return !risky.contains(where: type.conforms)
            && !["command", "tool", "fileloc", "inetloc", "webloc", "url", "jar", "workflow", "mobileconfig", "scpt", "action", "exe", "msi", "desktop"]
                .contains((fileName as NSString).pathExtension.lowercased())
    }
}

extension ReadableMessage {
    /// Whether its attachments may have come out of an encrypted message. That can be so even if there was
    /// a problem, because a message can be encrypted twice.
    public var isDecrypted: Bool { security.encryption != .none }

    private static let maxPreviewText = 1 << 20

    /// Doesn't cut a character in half, which would make the rest look like another encoding.
    private static func beginning(of data: Data) -> Data {
        guard data.count > maxPreviewText else { return data }
        var part = data.prefix(maxPreviewText)
        while let last = part.last, last & 0xc0 == 0x80, maxPreviewText - part.count < 3 { part.removeLast() }
        if let last = part.last, last >= 0xc0 { part.removeLast() }
        return part
    }

    /// An attachment made into a page, shown with the same protection as a message. Text is cut off if
    /// it's very long.
    @concurrent
    public static func page(for data: Data, _ preview: AttachmentType.Preview, type: UTType?) async -> ReadableMessage? {
        var text = "", html: String?, images: [MessageContent.Attachment] = []
        let isCut = data.count > maxPreviewText
        switch preview {
        case .text: text = Charset.decode(beginning(of: data), nil)
        case .html: html = Charset.decode(beginning(of: data), nil)
        case .image:
            html = "<style>body{margin:0;display:flex;min-height:100vh;align-items:center;justify-content:center}img{max-height:100vh}</style><img src='cid:preview'>"
            images = [.init(id: .init(rawValue: "preview"), name: nil, type: type?.preferredMIMEType ?? "image/png", size: data.count, contentID: "preview")]
        case .quickLook, .pdf, .unavailable: return nil
        }
        return ReadableMessage(MessageContent(
            id: .init(rawValue: "preview \(UUID())"), from: [], to: [], cc: [], replyTo: [], subject: "", sentAt: nil, text: text, html: html,
            isTruncated: isCut && preview != .image, attachments: images, protection: .none, raw: nil), isFile: true)
    }
}
