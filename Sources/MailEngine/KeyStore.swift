import CryptoKit
import Foundation
import MailCrypto
import Security

/// A key or certificate the user has added.
public struct StoredKey: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case openPGPSecret, openPGPPublic, smimeIdentity, smimeCertificate }

    public let id: String
    public let kind: Kind
    public let names: [String]
    public let emails: [String]
    public let fingerprint: String
    let data: Data
    /// The password of an OpenPGP key, or the private key of a certificate.
    let secret: Data
    /// The authorities that vouch for a certificate.
    var authorities: [Data]?
}

/// What the UI needs to know about a key. Leaves out the key itself.
public struct KeySummary: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: StoredKey.Kind
    public let name: String
    public let emails: [String]
    public let fingerprint: String
}

public protocol KeyStorage: Sendable {
    func load() throws -> [StoredKey]
    func save(_ key: StoredKey) throws
    func delete(_ id: String) throws
}

/// Keeps each key in the Keychain, on this device only.
public struct KeychainKeyStorage: KeyStorage {
    private let query: [String: any Sendable]

    public init() { self.init(service: KeychainName.prefix + "keys") }

    init(service: String) {
        query = [kSecClass as String: kSecClassGenericPassword as String, kSecAttrService as String: service]
    }

    public func load() throws -> [StoredKey] {
        // The Keychain can't return the contents of several items at once, so first get their names.
        var result: CFTypeRef?
        let all = query.merging([kSecMatchLimit as String: kSecMatchLimitAll as String, kSecReturnAttributes as String: true]) { $1 }
        let status = SecItemCopyMatching(all as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw KeychainError(status: status) }
        return try items.compactMap { $0[kSecAttrAccount as String] as? String }.map { name in
            var result: CFTypeRef?
            let one = query.merging([kSecAttrAccount as String: name, kSecReturnData as String: true]) { $1 }
            let status = SecItemCopyMatching(one as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
            return try PropertyListDecoder().decode(StoredKey.self, from: data)
        }
    }

    public func save(_ key: StoredKey) throws {
        let item = query.merging([kSecAttrAccount as String: key.id]) { $1 }
        let value: [String: any Sendable] = [
            kSecValueData as String: try PropertyListEncoder().encode(key),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
        ]
        // Replace in one step, so a failure can't lose the only copy of a key.
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(_ id: String) throws {
        let status = SecItemDelete(query.merging([kSecAttrAccount as String: id]) { $1 } as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// The user's keys. They belong to the user rather than to an account, so signing out keeps them:
/// this may be the only copy.
public actor KeyStore {
    public enum ImportProblem: Error, Sendable { case needsPassword, unreadable, notSaved }
    public enum ExportProblem: Error, Sendable { case notFound, failed }

    struct Material: Sendable {
        var pgpSecrets: [OpenPGP.Secret] = []
        /// Everything that can check a signature, including the public halves of secret keys.
        var pgpCertificates: [Data] = []
        var smimeIdentities: [SMIME.Identity] = []
    }

    /// The user's keys that can be used for writing right now.
    struct Own: Sendable {
        /// The user reads their own copy with these. One for the sending address comes first.
        var openPGP: OpenPGP.Secret?, smime: SMIME.Identity?
        /// These sign, so they have to be for the sending address.
        var openPGPSigner: OpenPGP.Secret?, smimeSigner: SMIME.Identity?
    }

    private let storage: (any KeyStorage)?
    private var keys: [StoredKey]?
    private var output = LatestValue<[KeySummary]>([])

    /// Without `storage`, keys are forgotten when the app quits.
    public init(storage: (any KeyStorage)?) { self.storage = storage }

    deinit { output.finish() }

    /// The current keys, and then the new list after each change.
    public func summaries() -> AsyncStream<[KeySummary]> {
        _ = loaded()
        return output.subscribe()
    }

    /// Reads the keys in a file: OpenPGP keys, a certificate with its private key (`.p12`), or
    /// someone else's certificate.
    public func importFile(_ file: Data, password: String = "") throws(ImportProblem) {
        let found: [StoredKey]
        do {
            if let certificate = try? SMIME.readCertificate(file) {
                found = [Self.storedCertificate(certificate)]
            } else {
                found = file.first == 0x30 ? [try Self.certificate(file, password)] : try Self.openPGPKeys(file, password)
            }
        } catch CryptoFailure.wrongPassword {
            throw .needsPassword
        } catch {
            throw .unreadable
        }
        var keys = loaded()
        for key in found {
            if let index = keys.firstIndex(where: { $0.id == key.id }) {
                // Never replace a secret key with its public half.
                if keys[index].isSecret, !key.isSecret { continue }
                keys[index] = key
            } else {
                keys.append(key)
            }
            do { try storage?.save(key) } catch { throw .notSaved }
        }
        publish(keys)
    }

    public func remove(_ id: String) throws {
        try storage?.delete(id)
        publish(loaded().filter { $0.id != id })
    }

    /// Makes an OpenPGP key for one of the user's addresses.
    public func makeKey(name: String, email: String) throws(ImportProblem) {
        guard let email = AddressList.normalized(email) else { throw .unreadable }
        let allowed = name.unicodeScalars.filter { !"<>()\"\\".unicodeScalars.contains($0) && $0.value >= 0x20 && $0.value != 0x7f }
        let name = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: .whitespaces).prefix(100)
        guard let key = try? OpenPGP.makeKey(for: name.isEmpty ? email : "\(name) <\(email)>") else { throw .unreadable }
        try importFile(key)
    }

    /// The public half of an OpenPGP key, to give to other people.
    public func exportPublic(_ id: String) throws(ExportProblem) -> Data {
        guard let key = loaded().first(where: { $0.id == id }), key.kind == .openPGPSecret || key.kind == .openPGPPublic else { throw .notFound }
        do { return try OpenPGP.exportPublic(key.data) } catch { throw .failed }
    }

    /// A copy of an OpenPGP key to keep elsewhere, locked with a new password.
    public func exportSecret(_ id: String, password: String) throws(ExportProblem) -> Data {
        guard let key = loaded().first(where: { $0.id == id }), key.kind == .openPGPSecret else { throw .notFound }
        do { return try OpenPGP.exportSecret(key.openPGP, password: password) } catch { throw .failed }
    }

    /// The keys the user has for this address that can be encrypted to right now, theirs or not.
    func certificates(for email: String) -> (openPGP: Data?, smime: Data?) {
        let keys = loaded().filter { $0.emails.contains(email.lowercased()) }
        return (
            keys.first { $0.isOpenPGP && OpenPGP.canEncrypt(to: $0.data) }?.data,
            keys.first { !$0.isOpenPGP && SMIME.canEncrypt(to: $0.data) }?.data)
    }

    func own(for email: String) -> Own {
        let usable = loaded().filter { $0.isSecret && ($0.isOpenPGP ? OpenPGP.canEncrypt(to: $0.data) : SMIME.canEncrypt(to: $0.data)) }
        let matching = usable.filter { $0.emails.contains(email.lowercased()) }
        var own = Own()
        own.openPGPSigner = matching.first(where: \.isOpenPGP)?.openPGP
        own.smimeSigner = matching.first { !$0.isOpenPGP }?.smime
        own.openPGP = own.openPGPSigner ?? usable.first(where: \.isOpenPGP)?.openPGP
        own.smime = own.smimeSigner ?? usable.first { !$0.isOpenPGP }?.smime
        return own
    }

    func material() -> Material {
        loaded().reduce(into: Material()) { material, key in
            switch key.kind {
            case .openPGPSecret:
                material.pgpSecrets.append(key.openPGP)
                material.pgpCertificates.append(key.data)
            case .openPGPPublic: material.pgpCertificates.append(key.data)
            case .smimeIdentity: material.smimeIdentities.append(key.smime)
            case .smimeCertificate: break  // Signatures bring their own certificate.
            }
        }
    }

    private func loaded() -> [StoredKey] {
        if let keys { return keys }
        guard let storage else { return [] }
        // If the Keychain is locked, try again next time.
        guard let keys = try? storage.load() else { return [] }
        publish(keys)
        return keys
    }

    private func publish(_ keys: [StoredKey]) {
        self.keys = keys
        output.send(keys.map { key in
            var name = key.names.first ?? key.emails.first ?? key.fingerprint
            if let email = key.emails.first, !name.lowercased().contains(email) { name += " <\(email)>" }
            return KeySummary(id: key.id, kind: key.kind, name: name, emails: key.emails, fingerprint: key.fingerprint)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) })
    }

    private static func openPGPKeys(_ file: Data, _ password: String) throws -> [StoredKey] {
        try OpenPGP.readKeys(file, password: password).map { key in
            StoredKey(
                id: "openpgp " + key.fingerprint, kind: key.isSecret ? .openPGPSecret : .openPGPPublic, names: key.names,
                emails: key.names.compactMap(Self.email), fingerprint: key.fingerprint, data: key.data,
                secret: key.isSecret ? Data(password.utf8) : Data())
        }
    }

    private static func certificate(_ file: Data, _ password: String) throws -> StoredKey {
        let identity = try SMIME.readIdentity(file, password: password)
        return storedCertificate(identity.certificate, .smimeIdentity, secret: identity.privateKey, authorities: identity.authorities)
    }

    private static func storedCertificate(
        _ certificate: Data, _ kind: StoredKey.Kind = .smimeCertificate, secret: Data = Data(), authorities: [Data]? = nil
    ) -> StoredKey {
        let info = CertificateInfo(certificate)
        let fingerprint = SHA256.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
        return StoredKey(
            id: "smime " + fingerprint, kind: kind, names: info.name.map { [$0] } ?? [], emails: info.emails,
            fingerprint: fingerprint, data: certificate, secret: secret, authorities: authorities)
    }

    /// The address in a name such as "Ada <ada@example.com>".
    static func email(in name: String) -> String? {
        var address = Substring(name)
        if let start = name.lastIndex(of: "<"), let end = name[start...].firstIndex(of: ">") { address = name[name.index(after: start)..<end] }
        let trimmed = address.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.contains("@") && !trimmed.contains(" ") ? trimmed : nil
    }
}

extension StoredKey {
    var isSecret: Bool { kind == .openPGPSecret || kind == .smimeIdentity }
    var isOpenPGP: Bool { kind == .openPGPSecret || kind == .openPGPPublic }
    var openPGP: OpenPGP.Secret { .init(key: data, password: String(decoding: secret, as: UTF8.self)) }
    var smime: SMIME.Identity { .init(certificate: data, privateKey: secret, authorities: authorities ?? []) }
}

struct CertificateInfo {
    let name: String?
    let emails: [String]

    init(_ certificate: Data) {
        guard let certificate = SecCertificateCreateWithData(nil, certificate as CFData) else { (name, emails) = (nil, []); return }
        name = SecCertificateCopySubjectSummary(certificate) as String?
        var list: CFArray?
        emails = SecCertificateCopyEmailAddresses(certificate, &list) == errSecSuccess ? (list as? [String] ?? []).map { $0.lowercased() } : []
    }
}
