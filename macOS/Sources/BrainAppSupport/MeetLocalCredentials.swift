import CryptoKit
import Foundation
import LocalAuthentication
import Security

protocol MeetCredentialStoring: Sendable {
    func credential(for identity: MeetLocalIdentity) throws -> MeetPairedCredential?
    func save(_ credential: MeetPairedCredential) throws
    func removeAll() throws
}

struct MeetKeychainError: Error { let status: OSStatus }

/// Only this app's explicit service namespace is queried. Revocation is persisted
/// before Keychain deletion so a locked Keychain cannot resurrect access later.
final class MeetKeychainCredentials: MeetCredentialStoring, @unchecked Sendable {
    private let service: String
    private let revocationFile: URL
    private let lock = NSLock()

    init(service: String, revocationFile: URL) throws {
        guard !service.isEmpty, revocationFile.isFileURL else { throw MeetKeychainError(status: errSecParam) }
        self.service = service
        self.revocationFile =
            revocationFile.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(revocationFile.lastPathComponent).standardizedFileURL
    }

    private var query: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    func credential(for identity: MeetLocalIdentity) throws -> MeetPairedCredential? {
        lock.lock()
        defer { lock.unlock() }
        guard try !isRevoked() else { return nil }
        var query = query
        query[kSecAttrAccount as String] = identity.extensionID + "/" + identity.profile
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw MeetKeychainError(status: status) }
        guard let data = result as? Data, data.count == 32 else {
            throw MeetKeychainError(status: errSecDecode)
        }
        return MeetPairedCredential(identity: identity, secret: SymmetricKey(data: data), serverProof: Data())
    }

    func save(_ credential: MeetPairedCredential) throws {
        lock.lock()
        defer { lock.unlock() }
        let revoked = try isRevoked()
        if revoked {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw MeetKeychainError(status: status)
            }
        }
        var matching = query
        matching[kSecAttrAccount as String] = credential.identity.extensionID + "/" + credential.identity.profile
        let data = credential.secret.withUnsafeBytes { Data($0) }
        guard data.count == 32 else { throw MeetKeychainError(status: errSecParam) }
        let changed = SecItemUpdate(matching as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if changed == errSecItemNotFound {
            var attributes = matching
            attributes.removeValue(forKey: kSecUseAuthenticationContext as String)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrSynchronizable as String] = false
            let added = SecItemAdd(attributes as CFDictionary, nil)
            guard added == errSecSuccess else { throw MeetKeychainError(status: added) }
        } else if changed != errSecSuccess {
            throw MeetKeychainError(status: changed)
        }
        if revoked { try FileManager.default.removeItem(at: revocationFile) }
    }

    private func validateMarkerPath() throws {
        guard revocationFile.standardizedFileURL == revocationFile.resolvingSymlinksInPath().standardizedFileURL else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    private func isRevoked() throws -> Bool {
        try validateMarkerPath()
        do {
            _ = try FileManager.default.attributesOfItem(atPath: revocationFile.path)
            return true
        } catch CocoaError.fileReadNoSuchFile { return false }
    }

    func removeAll() throws {
        lock.lock()
        defer { lock.unlock() }
        try validateMarkerPath()
        try FileManager.default.createDirectory(
            at: revocationFile.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try Data([1]).write(to: revocationFile, options: .atomic)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MeetKeychainError(status: status)
        }
    }
}
