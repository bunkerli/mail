import Foundation
import Testing

@testable import MailEngine
@testable import MailPresentation

private func type(_ name: String?, _ mime: String = "application/octet-stream") -> AttachmentType {
    AttachmentType(.init(id: .init(rawValue: "1"), name: name, type: mime, size: 1, contentID: nil))
}

struct AttachmentTypes {
    @Test func namesAreSafe() {
        #expect(type("../../etc/pass:wd.txt").fileName == "-..-etc-pass-wd.txt")
        #expect(type(".hidden").fileName == "hidden" || !type(".hidden").fileName.hasPrefix("."))
        #expect(type(nil, "application/pdf").fileName == "Attachment.pdf" && type("", "image/png").fileName == "Attachment.png")
        #expect(type("report", "application/pdf").fileName == "report.pdf" && type("v1.2026", "application/pdf").fileName == "v1.2026.pdf")
        // The right-to-left sign makes this look like "invoiceexe.pdf".
        #expect(type("invoice\u{202e}fdp.exe").fileName == "invoicefdp.exe" && !type("invoice\u{202e}fdp.exe").canOpen)
        let long = type(String(repeating: "x", count: 5_000) + ".pdf").fileName
        #expect(long.count < 200 && long.hasSuffix(".pdf"))
        #expect(type("a\nb\u{0}.txt").fileName == "ab.txt")
        #expect(!type("a.workflow").canOpen)
    }

    @Test(arguments: [
        "run.command", "setup.pkg", "setup.mpkg", "App.app", "script.sh", "x.py", "x.terminal", "link.webloc", "link.fileloc", "link.inetloc", "a.jar", "x.scpt",
        "disk.dmg", "x.mobileconfig", "x.exe", "x.tool", "x.url", "X.COMMAND", "a.iso", "a.docm", "a.js", "a.webbookmark", "a.provisionprofile", "a.dylib",
    ])
    func programsCanOnlyBeSaved(_ name: String) {
        #expect(!type(name, "application/pdf").canOpen && type(name, "image/png").preview(isDecrypted: false) == .unavailable)
    }

    @Test func choosesAPreviewThatTellsNobody() {
        for name in ["a.pdf", "b.png", "c.docx", "d.txt", "e.mp4", "f.xlsx", "g.key"] {
            #expect(type(name).canOpen && type(name).preview(isDecrypted: false) == .quickLook, "\(name)")
        }
        // These can refer to things on the internet.
        #expect(type("a.html", "image/png").preview(isDecrypted: false) == .html && type("a.svg").preview(isDecrypted: false) == .image)
        for name in ["a.eml", "a.emlx", "a.mht", "a.mhtml", "a.webarchive"] { #expect(type(name).preview(isDecrypted: false) == .text, "\(name)") }
        for name in ["a.htm", "a.xhtml", "a.xht", "a.shtml"] { #expect(type(name).preview(isDecrypted: false) == .html, "\(name)") }
        // Decrypted ones never go to disk just for a look.
        for name in ["a.pdf", "b.png", "c.docx", "d.txt", "e.mp4", "f.xlsx", "a.html", "a.svg", "a.eml", "z"] {
            #expect(type(name).preview(isDecrypted: true) != .quickLook, "\(name)")
        }
        #expect(type("a.pdf").preview(isDecrypted: true) == .pdf && type("c.docx").preview(isDecrypted: true) == .unavailable)
    }

    /// The outer layer can open while the inner one doesn't. Its files are secret all the same.
    @Test func aProblemDoesNotMakeFilesLessSecret() {
        let content = MessageContent(
            id: .init(rawValue: "1"), from: [], to: [], cc: [], replyTo: [], subject: "", sentAt: nil, text: "", html: nil, isTruncated: false,
            attachments: [], protection: .none, raw: nil)
        #expect(ReadableMessage(content, security: .init(encryption: .smime, problem: .noKey)).isDecrypted && !ReadableMessage(content).isDecrypted)
    }

    @Test func longTextIsCutBetweenCharacters() async throws {
        let text = "a" + String(repeating: "é", count: 800_000)
        let page = try #require(await ReadableMessage.page(for: Data(text.utf8), .text, type: .plainText))
        let html = String(decoding: page.document.html, as: UTF8.self)
        #expect(page.isTruncated && html.contains("aééé") && !html.contains("Ã"))
    }

    @Test func copiesAreReadOnlyAndGoAway() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bunkerli-\(UUID().uuidString)")
        let files = AttachmentFiles(folder: folder)
        let file = try await files.write(Data("hi".utf8), named: "a b.txt"), other = try await files.write(Data("ho".utf8), named: "a b.txt")
        #expect(file.lastPathComponent == "a b.txt" && file != other)
        #expect(try Data(contentsOf: file) == Data("hi".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o400)
        #if os(macOS)
        #expect(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #endif
        await files.remove(file)
        await files.remove(URL(filePath: "/nonexistent/elsewhere/x"))
        #expect(!FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: other.path))
        await files.removeAll()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
