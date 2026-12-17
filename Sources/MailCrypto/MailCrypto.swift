import Foundation
import BunkerliCryptoC

/// The only Swift code that talks to the Rust library in Crypto/. Every call does its work before
/// returning, so never call these on the main actor.

public enum CryptoFailure: Int32, Error, Sendable {
    /// None of the given keys can open it.
    case noKey = 1
    case wrongPassword = 2
    /// Not readable, or changed since it was encrypted.
    case damaged = 3
    case tooLarge = 4
    case internalError = 5
}

public enum Verdict: Int32, Sendable {
    case notSigned = 0
    case unknownKey = 1
    /// The contents aren't what was signed.
    case mismatch = 2
    /// Correct, but the key was expired, revoked or not meant for signing, or the method is too weak.
    case unacceptable = 3
    case valid = 4
}

public struct Opened: Sendable {
    public let data: Data
    /// Changing the encrypted message would have been noticed.
    public let isTamperProof: Bool
    public let verdict: Verdict
    /// Names on the signer's OpenPGP key that its owner has confirmed.
    public let signerNames: [String]
    /// The signer's S/MIME certificate, then any others sent along. Nobody has checked yet whether
    /// to trust them.
    public let certificates: [Data]
}

public enum OpenPGP {
    public struct Key: Sendable {
        public let data: Data
        public let isSecret: Bool
        public let fingerprint: String
        public let names: [String]
    }

    public struct Secret: Sendable {
        public let key: Data, password: String
        public init(key: Data, password: String) { self.key = key; self.password = password }
    }

    /// Whether a message can be encrypted to this key right now: not if it's expired, revoked, too
    /// weak or only for signing.
    public static func canEncrypt(to certificate: Data) -> Bool {
        guard let output = try? Output(withSlices([certificate]) { bc_pgp_can_encrypt($0[0]) }) else { return false }
        return output.flag
    }

    /// Encrypts to all recipients, and signs if `signer` may sign. Fails unless every key can be used.
    /// The message doesn't reveal whose the `hidden` keys are.
    public static func encrypt(_ data: Data, to recipients: [Data], hidden: [Data], signer: Secret?) throws(CryptoFailure) -> Data {
        let signing = signer.map { [$0.key, Data($0.password.utf8)] } ?? []
        let output = try Output(withSlices([data] + signing + recipients + hidden) { slices in
            let start = 1 + signing.count
            let recipients = Array(slices[start..<(start + recipients.count)]), hidden = Array(slices[(start + recipients.count)...])
            guard !signing.isEmpty else { return bc_pgp_encrypt(slices[0], recipients, recipients.count, hidden, hidden.count, nil) }
            let signer = BCIdentity(key: slices[1], secret: slices[2])
            return withUnsafePointer(to: signer) { bc_pgp_encrypt(slices[0], recipients, recipients.count, hidden, hidden.count, $0) }
        })
        return output.data(0)
    }

    /// Makes a secret key for a name such as "Ada <ada@example.com>". It has no password.
    public static func makeKey(for name: String) throws(CryptoFailure) -> Data {
        try Output(withSlices([Data(name.utf8)]) { bc_pgp_generate($0[0]) }).data(0)
    }

    /// The public half as text, to give to other people.
    public static func exportPublic(_ key: Data) throws(CryptoFailure) -> Data {
        try Output(withSlices([key]) { bc_pgp_export_public($0[0]) }).data(0)
    }

    /// The whole key as text, locked with a new password.
    public static func exportSecret(_ secret: Secret, password: String) throws(CryptoFailure) -> Data {
        let inputs = [secret.key, Data(secret.password.utf8), Data(password.utf8)]
        return try Output(withSlices(inputs) { bc_pgp_export_secret(BCIdentity(key: $0[0], secret: $0[1]), $0[2]) }).data(0)
    }

    /// Only what's needed to write to `address`, small enough for a header.
    public static func minimal(_ key: Data, for address: String) throws(CryptoFailure) -> Data {
        try Output(withSlices([key, Data(address.utf8)]) { bc_pgp_minimal($0[0], $0[1]) }).data(0)
    }

