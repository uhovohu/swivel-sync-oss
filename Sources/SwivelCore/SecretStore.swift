import Foundation
import Security

/// CPA and API credentials share one item, separate from Claude's Safe Storage.
/// Reading is lazy so opening the ordinary Claude page never touches Keychain.
final class SecretStore {
    private let service = "com.uhovohu.swivel-sync.secrets"
    private let account = "secrets"
    private var cachedSecrets: [String: String]?

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// Forget what was read: another process (`Swivel --set-key`) may have
    /// changed the item.
    func invalidate() { cachedSecrets = nil }

    func secret(for id: String) throws -> String {
        try read()[id] ?? ""
    }

    func set(_ secret: String?, for id: String) throws {
        try ConfigurationFileLock.withLock(at: ConfigurationFileLock.root.appendingPathComponent("secrets.lock")) {
            // Another process may have added a pending import since our last read.
            invalidate()
            try setLocked(secret, for: id)
        }
    }

    private func setLocked(_ secret: String?, for id: String) throws {
        var secrets = try read()
        secrets[id] = secret
        let data = try JSONEncoder().encode(secrets)
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw SecretError.operation(added) }
        } else if status != errSecSuccess {
            throw SecretError.operation(status)
        }
        cachedSecrets = secrets
    }

    private func read() throws -> [String: String] {
        if let cachedSecrets { return cachedSecrets }
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound {
            cachedSecrets = [:]
            return [:]
        }
        guard status == errSecSuccess else { throw SecretError.operation(status) }
        guard let data = result as? Data,
              let secrets = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw SecretError.invalidData
        }
        cachedSecrets = secrets
        return secrets
    }

    private enum SecretError: LocalizedError {
        case operation(OSStatus)
        case invalidData

        var errorDescription: String? {
            switch self {
            case .operation(let status): return "访问 CPA 与 API 钥匙串失败（错误 \(status)）。"
            case .invalidData: return "CPA 与 API 钥匙串中的数据无法读取。"
            }
        }
    }
}
