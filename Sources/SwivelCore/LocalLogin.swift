import Foundation
import Security

struct LocalLoginSelection: Codable {
    let id: String
    let name: String
    let kind: String

    var email: String? { name.isEmpty || name == id ? nil : name }
}

/// One entry per supported local login. All provider-specific acquisition and
/// preparation lives here, leaving the UI and refresh scheduler generic.
struct LocalLogin: Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String
    let isPresent: @Sendable () -> Bool
    let read: @Sendable () throws -> LocalOAuthCredential
    let renew: @Sendable (String, CPAQuotaClient) async throws -> LocalAccessToken
    var prepare: @Sendable (CPAAuthFile, String, CPAQuotaClient) async throws -> CPAAuthFile = { file, _, _ in file }

    /// The main agy login, then one per account home made by `agy-account`.
    static var registry: [LocalLogin] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [agy(id: "agy", name: "Antigravity CLI（agy）", keychain: AgyLogin.keychain)]
            + agyHomes(in: home.appendingPathComponent(".agy-homes")).map { name, dir in
                agy(id: "agy:\(name)", name: "Antigravity CLI（agy-\(name)）", keychain: HomeKeychainItem(home: dir))
            }
    }

    /// Account homes: folders holding their own login keychain.
    static func agyHomes(in root: URL) -> [(name: String, dir: URL)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Library/Keychains/login.keychain-db").path) }
            .map { ($0.lastPathComponent, $0) }
            .sorted { $0.name < $1.name }
    }

    private static func agy(id: String, name: String, keychain: some LocalCredentialSource) -> LocalLogin {
        LocalLogin(id: id, name: name, kind: "antigravity",
                   isPresent: { keychain.isPresent() },
                   read: { try LocalOAuthCredential.decode(keychain.read()) },
                   renew: { try await AgyLogin.renew($0, client: $1) },
                   prepare: { try await AgyLogin.prepare($0, token: $1, client: $2) })
    }

    /// The page's group title for a login kind.
    static func toolName(_ kind: String) -> String { kind == "antigravity" ? "AGY" : kind.uppercased() }
}

private protocol LocalCredentialSource: Sendable {
    func isPresent() -> Bool
    func read() throws -> Data
}

/// agy's login in an account home's own keychain. agy reaches it through
/// `/usr/bin/security`, which follows $HOME, so Swivel does the same: the
/// item trusts that tool, so reading it never prompts. The keychain's
/// password is empty and macOS locks it on every restart, so each read
/// unlocks it first; otherwise `security` would ask for that password.
private struct HomeKeychainItem: LocalCredentialSource {
    let home: URL

    private func run(_ arguments: [String]) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data()) }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    /// Exit status of `security` when the item is missing (errSecItemNotFound).
    private static let notFound: Int32 = 44

    private func security(_ extra: [String]) -> (status: Int32, output: Data) {
        let keychain = home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        _ = run(["unlock-keychain", "-p", "", keychain])
        return run(["find-generic-password", "-s", "gemini", "-a", "antigravity"] + extra)
    }

    func isPresent() -> Bool { security([]).status == 0 }

    func read() throws -> Data {
        let result = security(["-w"])
        switch result.status {
        case 0: return result.output
        case Self.notFound: throw LocalLoginError.homeKeychain(home.lastPathComponent)
        default: throw LocalLoginError.homeKeychainLocked(home.lastPathComponent)
        }
    }
}

struct LocalAccessToken: Sendable {
    let value: String
    let expiry: Date?

    func needsRefresh(at now: Date) -> Bool {
        guard let expiry else { return true }
        return expiry.timeIntervalSince(now) <= 60
    }
}

struct LocalOAuthCredential: Decodable, Sendable {
    let accessToken: String
    let refreshToken: String
    let expiry: Date?
    var email: String? = nil

