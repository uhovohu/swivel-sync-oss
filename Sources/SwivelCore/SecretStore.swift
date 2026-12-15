import Foundation
import Security
import Darwin

protocol SecretKeychain {
    func copy(service: String, account: String) -> (status: OSStatus, data: Data?)
    func delete(service: String, account: String) -> OSStatus
}

struct SystemSecretKeychain: SecretKeychain {
    private func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func copy(service: String, account: String) -> (status: OSStatus, data: Data?) {
        var request = query(service: service, account: account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        return (status, result as? Data)
    }

    func delete(service: String, account: String) -> OSStatus {
        SecItemDelete(query(service: service, account: account) as CFDictionary)
    }
}

enum AtomicFileWriter {
    static func write(_ data: Data, to url: URL, directoryPermissions: Int? = nil) throws {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let attributes: [FileAttributeKey: Any]? = directoryPermissions.map { [.posixPermissions: $0] }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        if let attributes { try manager.setAttributes(attributes, ofItemAtPath: directory.path) }

        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }
}

/// CPA, Quick, API and Gateway credentials share one owner-only JSON file.
/// Migration from Keychain is lazy: ordinary app startup does not read secrets.
final class SecretStore {
    private static let service = "com.uhovohu.swivel-sync.secrets"
    private static let account = "secrets"
    private static let rebuildAccount = "secrets.rebuild"

    private var cachedSecrets: [String: String]?
    private let keychain: any SecretKeychain
    private let secretsURL: URL
    private let lockURL: URL
    private let writeSecrets: (Data, URL) throws -> Void

    init(keychain: any SecretKeychain = SystemSecretKeychain(),
         secretsURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".swivel/secrets.json"),
         lockURL: URL = ConfigurationFileLock.root.appendingPathComponent("secrets.lock"),
         writeSecrets: @escaping (Data, URL) throws -> Void = { try AtomicFileWriter.write($0, to: $1, directoryPermissions: 0o700) }) {
        self.keychain = keychain
        self.secretsURL = secretsURL
        self.lockURL = lockURL
        self.writeSecrets = writeSecrets
    }

    /// Forget what was read: another process (`Swivel --set-key`) may have
    /// changed the file.
    func invalidate() { cachedSecrets = nil }

    func secret(for id: String) throws -> String {
        try read()[id] ?? ""
    }

    func set(_ secret: String?, for id: String) throws {
        try ConfigurationFileLock.withLock(at: lockURL) {
            // Another process may have added a pending import since our last read.
            invalidate()
            var secrets = try readLocked()
            secrets[id] = secret
            let data = try JSONEncoder().encode(secrets)
            try writeSecrets(data, secretsURL)
            cachedSecrets = secrets
        }
    }

    private func read() throws -> [String: String] {
        if let cachedSecrets { return cachedSecrets }
        return try ConfigurationFileLock.withLock(at: lockURL) { try readLocked() }
    }

    /// The caller holds secrets.lock, so migration and --set-key cannot overlap.
    private func readLocked() throws -> [String: String] {
        if let cachedSecrets { return cachedSecrets }
        if FileManager.default.fileExists(atPath: secretsURL.path) {
            let secrets = try decodeFile(try Data(contentsOf: secretsURL))
            cachedSecrets = secrets
            return secrets
        }
        return try migrateFromKeychain()
    }

    private func migrateFromKeychain() throws -> [String: String] {
        var result = keychain.copy(service: Self.service, account: Self.account)
        if result.status == errSecItemNotFound {
            result = keychain.copy(service: Self.service, account: Self.rebuildAccount)
        }
        if result.status == errSecItemNotFound {
            return try migrate([:])
        }
        guard result.status == errSecSuccess else { throw SecretError.migrationRead(result.status) }
        guard let data = result.data,
              let secrets = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw SecretError.invalidKeychainData
        }
        return try migrate(secrets)
    }

    private func migrate(_ secrets: [String: String]) throws -> [String: String] {
        do {
            let data = try JSONEncoder().encode(secrets)
            try writeSecrets(data, secretsURL)
            let persisted = try decodeFile(try Data(contentsOf: secretsURL))
            guard persisted == secrets else { throw SecretError.verificationFailed }
        } catch {
            // The Keychain remains authoritative if migration did not complete.
            try? FileManager.default.removeItem(at: secretsURL)
            throw error
        }

        for account in [Self.account, Self.rebuildAccount] {
            let status = keychain.delete(service: Self.service, account: account)
            if status != errSecSuccess, status != errSecItemNotFound {
                NSLog("Swivel secret migration: deleting \(account) failed (error \(status)).")
            }
        }
        cachedSecrets = secrets
        return secrets
    }

    private func decodeFile(_ data: Data) throws -> [String: String] {
        guard let secrets = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw SecretError.invalidFileData
        }
        return secrets
    }

    private enum SecretError: LocalizedError {
        case migrationRead(OSStatus)
        case invalidKeychainData
        case invalidFileData
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .migrationRead(let status):
                return "迁移 CPA 与 API 密钥到文件时读取旧钥匙串失败（错误 \(status)）。"
            case .invalidKeychainData:
                return "旧钥匙串中的 CPA 与 API 密钥数据无法读取，尚未写入密钥文件。"
            case .invalidFileData:
                return "CPA 与 API 密钥文件中的数据无法读取。"
            case .verificationFailed:
                return "CPA 与 API 密钥文件写入后校验失败。"
            }
        }
    }
}