    /// Reads every key in a file. Throws `wrongPassword` unless the password opens the secret ones.
    public static func readKeys(_ file: Data, password: String) throws(CryptoFailure) -> [Key] {
        let output = try Output(withSlices([file, Data(password.utf8)]) { bc_pgp_read_keys($0[0], $0[1]) })
        return output.items { item in
            let texts = Output.texts(item)
            return Key(
                data: Output.data(item, 0), isSecret: bc_flag(item), fingerprint: texts.first ?? "",
                names: Array(texts.dropFirst()))
        }
    }

    /// Opens a message, and checks any signature inside it against `certificates`.
    public static func decrypt(
        _ message: Data, with secrets: [Secret], certificates: [Data]
    ) throws(CryptoFailure) -> Opened {
        let inputs = [message] + secrets.flatMap { [$0.key, Data($0.password.utf8)] } + certificates
        let result = withSlices(inputs) { slices in
            let identities = identities(slices[1...], count: secrets.count)
            let certificates = Array(slices[(1 + secrets.count * 2)...])
            return bc_pgp_decrypt(slices[0], identities, identities.count, certificates, certificates.count)
        }
        return try Output(result).opened
    }

    /// Checks a signature that was sent separately from what it signs.
    public static func verify(_ data: Data, signature: Data, certificates: [Data]) throws(CryptoFailure) -> Opened {
        let result = withSlices([data, signature] + certificates) { slices in
            let certificates = Array(slices[2...])
            return bc_pgp_verify(slices[0], slices[1], certificates, certificates.count)
        }
        return try Output(result).opened
    }
}

public enum SMIME {
    public enum Kind: Sendable { case encrypted, signed }

    public struct Identity: Sendable {
        public let certificate: Data, privateKey: Data
        /// Certificates that vouch for this one, to send along with signatures.
        public let authorities: [Data]
        public init(certificate: Data, privateKey: Data, authorities: [Data] = []) {
            self.certificate = certificate; self.privateKey = privateKey; self.authorities = authorities
        }
    }

    /// What a message really is. Its headers may claim something else.
    public static func kind(of message: Data) -> Kind? {
        let start = message.prefix(24)  // The type comes first, after two short lengths.
        let common: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07]
        if start.range(of: Data(common + [0x02])) != nil { return .signed }
        let authenticated: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x09, 0x10, 0x01, 0x17]
        let isEncrypted = start.range(of: Data(common + [0x03])) != nil || start.range(of: Data(authenticated)) != nil
        return isEncrypted ? .encrypted : nil
    }

    /// Reads a certificate file (`.p12` or `.pfx`).
    public static func readIdentity(_ file: Data, password: String) throws(CryptoFailure) -> Identity {
        let output = try Output(withSlices([file, Data(password.utf8)]) { bc_smime_read_identity($0[0], $0[1]) })
        return Identity(
            certificate: output.data(0), privateKey: output.data(1),
            authorities: (2..<max(2, output.dataCount)).map { output.data($0) })
    }

    /// Reads someone else's certificate (`.cer`, `.crt` or `.pem`).
    public static func readCertificate(_ file: Data) throws(CryptoFailure) -> Data {
        try Output(withSlices([file]) { bc_smime_read_certificate($0[0]) }).data(0)
    }

    /// Whether a message can be encrypted to this certificate right now. Doesn't say whether to trust it.
    public static func canEncrypt(to certificate: Data) -> Bool {
        guard let output = try? Output(withSlices([certificate]) { bc_smime_can_encrypt($0[0]) }) else { return false }
        return output.flag
    }

    /// Encrypts to all certificates. Anyone can see whose they are.
    public static func encrypt(_ data: Data, to certificates: [Data]) throws(CryptoFailure) -> Data {
        try Output(withSlices([data] + certificates) { bc_smime_encrypt($0[0], Array($0[1...]), certificates.count) }).data(0)
    }

    /// The signature alone, without what it signs.
    public static func sign(_ data: Data, with identity: Identity) throws(CryptoFailure) -> Data {
        let inputs = [data, identity.certificate, identity.privateKey] + identity.authorities
        return try Output(withSlices(inputs) { slices in
            bc_smime_sign(slices[0], BCIdentity(key: slices[1], secret: slices[2]), Array(slices[3...]), identity.authorities.count)
        }).data(0)
    }

    public static func decrypt(_ message: Data, with identities: [Identity]) throws(CryptoFailure) -> Opened {
        let result = withSlices([message] + identities.flatMap { [$0.certificate, $0.privateKey] }) { slices in
            let pairs = MailCrypto.identities(slices[1...], count: identities.count)
            return bc_smime_decrypt(slices[0], pairs, pairs.count)
        }
        return try Output(result).opened
    }

    /// Checks a signature and returns what was signed. `detached` is the signed data, if it was sent
    /// separately. A valid result says nothing yet about whether to trust the certificate.
    public static func verify(_ message: Data, detached: Data? = nil) throws(CryptoFailure) -> Opened {
        let result = withSlices([message] + (detached.map { [$0] } ?? [])) { slices in
            guard slices.count > 1 else { return bc_smime_verify(slices[0], nil) }
            return withUnsafePointer(to: slices[1]) { bc_smime_verify(slices[0], $0) }
        }
        return try Output(result).opened
    }
}