    /// agy wraps the Go oauth2 token: {"token": {...}, "id_token_email": "..."}.
    private struct Envelope: Decodable {
        let token: LocalOAuthCredential
        let id_token_email: String?
    }

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiry
    }

    var access: LocalAccessToken { LocalAccessToken(value: accessToken, expiry: expiry) }

    static func decode(_ data: Data) throws -> Self {
        let prefix = "go-keyring-base64:"
        var json = data
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           text.hasPrefix(prefix) {
            guard let decoded = Data(base64Encoded: String(text.dropFirst(prefix.count))) else {
                throw LocalLoginError.invalidCredential
            }
            json = decoded
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions.insert(.withFractionalSeconds)
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions.remove(.withFractionalSeconds)
            guard let date = formatter.date(from: text) else { throw LocalLoginError.invalidCredential }
            return date
        }
        var token: Self
        if let envelope = try? decoder.decode(Envelope.self, from: json) {
            token = envelope.token
            token.email = envelope.id_token_email?.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let plain = try? decoder.decode(Self.self, from: json) {
            token = plain
        } else {
            throw LocalLoginError.invalidCredential
        }
        guard !token.accessToken.isEmpty, !token.refreshToken.isEmpty else {
            throw LocalLoginError.invalidCredential
        }
        return token
    }
}

private struct LocalKeychainItem: LocalCredentialSource {
    let service: String
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecMatchLimit as String: kSecMatchLimitOne]
    }

    func isPresent() -> Bool {
        var request = query
        request[kSecReturnAttributes as String] = true
        var attributes: CFTypeRef?
        return SecItemCopyMatching(request as CFDictionary, &attributes) == errSecSuccess
    }

    func read() throws -> Data {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw LocalLoginError.keychain(status)
        }
        return data
    }
}

private enum AgyLogin {
    static let keychain = LocalKeychainItem(service: "gemini", account: "antigravity")
    // Installed-app OAuth client constants, also published in CLIProxyAPI.
    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let clientSecret = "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"

    static func renew(_ refreshToken: String, client: CPAQuotaClient) async throws -> LocalAccessToken {
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "client_secret", value: clientSecret),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ]
        let reply = try await client.localRequest("POST", "https://oauth2.googleapis.com/token",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B"))
        guard let token = reply["access_token"] as? String, !token.isEmpty,
              let seconds = reply["expires_in"] as? Double, seconds > 0 else {
            throw LocalLoginError.invalidRefresh
        }
        return LocalAccessToken(value: token, expiry: Date().addingTimeInterval(seconds))
    }

    static func prepare(_ file: CPAAuthFile, token: String, client: CPAQuotaClient) async throws -> CPAAuthFile {
        var account = file
        if account.projectID == nil {
            account.projectID = try await projectID(token: token, client: client)
        }
        return account
    }

    private static func projectID(token: String, client: CPAQuotaClient) async throws -> String {
        let headers = ["Authorization": "Bearer \(token)", "Content-Type": "application/json",
                       "User-Agent": "antigravity/hub/2.23.0 darwin/arm64"]
        let body = #"{"metadata":{"ideType":"ANTIGRAVITY"}}"#
        let hosts = ["cloudcode-pa.googleapis.com", "daily-cloudcode-pa.googleapis.com"]
        var lastError: Error = LocalLoginError.missingProject
        for host in hosts {
            do {
                let reply = try await client.localRequest("POST", "https://\(host)/v1internal:loadCodeAssist",
                                                         headers: headers, body: body)
                let raw = reply["cloudaicompanionProject"]
                let project = (raw as? String ?? (raw as? [String: Any])?["id"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let project, !project.isEmpty else { throw LocalLoginError.missingProject }
                return project
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }
}

private enum LocalLoginError: LocalizedError {
    case keychain(OSStatus)
    case homeKeychain(String)
    case homeKeychainLocked(String)
    case invalidCredential
    case invalidRefresh
    case missingProject

    var errorDescription: String? {
        switch self {
        case .keychain(let status): return "无法读取 CLI 登录的钥匙串条目（错误 \(status)）。"
        case .homeKeychain(let name): return "agy-\(name) 没有登录，请运行 agy-\(name) 登录。"
        case .homeKeychainLocked(let name): return "agy-\(name) 的钥匙串锁着、没解开，稍后再刷新。"
        case .invalidCredential: return "CLI 登录的凭证格式不正确。"
        case .invalidRefresh: return "OAuth 续期响应缺少有效的令牌或到期时间。"
        case .missingProject: return "Antigravity 登录未返回项目 ID。"
        }
    }
}
