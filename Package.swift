// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BunkerliMail",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "JMAP", targets: ["JMAP"]),
        .library(name: "MailEngine", targets: ["MailEngine"]),
        .library(name: "MailPresentation", targets: ["MailPresentation"]),
        .library(name: "MailUI", targets: ["MailUI"]),
    ],
    targets: [
        .target(name: "JMAP"),
        .target(name: "IMAP"),
        // OpenPGP and S/MIME, from Crypto/. Build it first: scripts/build_crypto.sh
        .binaryTarget(name: "BunkerliCryptoC", path: "Crypto/build/BunkerliCrypto.xcframework"),
        .target(name: "MailCrypto", dependencies: ["BunkerliCryptoC"]),
        .target(name: "MailEngine", dependencies: ["JMAP", "IMAP", "MailCrypto"]),
        .target(name: "MailPresentation", dependencies: ["MailEngine"]),
        .target(name: "MailUI", dependencies: ["MailPresentation"]),
        .target(name: "TestSupport", dependencies: ["JMAP", "IMAP"], path: "Tests/TestSupport"),
        .testTarget(name: "JMAPTests", dependencies: ["JMAP", "TestSupport"]),
        .testTarget(name: "IMAPTests", dependencies: ["IMAP"]),
        .testTarget(name: "MailEngineTests", dependencies: ["IMAP", "MailCrypto", "MailEngine", "MailPresentation", "TestSupport"]),
        .testTarget(name: "MailUITests", dependencies: ["MailUI", "MailCrypto", "JMAP", "TestSupport"]),
    ]
)
