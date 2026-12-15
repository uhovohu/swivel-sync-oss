import Foundation

struct LocalLoginSelection: Codable {
    let id: String
    var name: String
    let kind: String
    var hidden: Bool? = nil
    var usageDisabled: Bool? = nil

    var email: String? { name.isEmpty || name == id ? nil : name }
}

struct LocalLoginDetails: Codable, Equatable {
    var displayName: String?
    var plan: String?
}

/// One entry per supported local login. All provider-specific acquisition and
/// preparation lives here, leaving the UI and refresh scheduler generic.
struct LocalLogin: Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String
    var home: URL? = nil
    let isPresent: @Sendable () -> Bool
    let read: @Sendable () throws -> LocalOAuthCredential

    /// One entry per account home made by `agy-account`.
    static var registry: [LocalLogin] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return agyHomes(in: SwivelDirMigration.agyHomesRoot(in: home)).map { name, dir in
            let source = AgyLoginSource(home: dir, keychain: HomeKeychainItem(home: dir))
            return LocalLogin(id: "agy:\(name)", name: "Antigravity CLI（agy-\(name)）", kind: "antigravity",
                              home: dir, isPresent: { source.isPresent() }, read: { try source.read() })
        }
    }

    /// Account homes: folders holding their own login keychain or agy's login file.
    static func agyHomes(in root: URL) -> [(name: String, dir: URL)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let markers = ["Library/Keychains/login.keychain-db", AgyLoginSource.filePath]
        return dirs
            .filter { dir in markers.contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) } }
            .map { ($0.lastPathComponent, $0) }
            .sorted { $0.name < $1.name }
    }

    static func detect(_ logins: [LocalLogin]) -> [String: String?] {
        Dictionary(uniqueKeysWithValues: logins.filter { $0.isPresent() }.map { login -> (String, String?) in
            (login.id, (try? login.read())?.email)
        })
    }

    /// The page's group title for a login kind.
    static func toolName(_ kind: String) -> String { kind == "antigravity" ? "AGY" : kind.uppercased() }
}

protocol LocalCredentialSource: Sendable {
    func isPresent() -> Bool
    func read() throws -> Data
}

/// agy's login for one home, from the token file or the keychain item
/// gemini/antigravity-unified or gemini/antigravity. The file wins; the
/// keychain is touched only when there's no file. A file that's there but
/// won't parse is an error, never a reason to fall back.
struct AgyLoginSource: Sendable {
    static let filePath = ".gemini/antigravity-cli/antigravity-oauth-token"
    let home: URL
    let keychain: any LocalCredentialSource

    private var file: URL { home.appendingPathComponent(Self.filePath) }
    private var hasFile: Bool { FileManager.default.fileExists(atPath: file.path) }

    func isPresent() -> Bool { hasFile || keychain.isPresent() }

    func read() throws -> LocalOAuthCredential {
        guard hasFile else { return try LocalOAuthCredential.decode(keychain.read()) }
        let data: Data
        do { data = try Data(contentsOf: file) } catch { throw LocalLoginError.unreadableFile(file.path) }
        do { return try LocalOAuthCredential.decode(data) } catch { throw LocalLoginError.invalidFile(file.path) }
    }
}

/// agy's login in an account home's own keychain. agy reaches it through
/// `/usr/bin/security`, which follows $HOME, so Swivel does the same: the
/// item trusts that tool, so reading it never prompts. The keychain's
/// password is empty and macOS locks it on every restart, so each read
/// unlocks it first; otherwise `security` would ask for that password.
private struct HomeKeychainItem: LocalCredentialSource {
    let home: URL

    private func run(_ arguments: [String]) -> (status: Int32, output: Data) {
        guard let result = try? Subprocess.run(URL(fileURLWithPath: "/usr/bin/security"), arguments, home: home)
        else { return (-1, Data()) }
        return (result.status, result.output)
    }

    /// Exit status of `security` when the item is missing (errSecItemNotFound).
    private static let notFound: Int32 = 44

    /// agy 1.5+ signs in through the unified flow and stores the login as
    /// account antigravity-unified; older logins use account antigravity.
    /// The unified item wins: a fresh sign-in leaves the old item stale.
    private static let accounts = ["antigravity-unified", "antigravity"]

