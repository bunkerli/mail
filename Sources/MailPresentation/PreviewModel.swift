import Foundation
import MailEngine
import Observation

/// Copies of attachments for Quick Look and other apps. They can't be changed, so nobody edits one and
/// loses it, and they're deleted when Bunkerli Mail starts and quits.
public actor AttachmentFiles {
    public static let shared = AttachmentFiles(folder: FileManager.default.temporaryDirectory.appending(path: "Attachments"))
    let folder: URL

    init(folder: URL) { self.folder = folder }

    public func write(_ data: Data, named name: String) throws -> URL {
        let place = folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = place.appending(path: name)
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try Self.markAsDownloaded(file)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        return file
    }

    /// So macOS checks it before it's opened.
    public static func markAsDownloaded(_ file: URL) throws {
        #if os(macOS)
        var file = file, values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment as String]
        try file.setResourceValues(values)
        #endif
    }

    public func remove(_ file: URL) {
        guard file.path.hasPrefix(folder.path + "/") else { return }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    public func removeAll() { try? FileManager.default.removeItem(at: folder) }
}

/// Shows the attachments of one message, one at a time.
@MainActor @Observable
public final class PreviewModel {
    public enum Content {
        case loading, failed
        case file(URL)
        /// Shown by Bunkerli Mail, without writing it to disk.
        case page(ReadableMessage, Data)
        case pdf(Data)
        /// There's no way to show it here, or only by saving something secret first.
        case unavailable(isSecret: Bool)
        case tooLarge
    }

    public let attachments: [MessageContent.Attachment]
    public private(set) var index: Int
    public private(set) var content = Content.loading
    public let message: MessageModel

    private static let maxBytes = 100 << 20
    @ObservationIgnored private let files: AttachmentFiles
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ attachment: MessageContent.Attachment, of message: MessageModel, files: AttachmentFiles = .shared) {
        attachments = message.contents?.attachments ?? [attachment]
        index = attachments.firstIndex { $0.id == attachment.id } ?? 0
        self.message = message
        self.files = files
        load()
    }

    public var attachment: MessageContent.Attachment { attachments[index] }

    public func move(by step: Int) {
        guard attachments.indices.contains(index + step) else { return }
        index += step
        load()
    }

    private func load() {
        discard()
        let attachment = attachment, type = AttachmentType(attachment), isDecrypted = message.contents?.isDecrypted ?? true
        let preview = type.preview(isDecrypted: isDecrypted)
        guard preview != .unavailable else { return content = .unavailable(isSecret: isDecrypted && type.canOpen) }
        guard attachment.size <= Self.maxBytes else { return content = .tooLarge }
        content = .loading
        task = Task { [files, message] in
            do {
                let data = try await message.download(attachment)
                let new: Content
                switch preview {
                case .quickLook: new = .file(try await files.write(data, named: type.fileName))
                case .pdf: new = .pdf(data)
                default: new = await ReadableMessage.page(for: data, preview, type: type.type).map { .page($0, data) } ?? .failed
                }
                if Task.isCancelled {
                    if case .file(let file) = new { await files.remove(file) }
                } else {
                    content = new
                }
            } catch {
                if !Task.isCancelled { content = .failed }
            }
        }
    }

    private func discard() {
        task?.cancel()
        if case .file(let file) = content { Task { [files] in await files.remove(file) } }
    }

    func close() {
        discard()
        content = .loading
    }
}

/// Saves attachments where browsers put their downloads.
public enum Downloads {
    public static var folder: URL? { FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first }

    /// Never replaces a file that's already there.
    @concurrent
    public static func save(_ data: Data, named name: String, in folder: URL) async throws -> URL {
        let base = (name as NSString).deletingPathExtension, ending = (name as NSString).pathExtension
        for number in 1...1_000 {
            let name = number == 1 ? name : "\(base) \(number)" + (ending.isEmpty ? "" : "." + ending)
            let file = folder.appending(path: name)
            do { try data.write(to: file, options: .withoutOverwriting) } catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
            do { try AttachmentFiles.markAsDownloaded(file) } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
            return file
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

extension MessageModel {
    /// Saves an attachment among the downloads, and returns where.
    public func save(_ attachment: MessageContent.Attachment, in folder: URL? = Downloads.folder) async throws -> URL {
        guard let folder else { throw CocoaError(.fileNoSuchFile) }
        return try await Downloads.save(try await download(attachment), named: AttachmentType(attachment).fileName, in: folder)
    }

    /// A copy for another app, or `nil` if it's not a kind of file to open from a message. The user asked
    /// for it, so this goes for decrypted ones too.
    public func file(for attachment: MessageContent.Attachment, in files: AttachmentFiles = .shared) async throws -> URL? {
        let type = AttachmentType(attachment)
        guard type.canOpen else { return nil }
        return try await files.write(try await download(attachment), named: type.fileName)
    }
}