// MARK: - Borrowing and owning memory

/// Lends the bytes to `body` without copying them.
private func withSlices(_ data: [Data], _ body: ([BCSlice]) -> OpaquePointer) -> OpaquePointer {
    func lend(_ index: Int, _ slices: [BCSlice]) -> OpaquePointer {
        guard index < data.count else { return body(slices) }
        return data[index].withUnsafeBytes { bytes in
            lend(index + 1, slices + [BCSlice(bytes: bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), count: bytes.count)])
        }
    }
    return lend(0, [])
}

private func identities(_ slices: ArraySlice<BCSlice>, count: Int) -> [BCIdentity] {
    (0..<count).map { BCIdentity(key: slices[slices.startIndex + $0 * 2], secret: slices[slices.startIndex + $0 * 2 + 1]) }
}

/// Frees the result when it's gone. Read it only through its methods, which keep it alive meanwhile.
private struct Output: ~Copyable {
    private let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) throws(CryptoFailure) {
        let status = bc_status(pointer)
        guard status == 0 else {
            bc_free(pointer)
            throw CryptoFailure(rawValue: status) ?? .internalError
        }
        self.pointer = pointer
    }

    deinit { bc_free(pointer) }

    var flag: Bool { bc_flag(pointer) }
    var dataCount: Int { bc_data_count(pointer) }
    func data(_ index: Int) -> Data { Self.data(pointer, index) }
    func items<T>(_ read: (OpaquePointer) -> T) -> [T] {
        (0..<bc_item_count(pointer)).compactMap { bc_item(pointer, $0).map(read) }
    }

    static func data(_ output: OpaquePointer, _ index: Int) -> Data {
        let slice = bc_data(output, index)
        return slice.bytes.map { Data(bytes: $0, count: slice.count) } ?? Data()
    }

    static func texts(_ output: OpaquePointer) -> [String] {
        (0..<bc_text_count(output)).map { index in
            let slice = bc_text(output, index)
            return String(decoding: UnsafeBufferPointer(start: slice.bytes, count: slice.count), as: UTF8.self)
        }
    }

    var opened: Opened {
        Opened(
            data: Self.data(pointer, 0), isTamperProof: bc_flag(pointer),
            verdict: Verdict(rawValue: bc_verdict(pointer)) ?? .unknownKey,
            signerNames: Array(Self.texts(pointer).dropFirst()),
            certificates: (1..<max(1, bc_data_count(pointer))).map { Self.data(pointer, $0) })
    }
}