    private func security(_ extra: [String]) -> (status: Int32, output: Data) {
        let keychain = home.appendingPathComponent("Library/Keychains/login.keychain-db").path
        _ = run(["unlock-keychain", "-p", "", keychain])
        var result: (status: Int32, output: Data) = (Self.notFound, Data())
        for account in Self.accounts {
            result = run(["find-generic-password", "-s", "gemini", "-a", account] + extra + [keychain])
            if result.status != Self.notFound { return result }
        }
        return result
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
    /// Unified sessions delegate renewal to agy.
    var unified = false

    /// agy wraps the Go oauth2 token: {"token": {...}, "id_token_email": "...", "unified": true}.
    private struct Envelope: Decodable {
        let token: LocalOAuthCredential
        let id_token_email: String?
        let unified: Bool?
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
            guard let date = ISO8601.parse(text) else { throw LocalLoginError.invalidCredential }
            return date
        }
        var token: Self
        if let envelope = try? decoder.decode(Envelope.self, from: json) {
            token = envelope.token
            token.email = envelope.id_token_email?.trimmingCharacters(in: .whitespacesAndNewlines)
            token.unified = envelope.unified ?? false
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

extension LocalLogin {
    // Installed-app OAuth client constants, also published in CLIProxyAPI.
    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    private static let clientSecret = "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"
    func renew(_ refreshToken: String, _ client: CPAQuotaClient) async throws -> LocalAccessToken {
        let form = CPAQuotaClient.formEncoded([
            ("client_id", Self.clientID), ("client_secret", Self.clientSecret),
            ("grant_type", "refresh_token"), ("refresh_token", refreshToken)
        ])
        let reply = try await client.localRequest("POST", "https://oauth2.googleapis.com/token",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: form)
        guard let token = reply["access_token"] as? String, !token.isEmpty,
              let seconds = reply["expires_in"] as? Double, seconds > 0 else {
            throw LocalLoginError.invalidRefresh
        }
        return LocalAccessToken(value: token, expiry: Date().addingTimeInterval(seconds))
    }

    func prepare(token: String, client: CPAQuotaClient) async throws -> CPAAuthFile {
        let prepared = try await projectID(token: token, client: client)
        return CPAAuthFile(id: id, kind: kind, email: "", authIndex: "",
                           planType: prepared.plan, projectID: prepared.project)
    }

    static func agyPlan(_ reply: [String: Any]) -> String? {
        for key in ["paidTier", "currentTier"] {
            guard let tier = reply[key] as? [String: Any] else { continue }
            let id = tier["id"] as? String
            let name = (tier["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let searchable = [id, name].compactMap { $0 }.joined(separator: " ").lowercased()
            if searchable.contains("ultra") { return "Ultra" }
            if searchable.contains("pro") { return "Pro" }
            if id?.lowercased().contains("free") == true { return "Free" }
            if let name, !name.isEmpty {
                return name.hasPrefix("Google AI ") ? String(name.dropFirst("Google AI ".count)) : name
            }
        }
        return nil
    }

    private func projectID(token: String, client: CPAQuotaClient) async throws -> (project: String, plan: String?) {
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
                return (project, Self.agyPlan(reply))
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }
}

private enum LocalLoginError: LocalizedError {
    case unreadableFile(String)
    case invalidFile(String)
    case homeKeychain(String)
    case homeKeychainLocked(String)
    case invalidCredential
    case invalidRefresh
    case missingProject

    var errorDescription: String? {
        switch self {
        case .homeKeychain(let name): return "agy-\(name) 没有登录，请运行 agy-\(name) 登录。"
        case .homeKeychainLocked(let name): return "agy-\(name) 的钥匙串锁着、没解开，稍后再刷新。"
        case .unreadableFile(let path): return "无法读取 agy 登录文件：\(path)。"
        case .invalidFile(let path): return "agy 登录文件格式不正确，无法解析：\(path)。"
        case .invalidCredential: return "CLI 登录的凭证格式不正确。"
        case .invalidRefresh: return "OAuth 续期响应缺少有效的令牌或到期时间。"
        case .missingProject: return "Antigravity 登录未返回项目 ID。"
        }
    }
}
