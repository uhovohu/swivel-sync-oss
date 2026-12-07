import Foundation
import CoreFoundation

struct CPASource: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var baseURL: String
}

struct QuickSource: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var url: String
}

enum APIKind: String, Codable, CaseIterable, Sendable {
    case ollama
    case deepseek
    case openAI
    case claudeGrant
    case gemini
    case exa
    case parallel
    case opencode
    case deeprelay

    var requiresSecret: Bool { self != .gemini && self != .exa && self != .parallel }
    var supportsCPABilling: Bool { self == .openAI || self == .claudeGrant || self == .gemini }
    var isSubscription: Bool { self == .opencode || self == .deeprelay }
    /// Balance the user enters by hand and spends down locally or from CPA billing.
    var usesEnteredBalance: Bool { self == .gemini || self == .exa }
    /// A hand-entered expiry date (lasting the whole day) applies.
    var usesEnteredExpiry: Bool { self == .gemini || self == .parallel }

    var title: String {
        switch self {
        case .ollama: return "Ollama"
        case .deepseek: return "DeepSeek"
        case .openAI: return "OpenAI 赠额"
        case .claudeGrant: return "Claude 赠额"
        case .gemini: return "Gemini"
        case .exa: return "Exa"
        case .parallel: return "Parallel"
        case .opencode: return "OpenCode Go"
        case .deeprelay: return "DeepRelay"
        }
    }
}

struct CPABillingRef: Codable, Equatable, Hashable, Sendable {
    var cpa: String
    var match: String

    func matches(_ credential: CPABillingCredential) -> Bool {
        // A credential's value (a hash), a full label saved by an earlier version, or an upstream name.
        credential.value == match || credential.label == match || credential.label.hasPrefix(match + " ·")
    }

    static func upstream(_ name: String, on ids: [String]) -> [Self] {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        var seen: Set<String> = []
        return ids.filter { seen.insert($0).inserted }.map { Self(cpa: $0, match: name) }
    }
}

struct CPABillingCredential: Sendable {
    var value: String
    var label: String

    /// API-key credentials carry a masked key (`name · sk-ant…AAAA`); signed-in accounts don't.
    var isAPIKey: Bool { label.components(separatedBy: " · ").last?.contains("…") == true }

    static func matching(_ credentials: [Self], secret: String) -> [Self] {
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { return [] }
        let masked = "\(secret.prefix(6))…\(secret.suffix(4))"
        return credentials.filter { $0.label.hasSuffix(" · " + masked) }
    }
}

struct APISource: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var kind: APIKind
    var name: String
    var grantDay: Int? = nil
    var grantAmount: Double? = nil
    var cpaBilling: [CPABillingRef] = []
    var balance: Double? = nil
    var balanceSetAt: Date? = nil
    var expiresAt: Date? = nil

    private enum LegacyKeys: String, CodingKey { case cpaUpstream }
    private static let cpaIDs = CodingUserInfoKey(rawValue: "cpaIDs")!

    static func configurationDecoder(cpaIDs: [String]) -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[Self.cpaIDs] = cpaIDs
        return decoder
    }

    /// A hand-entered expiry date lasts through that whole day (system time zone).
    var expiryEnd: Date? { expiresAt.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: $0) } }

    static let expiryDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func parseExpiryDate(_ text: String) -> Date? {
        let formatter = expiryDateFormatter
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }
}

extension APISource {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        kind = try values.decode(APIKind.self, forKey: .kind)
        name = try values.decode(String.self, forKey: .name)
        grantDay = try values.decodeIfPresent(Int.self, forKey: .grantDay)
        grantAmount = try values.decodeIfPresent(Double.self, forKey: .grantAmount)
        balance = try values.decodeIfPresent(Double.self, forKey: .balance)
        balanceSetAt = try values.decodeIfPresent(Date.self, forKey: .balanceSetAt)
        expiresAt = try values.decodeIfPresent(Date.self, forKey: .expiresAt)
        if let refs = try values.decodeIfPresent([CPABillingRef].self, forKey: .cpaBilling) {
            cpaBilling = refs
        } else if kind.supportsCPABilling,
                  let ids = decoder.userInfo[Self.cpaIDs] as? [String],
                  let name = try decoder.container(keyedBy: LegacyKeys.self).decodeIfPresent(String.self, forKey: .cpaUpstream) {
            cpaBilling = CPABillingRef.upstream(name, on: ids)
        }
    }
}

struct CPAQuotaBucket: Codable, Equatable, Sendable {
    var window: String
    var remainingFraction: Double?
    var resetTime: Date?
}

struct CPAQuotaGroup: Codable, Equatable, Sendable {
    var name: String
    var buckets: [CPAQuotaBucket]
}

struct CPACooldown: Codable, Equatable, Sendable {
    var model: String
    var until: Date
}

/// One CPA account as the page shows it, built from its stored record.
struct CPAAccountQuota: Identifiable, Sendable {
    var id: String
    var kind: String
    var email: String
    var plan: String? = nil
    var groups: [CPAQuotaGroup] = []
    /// Why the last query failed; the row keeps showing older data if any.
    var error: String? = nil
    /// When the data shown was fetched; nil = never fetched.
    var fetchedAt: Date? = nil
    var cooldowns: [CPACooldown] = []
    /// Shown before the query time, which appears only while the pointer is on the row.
    var hoverNote: String? = nil
}

struct CPAResult: Sendable {
    var accounts: [CPAAccountQuota] = []
    /// The oldest query time among this CPA's accounts.
    var fetchedAt: Date? = nil
    var error: String? = nil
}

struct APIBalance: Sendable {
    var balance: Double? = nil
    var allowance: Double? = nil
    var expiresAt: Date? = nil
    var permanentBalance: Double? = nil
    var plan: String? = nil
    var error: String? = nil
    var cpaCost: Double? = nil
    /// OpenCode Go or DeepRelay subscription windows, shown as progress bars.
    var subscriptionWindows: [CPAQuotaBucket] = []
    var cooldowns: [CPACooldown] = []
}

/// One entry of Exa's local spend ledger.
struct ExaSpendEntry: Equatable, Sendable {
    var ts: Date
    var cost: Double
}

/// Exa's two balances after applying the local ledger: this month's grant left
/// and the permanent amount left after each month's grant is exhausted.
struct ExaBalance: Equatable, Sendable {
    var monthly: Double
    var permanent: Double
}

/// One entry of a CPA's auth-files list, with what a quota query needs.
/// Kept in memory only.
struct CPAAuthFile: Sendable {
    var id: String
    var kind: String
    var email: String
    var authIndex: String
    var planType: String? = nil
    var chatgptAccountID: String? = nil
    var projectID: String? = nil
    var xaiUserID: String? = nil
    var cooldowns: [CPACooldown] = []
}

/// What one account's quota query returns.
struct CPAQuotaData: Sendable {
    var plan: String? = nil
    var groups: [CPAQuotaGroup] = []
    var resetCredits: Int? = nil
}

/// Queries subscription quota through a CPA's management API, and API
/// balances from providers or CPA Key Billing.
///
/// Subscription quota: `GET /v0/management/auth-files` lists the accounts;
/// each account is then queried with `POST /v0/management/api-call`, which
/// forwards one request to the provider with that account's own credential
/// (the `$TOKEN$` placeholder is filled in by the CPA, so no account token
/// ever reaches this app). Requests and parsing follow the CPA management
/// center (router-for-me/Cli-Proxy-API-Management-Center).
final class CPAQuotaClient: @unchecked Sendable {
    private let session: URLSession

    init(session: URLSession? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        self.session = session ?? URLSession(configuration: configuration)
    }

    func fetchQuick(source: QuickSource, secret: String) async throws -> CPAResult {
        guard let url = CPAAddress.url(source.url, allowsQuery: true) else { throw QueryError.invalidURL }
        let json = try await get(url, secret: secret)
        return try parseQuick(json)
    }

    private func parseQuick(_ json: [String: Any]) throws -> CPAResult {
        guard let entries = json["accounts"] as? [[String: Any]],
              let fetchedAt = date(json["fetched_at"]) else { throw QueryError.invalidResponse }
        let accounts = try entries.map { entry in
            guard let id = string(entry["id"]), let email = entry["email"] as? String else {
                throw QueryError.invalidResponse
            }
            var account = CPAAccountQuota(id: id, kind: "quick", email: email, fetchedAt: fetchedAt)
            if let error = string(entry["error"]) {
                account.error = error
                return account
            }
            guard let usage = dictionary(entry["usage"]),
                  let session = dictionary(usage["session"]), let monthly = dictionary(usage["monthly"]) else {
                account.error = QueryError.invalidResponse.localizedDescription
                return account
            }
            let subscription = dictionary(usage["subscription"])
            let plan = string(subscription?["subscription_type"])
            account.plan = plan == "QUICK_LITE_FREE_TRIAL" ? "Plus 试用" : plan
            account.groups = [CPAQuotaGroup(name: "", buckets: [
                quickBucket("S", session), quickBucket("M", monthly)
            ])]
            if let minutes = number(session["resume_in_minutes"]), minutes > 0 {
                account.cooldowns = [CPACooldown(model: "会话", until: fetchedAt.addingTimeInterval(minutes * 60))]
            }
            return account
        }
        return CPAResult(accounts: accounts, fetchedAt: fetchedAt)
    }

    private func quickBucket(_ label: String, _ bucket: [String: Any]) -> CPAQuotaBucket {
        let percent = number(bucket["percent"]) ?? {
            guard let used = number(bucket["used"]), let limit = number(bucket["limit"]), limit > 0 else { return nil }
            return used / limit * 100
        }()
        return CPAQuotaBucket(window: label, remainingFraction: percent.map { remaining(usedPercent: $0) },
                              resetTime: date(bucket["resets_at"]))
    }

    /// Enabled accounts, grouped by provider in display order.
    func authFiles(source: CPASource, secret: String) async throws -> [CPAAuthFile] {
        let url = try endpoint(source.baseURL, path: "/v0/management/auth-files")
        let json = try await get(url, secret: secret, isCPA: true)
        return try parseAuthFiles(json)
    }

    /// Parses the account list independently of transport, including CLI-only cooldowns.
    func parseAuthFiles(_ json: [String: Any]) throws -> [CPAAuthFile] {
        guard let files = json["files"] as? [[String: Any]] else { throw QueryError.invalidResponse }
        let rank = ["codex": 0, "antigravity": 1, "gemini-web2api": 2, "claude": 3, "xai": 4, "opencode-go": 5]
        return files.enumerated().compactMap { index, file -> CPAAuthFile? in
            if file["disabled"] as? Bool == true { return nil }
            let scopes = [file, file["metadata"] as? [String: Any] ?? [:], file["attributes"] as? [String: Any] ?? [:]]
            // The CPA may supply decoded claims or a raw JWT.
            let accountScopes = scopes + scopes.compactMap { claims($0["id_token"]) }
            func first(_ keys: [String], in sources: [[String: Any]]) -> String? {
                for source in sources {
                    for key in keys {
                        if let value = string(source[key]) { return value }
                    }
                }
                return nil
            }
            let name = string(file["name"]) ?? string(file["id"]) ?? "account-\(index)"
            let kind = (string(file["type"]) ?? string(file["provider"]) ?? "unknown").lowercased()
            let email = string(file["email"]) ?? string(file["account"]) ?? string(file["label"]) ?? ""
            return CPAAuthFile(
                id: name, kind: kind, email: email,
                authIndex: string(file["auth_index"]) ?? string(file["authIndex"]) ?? "",
                planType: first(["plan_type", "planType"], in: accountScopes)?.lowercased(),
                chatgptAccountID: first(["chatgpt_account_id", "chatgptAccountId"], in: accountScopes),
                projectID: first(["project_id", "projectId"], in: scopes)
                    ?? string((file["attributes"] as? [String: Any])?["gemini_virtual_project"]),
                xaiUserID: first(["sub", "subject", "user_id", "userId"], in: scopes),
                cooldowns: (file["cooldowns"] as? [Any] ?? []).compactMap { raw in
                    guard let cooldown = raw as? [String: Any],
                          let model = cooldown["model_key"] as? String,
                          !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let until = date(cooldown["retry_at"]) else { return nil }
                    return CPACooldown(model: model, until: until)
                })
        }.sorted { rank[$0.kind, default: 6] < rank[$1.kind, default: 6] }
    }

    /// One account's quota, through the CPA's api-call forwarder or quota endpoint.
    func fetchQuota(source: CPASource, secret: String, file: CPAAuthFile) async throws -> CPAQuotaData {
        guard !file.authIndex.isEmpty else { throw QueryError.invalidResponse }
        if file.kind == "gemini-web2api" || file.kind == "opencode-go" {
            do {
                if file.kind == "opencode-go" {
                    return try await genericQuota(source: source, secret: secret, file: file)
                }
                return try await pluginQuota(source: source, secret: secret, file: file)
            } catch QueryError.http(404, true) {
                // Optional plugin / generic quota endpoints may be absent while the CPA's
                // ordinary account forwarding remains fully functional.
                throw QueryError.unsupportedKind
            }
        }
        let call = Forwarder(client: self, route: .cpa(source, secret, file.authIndex))
        return try await providerQuota(call, file: file)
    }

    func fetchLocalQuota(accessToken: String, file: CPAAuthFile) async throws -> CPAQuotaData {
        let call = Forwarder(client: self, route: .local(accessToken))
        return try await providerQuota(call, file: file)
    }

    func fetchAPI(source: APISource, secret: String, cpaSources: [(source: CPASource, secret: String)] = [],
                  now: Date = Date()) async -> APIBalance {
        do {
            switch source.kind {
            case .ollama:
                let json = try await get(URL(string: "https://ollama.com/api/balance")!, secret: secret)
                guard let included = json["included"] as? [String: Any],
                      let balance = number(included["balance_usd"]),
                      let allowance = number(included["allowance_usd"]) else {
                    throw QueryError.invalidResponse
                }
                return APIBalance(balance: balance, allowance: allowance,
                                  expiresAt: date((included["period"] as? [String: Any])?["until"]))
            case .deepseek:
                let json = try await get(URL(string: "https://api.deepseek.com/user/balance")!, secret: secret)
                guard let infos = json["balance_infos"] as? [[String: Any]],
                      let cny = infos.first(where: { ($0["currency"] as? String) == "CNY" }),
                      let balance = number(cny["total_balance"]) else {
                    throw QueryError.invalidResponse
                }
                return APIBalance(balance: balance)
            case .openAI, .claudeGrant:
                return try await grantBalance(source: source, secret: secret, cpaSources: cpaSources, now: now)
            case .gemini:
                guard !source.cpaBilling.isEmpty else { throw QueryError.missingCPABilling }
                guard let balance = source.balance, balance.isFinite, let start = source.balanceSetAt else {
                    throw QueryError.invalidBalance
                }
                let cost = try await cpaCost(cpaSources, refs: source.cpaBilling, start: start, end: now)
                return APIBalance(balance: balance - cost, expiresAt: source.expiryEnd, cpaCost: cost)
            case .exa:
                guard let permanent = source.balance, permanent.isFinite, let start = source.balanceSetAt else {
                    throw QueryError.invalidBalance
                }
                guard let monthly = source.grantAmount, monthly.isFinite, monthly > 0 else {
                    throw QueryError.invalidGrant
                }
                let entries = Self.exaSpentEntries(at: Self.exaSpendFile)
                let remaining = Self.exaBalance(entries: entries, setAt: start, permanent: permanent,
                                                monthlyGrant: monthly, now: now)
                let monthStart = Self.utcCalendar.date(from: Self.utcCalendar.dateComponents([.year, .month], from: now))!
                let nextReset = Self.utcCalendar.date(byAdding: .month, value: 1, to: monthStart)!
                return APIBalance(balance: remaining.monthly, allowance: monthly, expiresAt: nextReset,
                                  permanentBalance: remaining.permanent)
            case .parallel:
                return try await parallelBalance(source: source)
            case .opencode:
                return try await opencodeBalance(secret: secret)
            case .deeprelay:
                return try await deeprelayBalance(secret: secret)
            }
        } catch {
            return APIBalance(error: error.localizedDescription)
        }
    }

    /// OpenCode Go: `usage.rolling/weekly/monthly`, each `{status, percent, resetsAt}`.
    /// `percent` is used%; `status` "rate-limited" marks that window as cooling down.
    private func opencodeBalance(secret: String) async throws -> APIBalance {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        var request = URLRequest(url: URL(string: "https://opencode.ai/inference/go/v1/usage")!, timeoutInterval: 20)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("SwivelSync", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let json: [String: Any]
        do {
            json = try await send(request, isCPA: false)
        } catch QueryError.http(401, false) {
            throw QueryError.opencodeInvalidKey
        } catch QueryError.http(403, false) {
            throw QueryError.opencodeNoEntitlement
        }
        guard let usage = dictionary(json["usage"]) else { throw QueryError.invalidResponse }
        let labels = [("5h", "rolling"), ("7d", "weekly"), ("M", "monthly")]
        var windows: [CPAQuotaBucket] = []
        var cooldowns: [CPACooldown] = []
        for (label, key) in labels {
            guard let window = dictionary(usage[key]), let percent = number(window["percent"]) else {
                throw QueryError.invalidResponse
            }
            let reset = date(window["resetsAt"])
            windows.append(CPAQuotaBucket(window: label, remainingFraction: remaining(usedPercent: percent), resetTime: reset))
            if string(window["status"]) == "rate-limited", let reset { cooldowns.append(CPACooldown(model: label, until: reset)) }
        }
        return APIBalance(plan: "Go", subscriptionWindows: windows, cooldowns: cooldowns)
    }

    private func deeprelaySubscription(secret: String) async throws -> [String: Any] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        do {
            return try await get(URL(string: "https://api.deeprelay.ai/v1/billing/subscription")!, secret: secret)
        } catch QueryError.http(401, false) {
            throw QueryError.deeprelayInvalidKey
        }
    }

    private func deeprelayBalance(secret: String) async throws -> APIBalance {
        async let subscriptionResponse = deeprelaySubscription(secret: secret)
        async let balanceResponse = get(URL(string: "https://api.deeprelay.ai/v1/billing/balance")!, secret: secret)
        let subscription = try await subscriptionResponse
        // Balance is supplementary: quota remains useful when this endpoint fails.
        let balance = try? await balanceResponse
        return try Self.parseDeepRelay(subscription: subscription, balance: balance)
    }

    /// Parses the two provider responses without transport, for unit tests and cached data.
    static func parseDeepRelay(subscriptionData: Data, balanceData: Data? = nil) throws -> APIBalance {
        guard let subscription = (try? JSONSerialization.jsonObject(with: subscriptionData)) as? [String: Any] else {
            throw QueryError.invalidResponse
        }
        let balance: [String: Any]?
        if let balanceData {
            balance = (try? JSONSerialization.jsonObject(with: balanceData)) as? [String: Any]
        } else {
            balance = nil
        }
        return try parseDeepRelay(subscription: subscription, balance: balance)
    }

    private static func parseDeepRelay(subscription: [String: Any], balance: [String: Any]?) throws -> APIBalance {
        func number(_ value: Any?) -> Double? {
            let result: Double?
            if let value = value as? NSNumber {
                guard CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
                result = value.doubleValue
            } else if let value = value as? String {
                result = Double(value)
            } else {
                result = nil
            }
            return result.flatMap { $0.isFinite ? $0 : nil }
        }
        func ratio(usage: [String: Any], quota: [String: Any], usedKey: String, limitKey: String) throws -> Double? {
            guard let limit = number(quota[limitKey]) else { throw QueryError.invalidResponse }
            guard limit > 0 else { return nil }
            guard let used = number(usage[usedKey]) else { throw QueryError.invalidResponse }
            return used / limit
        }
        func bucket(window: String, input: Double?, output: Double?, reset: Date?) -> CPAQuotaBucket? {
            guard let used = [input, output].compactMap({ $0 }).max() else { return nil }
            return CPAQuotaBucket(window: window, remainingFraction: min(1, max(0, 1 - used)), resetTime: reset)
        }

        guard subscription["subscribed"] as? Bool == true,
              let quota = subscription["quota"] as? [String: Any],
              let usage = subscription["usage"] as? [String: Any] else {
            throw QueryError.deeprelayNoSubscription
        }
        let weekly = bucket(
            window: "weekly",
            input: try ratio(usage: usage, quota: quota,
                             usedKey: "weekly_weighted_input_tokens", limitKey: "weekly_input_tokens"),
            output: try ratio(usage: usage, quota: quota,
                              usedKey: "weekly_weighted_output_tokens", limitKey: "weekly_output_tokens"),
            reset: (usage["week_resets_at"] as? String).flatMap { isoDate($0) })
        let monthlyReset = (usage["period_end"] as? String) ?? (subscription["current_period_end"] as? String)
        let monthly = bucket(
            window: "monthly",
            input: try ratio(usage: usage, quota: quota,
                             usedKey: "weighted_input_tokens", limitKey: "input_tokens_monthly"),
            output: try ratio(usage: usage, quota: quota,
                              usedKey: "weighted_output_tokens", limitKey: "output_tokens_monthly"),
            reset: monthlyReset.flatMap { isoDate($0) })
        let amount = balance.flatMap { json -> Double? in
            if let dollars = number(json["balance_dollars"]) { return dollars }
            return number(json["balance_cents"]).map { $0 / 100 }
        }
        let plan = ((subscription["plan"] as? [String: Any])?["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return APIBalance(balance: amount, plan: plan?.isEmpty == false ? plan : nil,
                          subscriptionWindows: [weekly, monthly].compactMap { $0 })
    }

    /// Parallel: OAuth refresh, then the official service balance. The
    /// refreshed token (with its rotated `refresh_token`) is written back
    /// atomically, because the server invalidates the previous one.
    private func parallelBalance(source: APISource) async throws -> APIBalance {
        let (clientID, token) = try Self.parallelAuth()
        guard let refreshToken = token["refresh_token"] as? String,
              !refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QueryError.parallelMissingAuth
        }

        let refresh = formRequest("https://platform.parallel.ai/getServiceKeys/token", fields: [
            ("grant_type", "refresh_token"), ("client_id", clientID), ("refresh_token", refreshToken)
        ])
        let refreshed: [String: Any]
        do {
            refreshed = try await send(refresh, isCPA: false)
        } catch QueryError.http(let status, false) where (400...499).contains(status) {
            throw QueryError.parallelAuthExpired
        }
        guard let accessToken = refreshed["access_token"] as? String,
              !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QueryError.invalidResponse
        }
        try? Self.writeParallelToken(refreshed, keepingRefreshFrom: token)

        var balance = URLRequest(url: URL(string: "https://api.parallel.ai/account/service/v1/balance")!,
                                  timeoutInterval: 20)
        balance.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        balance.setValue("application/json", forHTTPHeaderField: "Accept")
        let json = try await send(balance, isCPA: false)
        guard let credit = number(json["credit_balance_cents"]),
              let pending = number(json["pending_debit_balance_cents"]) else {
            throw QueryError.invalidResponse
        }
        return APIBalance(balance: (credit - pending) / 100, expiresAt: source.expiryEnd)
    }

    /// Parallel: RFC 8628 device authorization. Opens the provider's
    /// verification page in the browser, then polls the token endpoint until
    /// the user approves or the code expires. On success the fresh
    /// `access_token`/`refresh_token` pair replaces `oauth-token.json`.
    func authorizeParallel(open: @escaping @MainActor (URL) -> Void) async throws {
        let clientID = try Self.parallelClientID()

        let codeRequest = formRequest(
            "https://platform.parallel.ai/getServiceKeys/device/code",
            fields: [("client_id", clientID), ("scope", "balance:read usage:read")])
        let (codeStatus, codeBody) = try await postForm(codeRequest)
        guard (200...299).contains(codeStatus) else { throw QueryError.http(codeStatus, false) }
        guard let deviceCode = string(codeBody["device_code"]),
              let verificationURI = string(codeBody["verification_uri"]),
              let expires = number(codeBody["expires_in"]), expires > 0 else {
            throw QueryError.invalidResponse
        }
        let verificationComplete = string(codeBody["verification_uri_complete"])
        let interval = max(1, Int(number(codeBody["interval"]) ?? 5))

        guard let openURL = URL(string: verificationComplete ?? verificationURI) else {
            throw QueryError.invalidURL
        }
        await open(openURL)

        let poll = formRequest(
            "https://platform.parallel.ai/getServiceKeys/token",
            fields: [
                ("grant_type", "urn:ietf:params:oauth:grant-type:device_code"),
                ("device_code", deviceCode),
                ("client_id", clientID)
            ])
        let deadline = Date().addingTimeInterval(expires)
        var delay = TimeInterval(interval)
        while true {
            try Task.checkCancellation()
            guard Date() < deadline else { throw QueryError.parallelAuthTimeout }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            try Task.checkCancellation()

            let (status, body) = try await postForm(poll)
            if (200...299).contains(status) {
                guard string(body["access_token"]) != nil, string(body["refresh_token"]) != nil else {
                    throw QueryError.invalidResponse
                }
                try Self.writeParallelToken(body, keepingRefreshFrom: [:])
                return
            }
            switch string(body["error"]) {
            case "authorization_pending":
                break
            case "slow_down":
                delay += 5
            case "access_denied":
                throw QueryError.parallelAccessDenied
            case "expired_token":
                throw QueryError.parallelAuthTimeout
            default:
                throw QueryError.http(status, false)
            }
        }
    }

    func testAPIConnection(source: APISource, secret: String) async -> String? {
        let now = Date()
        let midnight = Self.utcCalendar.startOfDay(for: now)
        if source.kind == .deeprelay {
            do {
                let subscription = try await deeprelaySubscription(secret: secret)
                _ = try Self.parseDeepRelay(subscription: subscription, balance: nil)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if source.kind == .openAI || source.kind == .claudeGrant,
           (try? grantPeriod(source: source, now: now).start) == midnight {
            // The new period has no complete days yet. Test with yesterday's report.
            do {
                _ = try await officialCost(kind: source.kind, start: midnight.addingTimeInterval(-86_400),
                                           end: midnight, secret: secret)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        return await fetchAPI(source: source, secret: secret, now: now).error
    }

    // MARK: - Subscription quota, per provider

    private struct Forwarder {
        enum Route {
            case cpa(CPASource, String, String)
            case local(String)
        }

        let client: CPAQuotaClient
        let route: Route

        /// The provider's JSON reply; throws unless it answered 2xx.
        func callAsFunction(_ method: String, _ url: String, _ header: [String: String],
                            data: String? = nil) async throws -> [String: Any] {
            switch route {
            case let .cpa(source, secret, authIndex):
                return try await client.apiCall(source: source, secret: secret, authIndex: authIndex,
                                                method: method, url: url, header: header, data: data)
            case .local(let accessToken):
                return try await client.localRequest(method, url,
                    headers: header.mapValues { $0.replacingOccurrences(of: "$TOKEN$", with: accessToken) },
                    body: data)
            }
        }
    }

    private func providerQuota(_ call: Forwarder, file: CPAAuthFile) async throws -> CPAQuotaData {
        switch file.kind {
        case "codex": return try await codexQuota(call, file: file)
        case "claude": return try await claudeQuota(call)
        case "antigravity": return try await antigravityQuota(call, file: file)
        case "xai": return try await xaiQuota(call, file: file)
        default: throw QueryError.unsupportedKind
        }
    }

    /// Direct provider requests, including OAuth refresh and account metadata.
    func localRequest(_ method: String, _ url: String, headers: [String: String],
                      body: String?) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard let endpoint = URL(string: url), endpoint.scheme == "https", endpoint.host != nil else {
            throw QueryError.invalidURL
        }
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        request.httpBody = body.map { Data($0.utf8) }
        return try await send(request, isCPA: false, delegate: NoRedirects())
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Codex: 5h and weekly windows, plan, and redeemable rate-limit resets.
    private func codexQuota(_ call: Forwarder, file: CPAAuthFile) async throws -> CPAQuotaData {
        var header = ["Authorization": "Bearer $TOKEN$",
                      "Content-Type": "application/json",
                      "User-Agent": "codex-tui/0.149.1 (Mac OS 26.5.2; arm64) iTerm.app/3.6.11 (codex-tui; 0.149.1)"]
        if let account = file.chatgptAccountID { header["Chatgpt-Account-Id"] = account }
        let json = try await call("GET", "https://chatgpt.com/backend-api/wham/usage", header)

        let rate = dictionary(json["rate_limit"] ?? json["rateLimit"])
        let windows = [dictionary(rate?["primary_window"] ?? rate?["primaryWindow"]),
                       dictionary(rate?["secondary_window"] ?? rate?["secondaryWindow"])]
        func seconds(_ window: [String: Any]?) -> Double? {
            number(window?["limit_window_seconds"] ?? window?["limitWindowSeconds"])
        }
        func isMonthly(_ window: [String: Any]?) -> Bool {
            guard let value = seconds(window) else { return false }
            return value >= 28 * 86400 && value <= 31 * 86400
        }
        // Classify by window length; payloads without one fall back to
        // primary = 5h, secondary = weekly.
        var fiveHour: Int?
        var weekly: Int?
        for (index, window) in windows.enumerated() where window != nil {
            if seconds(window) == 18000, fiveHour == nil { fiveHour = index }
            else if seconds(window) == 604800 || isMonthly(window), weekly == nil { weekly = index }
        }
        if fiveHour == nil, windows[0] != nil, weekly != 0 { fiveHour = 0 }
        if weekly == nil, windows[1] != nil, fiveHour != 1 { weekly = 1 }

        let limitReached = (rate?["limit_reached"] ?? rate?["limitReached"]) as? Bool == true
            || rate?["allowed"] as? Bool == false
        func bucket(_ name: String, _ window: [String: Any]) -> CPAQuotaBucket {
            let reset = date(window["reset_at"] ?? window["resetAt"])
                ?? number(window["reset_after_seconds"] ?? window["resetAfterSeconds"])
                    .map { Date().addingTimeInterval($0) }
            let used = number(window["used_percent"] ?? window["usedPercent"])
                ?? (limitReached && reset != nil ? 100 : nil)
            return CPAQuotaBucket(window: name, remainingFraction: used.map { remaining(usedPercent: $0) },
                                  resetTime: reset)
        }
        var buckets: [CPAQuotaBucket] = []
        if let index = fiveHour, let window = windows[index] { buckets.append(bucket("five_hour", window)) }
        if let index = weekly, let window = windows[index] {
            buckets.append(bucket(isMonthly(window) ? "monthly" : "weekly", window))
        }
        guard !buckets.isEmpty else { throw QueryError.invalidResponse }

        let credits = dictionary(json["rate_limit_reset_credits"] ?? json["rateLimitResetCredits"])
        return CPAQuotaData(
            plan: string(json["plan_type"] ?? json["planType"])?.lowercased() ?? file.planType,
            groups: [CPAQuotaGroup(name: "Codex", buckets: buckets)],
            resetCredits: number(credits?["available_count"] ?? credits?["availableCount"]).map { Int($0) })
    }

    /// Claude: 5h, 7d and the weekly Fable cap; the plan comes from the profile.
    private func claudeQuota(_ call: Forwarder) async throws -> CPAQuotaData {
        let header = ["User-Agent": "claude-cli/2.1.280 (external, cli)",
                      "Authorization": "Bearer $TOKEN$",
                      "Content-Type": "application/json",
                      "anthropic-beta": "oauth-2025-04-20"]
        let usageHeader = header.merging(["Accept": "application/json"]) { _, new in new }
        async let usageReply = call("GET", "https://api.anthropic.com/api/oauth/usage", usageHeader)
        // The plan is a nicety: a failed profile request doesn't fail the query.
        async let profileReply = try? call("GET", "https://api.anthropic.com/api/oauth/profile", header)
        let json = try await usageReply
        let profile = await profileReply

        func window(_ name: String, _ value: Any?) -> CPAQuotaBucket? {
            guard let value = dictionary(value), let used = number(value["utilization"]) else { return nil }
            return CPAQuotaBucket(window: name, remainingFraction: remaining(usedPercent: used),
                                  resetTime: date(value["resets_at"]))
        }
        var buckets = [window("five_hour", json["five_hour"]), window("seven_day", json["seven_day"])]
            .compactMap { $0 }
        // The weekly Fable cap is the `weekly_scoped` entry of `limits` whose
        // model is Fable; older payloads carried it as `iguana_necktie`.
        let fableLimits = (json["limits"] as? [[String: Any]] ?? []).filter { limit in
            let model = dictionary(dictionary(limit["scope"])?["model"])
            let name = string(model?["display_name"])?.lowercased() ?? ""
            return string(limit["kind"])?.lowercased() == "weekly_scoped"
                && (name == "fable" || name == "fable 5") && number(limit["percent"]) != nil
        }
        if let limit = fableLimits.first(where: { $0["is_active"] as? Bool == true }) ?? fableLimits.first,
           let used = number(limit["percent"]) {
            buckets.append(CPAQuotaBucket(window: "seven_day_fable",
                                          remainingFraction: remaining(usedPercent: used),
                                          resetTime: date(limit["resets_at"])))
        } else if let legacy = dictionary(json["iguana_necktie"]), number(legacy["limit_dollars"]) == nil,
                  number(legacy["used_dollars"]) == nil, number(legacy["remaining_dollars"]) == nil,
                  let fable = window("seven_day_fable", legacy) {
            buckets.append(fable)
        }
        guard !buckets.isEmpty else { throw QueryError.invalidResponse }
        return CPAQuotaData(plan: profile.flatMap { claudePlan($0) },
                            groups: [CPAQuotaGroup(name: "Claude", buckets: buckets)])
    }

    private func claudePlan(_ profile: [String: Any]) -> String? {
        let organization = dictionary(profile["organization"])
        let account = dictionary(profile["account"])
        if string(organization?["organization_type"])?.lowercased() == "claude_team",
           string(organization?["subscription_status"])?.lowercased() == "active" { return "Team" }
        // Only the rate-limit tier tells Max 5x from Max 20x.
        let tier = string(organization?["rate_limit_tier"] ?? organization?["rateLimitTier"])?.lowercased() ?? ""
        if tier.hasSuffix("claude_max_20x") { return "Max 20x" }
        if tier.hasSuffix("claude_max_5x") { return "Max 5x" }
        let isMax = account?["has_claude_max"] as? Bool
        let isPro = account?["has_claude_pro"] as? Bool
        if isMax == true { return "Max" }
        if isPro == true { return "Pro" }
        if isMax == false, isPro == false { return "Free" }
        return nil
    }

    /// Antigravity: the groups of the quota summary (Gemini, Claude / GPT, Argon).
    private func antigravityQuota(_ call: Forwarder, file: CPAAuthFile) async throws -> CPAQuotaData {
        guard let project = file.projectID else { throw QueryError.missingProject }
        let header = ["Authorization": "Bearer $TOKEN$",
                      "Content-Type": "application/json",
                      "User-Agent": "antigravity/hub/2.23.0 darwin/arm64"]
        let body = String(data: try JSONSerialization.data(withJSONObject: ["project": project]), encoding: .utf8)
        let hosts = ["https://daily-cloudcode-pa.googleapis.com",
                     "https://daily-cloudcode-pa.sandbox.googleapis.com",
                     "https://cloudcode-pa.googleapis.com"]
        var groups: [CPAQuotaGroup] = []
        var seen: [String: Set<String>] = [:]   // group name → bucket ids already taken
        var answered = false
        var lastError: Error = QueryError.invalidResponse
        for host in hosts {
            let json: [String: Any]
            do {
                json = try await call("POST", host + "/v1internal:retrieveUserQuotaSummary", header, data: body)
            } catch {
                // The CPA itself failing won't get better on another host.
                if Self.isCPAFailure(error) { throw error }
                lastError = error
                continue
            }
            // Some replies wrap the summary in `body`.
            let summary = json["groups"] == nil ? (dictionary(json["body"]) ?? json) : json
            guard let rawGroups = summary["groups"] as? [[String: Any]] else { continue }
            answered = true
            for (groupIndex, rawGroup) in rawGroups.enumerated() {
                let name = string(rawGroup["displayName"] ?? rawGroup["display_name"]) ?? "Quota Group \(groupIndex + 1)"
                for (bucketIndex, raw) in (rawGroup["buckets"] as? [[String: Any]] ?? []).enumerated() {
                    guard let fraction = fraction(raw["remainingFraction"] ?? raw["remaining_fraction"]) else { continue }
                    let rawWindow = string(raw["window"])
                    let id = string(raw["bucketId"] ?? raw["bucket_id"])
                        ?? "\(name)-\(rawWindow ?? "bucket")-\(bucketIndex + 1)"
                    guard seen[name, default: []].insert(id.lowercased()).inserted else { continue }
                    let bucket = CPAQuotaBucket(window: antigravityWindow(rawWindow), remainingFraction: fraction,
                                                resetTime: date(raw["resetTime"] ?? raw["reset_time"]))
                    if let index = groups.firstIndex(where: { $0.name == name }) {
                        groups[index].buckets.append(bucket)
                    } else {
                        groups.append(CPAQuotaGroup(name: name, buckets: [bucket]))
                    }
                }
            }
            // The daily hosts can answer with a Claude/GPT-only summary; keep
            // asking until a Gemini pool shows up.
            if seen.values.contains(where: { ids in ids.contains { $0.hasPrefix("gemini-") } }) { break }
        }
        guard answered else { throw lastError }
        guard !groups.isEmpty else { throw QueryError.invalidResponse }
        return CPAQuotaData(plan: file.planType, groups: groups)
    }

    private func antigravityWindow(_ raw: String?) -> String {
        switch raw?.lowercased() {
        case "5h", "five-hour", "five_hour": return "five_hour"
        case "weekly", "week": return "weekly"
        default: return raw ?? ""
        }
    }

    /// xAI: this week's credit usage. No usage and no period = not used yet
    /// this week, which the page words itself.
    private func xaiQuota(_ call: Forwarder, file: CPAAuthFile) async throws -> CPAQuotaData {
        var header = ["Authorization": "Bearer $TOKEN$",
                      "x-xai-token-auth": "xai-grok-cli",
                      "x-grok-client-version": "1.0.70",
                      "accept": "*/*",
                      "user-agent": "grok-pager/1.0.70 grok-shell/1.0.70 (macos; aarch64)"]
        if let user = file.xaiUserID { header["x-userid"] = user }
        let json = try await call("GET", "https://cli-chat-proxy.grok.com/v1/billing?format=credits", header)
        guard let config = dictionary(json["config"]) else { throw QueryError.invalidResponse }
        let period = dictionary(config["currentPeriod"] ?? config["current_period"])
        let reset = date(period?["end"]) ?? date(config["billingPeriodEnd"] ?? config["billing_period_end"])
        var buckets: [CPAQuotaBucket] = []
        if let used = number(config["creditUsagePercent"] ?? config["credit_usage_percent"]) {
            buckets.append(CPAQuotaBucket(window: "weekly", remainingFraction: remaining(usedPercent: used),
                                          resetTime: reset))
        }
        // Per-product usage (grokbuild, grokchat, ...) draws on these same
        // weekly credits, so only the overall figure is shown.
        return CPAQuotaData(groups: buckets.isEmpty ? [] : [CPAQuotaGroup(name: "xAI", buckets: buckets)])
    }

    /// An account whose quota a CPA plugin provides (Gemini Web): the CPA
    /// hands the request to that plugin, as the management page's 刷新额度
    /// does — `POST /v0/management/plugins/<id>/quota` with the account's
    /// `auth_index`. The plugin is the one whose `quota_provider` is the
    /// account's type. Its "current" window is five hours long.
    private func pluginQuota(source: CPASource, secret: String, file: CPAAuthFile) async throws -> CPAQuotaData {
        let list = try await get(try endpoint(source.baseURL, path: "/v0/management/plugins"),
                                 secret: secret, isCPA: true)
        let plugins = list["plugins"] as? [[String: Any]] ?? []
        guard let id = plugins.first(where: {
            string($0["quota_provider"])?.lowercased() == file.kind
        }).flatMap({ string($0["id"]) }) else { throw QueryError.unsupportedKind }
        let path = "/v0/management/plugins/" + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id) + "/quota"
        let json = try await postCPA(source, secret: secret, path: path, payload: ["auth_index": file.authIndex])
        return try parseNormalizedQuota(json)
    }

    /// An account whose quota uses CPA's generic quota endpoint (OpenCode Go):
    /// `POST /v0/management/quota/fetch` with the account's `auth_index`.
    private func genericQuota(source: CPASource, secret: String, file: CPAAuthFile) async throws -> CPAQuotaData {
        let json = try await postCPA(source, secret: secret, path: "/v0/management/quota/fetch",
                                     payload: ["auth_index": file.authIndex])
        var quota = try parseNormalizedQuota(json)
        // OpenCode Go's usage endpoint returns no tier name.
        quota.plan = quota.plan ?? "Go"
        return quota
    }

    /// Parses normalized CPA plugin/generic quota responses (`groups[].buckets[]`).
    private func parseNormalizedQuota(_ json: [String: Any]) throws -> CPAQuotaData {
        var groups: [CPAQuotaGroup] = []
        for (index, rawGroup) in (json["groups"] as? [[String: Any]] ?? []).enumerated() {
            let name = string(rawGroup["displayName"] ?? rawGroup["display_name"]) ?? "Quota Group \(index + 1)"
            let buckets: [CPAQuotaBucket] = (rawGroup["buckets"] as? [[String: Any]] ?? []).compactMap { raw in
                guard let fraction = fraction(raw["remainingFraction"] ?? raw["remaining_fraction"]) else { return nil }
                let window: String
                switch string(raw["window"])?.lowercased() {
                case "current", "rolling": window = "five_hour"
                case "weekly", "week": window = "weekly"
                case "monthly", "month": window = "monthly"
                case let other: window = other ?? ""
                }
                return CPAQuotaBucket(window: window, remainingFraction: fraction,
                                      resetTime: date(raw["resetTime"] ?? raw["reset_time"]))
            }
            if !buckets.isEmpty { groups.append(CPAQuotaGroup(name: name, buckets: buckets)) }
        }
        guard !groups.isEmpty else { throw QueryError.invalidResponse }
        let subscription = dictionary(json["subscription"])
        return CPAQuotaData(plan: subscription.flatMap { string($0["tierName"] ?? $0["tier_name"]) }, groups: groups)
    }

    /// `POST /v0/management/api-call`: the CPA sends one request to `url`
    /// with the account's credential in place of `$TOKEN$` and returns
    /// `{status_code, header, body}`; `body` is usually JSON kept as a string.
    fileprivate func apiCall(source: CPASource, secret: String, authIndex: String, method: String,
                             url: String, header: [String: String], data: String?) async throws -> [String: Any] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        var payload: [String: Any] = ["auth_index": authIndex, "method": method, "url": url, "header": header]
        if let data { payload["data"] = data }
        let reply: [String: Any]
        do {
            reply = try await postCPA(source, secret: secret, path: "/v0/management/api-call", payload: payload)
        } catch QueryError.http(404, true) {
            throw QueryError.unsupported
        }
        guard let status = number(reply["status_code"] ?? reply["statusCode"]).map({ Int($0) }) else {
            throw QueryError.invalidResponse
        }
        guard (200...299).contains(status) else { throw QueryError.upstream(status) }
        let body = reply["body"]
        if let text = body as? String {
            return try jsonObject(Data(text.utf8))
        }
        guard let json = body as? [String: Any] else { throw QueryError.invalidResponse }
        return json
    }

    private func postCPA(_ source: CPASource, secret: String, path: String, payload: [String: Any]) async throws -> [String: Any] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        var request = URLRequest(url: try endpoint(source.baseURL, path: path), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        request.setValue("curl/8", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await send(request, isCPA: true)
    }

    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// Monthly grant boundaries use UTC, shared by OpenAI and Claude grants.
    func grantPeriod(source: APISource, now: Date = Date()) throws -> (start: Date, end: Date, amount: Double) {
        guard let day = source.grantDay, (1...28).contains(day),
              let amount = source.grantAmount, amount.isFinite, amount > 0 else {
            throw QueryError.invalidGrant
        }
        let calendar = Self.utcCalendar
        var components = calendar.dateComponents([.year, .month], from: now)
        components.day = day
        guard var start = calendar.date(from: components) else { throw QueryError.invalidGrant }
        if start > now {
            guard let previous = calendar.date(byAdding: .month, value: -1, to: start) else {
                throw QueryError.invalidGrant
            }
            start = previous
        }
        guard let end = calendar.date(byAdding: .month, value: 1, to: start) else {
            throw QueryError.invalidGrant
        }
        return (start, end, amount)
    }

    private func grantBalance(source: APISource, secret: String,
                              cpaSources: [(source: CPASource, secret: String)], now: Date) async throws -> APIBalance {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        let (start, end, amount) = try grantPeriod(source: source, now: now)
        let midnight = Self.utcCalendar.startOfDay(for: now)
        let spent = start < midnight
            ? try await officialCost(kind: source.kind, start: start, end: midnight, secret: secret) : 0
        var result = APIBalance(balance: amount - spent, allowance: amount, expiresAt: end)
        if !source.cpaBilling.isEmpty, midnight < now,
           let cost = try? await cpaCost(cpaSources, refs: source.cpaBilling, start: midnight, end: now) {
            result.balance = amount - spent - cost
            if cost > 0 { result.cpaCost = cost }
        }
        return result
    }

    /// Both official reports use daily buckets and paginate with `next_page`.
    private func officialCost(kind: APIKind, start: Date, end: Date, secret: String) async throws -> Double {
        var spent = 0.0
        var page: String?
        var visitedPages: Set<String> = []
        repeat {
            let json = try await costReport(kind: kind, start: start, end: end, page: page, secret: secret)
            guard let buckets = json["data"] as? [[String: Any]] else { throw QueryError.invalidResponse }
            for bucket in buckets {
                for result in bucket["results"] as? [[String: Any]] ?? [] {
                    spent += cost(kind: kind, result)
                }
            }
            if json["has_more"] as? Bool == true {
                guard let next = string(json["next_page"]), visitedPages.insert(next).inserted else {
                    throw QueryError.invalidResponse
                }
                page = next
            } else {
                page = nil
            }
        } while page != nil
        guard spent.isFinite else { throw QueryError.invalidResponse }
        return spent
    }

    /// One page of the provider's cost report.
    /// - OpenAI: `GET /v1/organization/costs`, Bearer admin key.
    /// - Claude: `GET /v1/organizations/cost_report`, `x-api-key` admin key;
    ///   only finished days are reported, so today's spend shows up tomorrow.
    private func costReport(kind: APIKind, start: Date, end: Date, page: String?, secret: String) async throws -> [String: Any] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        if kind == .openAI {
            var items = [URLQueryItem(name: "start_time", value: String(Int(start.timeIntervalSince1970))),
                         URLQueryItem(name: "end_time", value: String(Int(end.timeIntervalSince1970))),
                         URLQueryItem(name: "bucket_width", value: "1d"),
                         URLQueryItem(name: "limit", value: "31")]
            if let page { items.append(URLQueryItem(name: "page", value: page)) }
            return try await get(try endpoint("https://api.openai.com", path: "/v1/organization/costs", items: items),
                                 secret: secret)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var items = [URLQueryItem(name: "starting_at", value: formatter.string(from: start)),
                     URLQueryItem(name: "ending_at", value: formatter.string(from: end)),
                     URLQueryItem(name: "bucket_width", value: "1d"),
                     URLQueryItem(name: "limit", value: "31")]
        if let page { items.append(URLQueryItem(name: "page", value: page)) }
        var request = URLRequest(url: try endpoint("https://api.anthropic.com", path: "/v1/organizations/cost_report",
                                                   items: items), timeoutInterval: 20)
        request.setValue(secret, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let json = try await send(request, isCPA: false)
        if let error = json["error"], !(error is NSNull) { throw QueryError.invalidResponse }
        return json
    }

    private static let billingEventsPath = "/v0/management/plugins/cpa-key-billing/events"

    func billingCredentials(source: CPASource, secret: String, from: String? = nil) async throws -> [CPABillingCredential] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        var items = [URLQueryItem(name: "limit", value: "1")]
        if let from { items.append(URLQueryItem(name: "from", value: from)) }
        let url = try endpoint(source.baseURL, path: Self.billingEventsPath, items: items)
        let options = try await get(url, secret: secret, isCPA: true)
        guard let credentials = dictionary(options["filter_options"])?["credential_options"] as? [[String: Any]] else {
            throw QueryError.invalidResponse
        }
        return credentials.compactMap { credential in
            guard let value = string(credential["value"]), let label = string(credential["label"]) else { return nil }
            return CPABillingCredential(value: value, label: label)
        }
    }

    private func cpaCost(_ sources: [(source: CPASource, secret: String)], refs: [CPABillingRef],
                         start: Date, end: Date) async throws -> Double {
        var groupedRefs = Dictionary(grouping: refs, by: \.cpa)
        let from = ISO8601DateFormatter().string(from: start)
        var failure: Error = QueryError.missingCPA
        var spent: Double?
        for (source, secret) in sources {
            guard let refs = groupedRefs.removeValue(forKey: source.id) else { continue }
            let ids: [String]
            do {
                let credentials = try await billingCredentials(source: source, secret: secret, from: from)
                var seen: Set<String> = []
                ids = credentials.filter { credential in
                    refs.contains { $0.matches(credential) } && seen.insert(credential.value).inserted
                }.map(\.value)
            } catch {
                failure = error
                continue
            }
            // The list only names credentials with events since `from`: none listed means nothing spent.
            if ids.isEmpty { spent = spent ?? 0 }
            for id in ids {
                do {
                    let cost = try await credentialCost(source: source, secret: secret, id: id,
                                                       from: from, start: start, end: end)
                    spent = (spent ?? 0) + cost
                } catch {
                    failure = error
                }
            }
        }
        guard let spent else { throw failure }
        guard spent.isFinite else { throw QueryError.invalidResponse }
        return spent
    }

    private func credentialCost(source: CPASource, secret: String, id: String,
                                from: String, start: Date, end: Date) async throws -> Double {
        func events(limit: Int, cursor: String? = nil) async throws -> (entries: [[String: Any]], total: Int, next: String?) {
            var items = [URLQueryItem(name: "limit", value: String(limit)), URLQueryItem(name: "credential", value: id),
                         URLQueryItem(name: "from", value: from)]
            if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
            let url = try endpoint(source.baseURL, path: Self.billingEventsPath, items: items)
            let json = try await get(url, secret: secret, isCPA: true)
            guard let entries = json["entries"] as? [[String: Any]], let total = json["total"] as? Int else {
                throw QueryError.invalidResponse
            }
            return (entries, total, string(json["next_cursor"]))
        }

        var limit = 1000
        var page = try await events(limit: limit)
        if page.entries.count < page.total, page.next == nil {
            limit = max(page.total, limit * 2)
            page = try await events(limit: limit)
        }
        var entries = page.entries
        var total = page.total
        var visitedCursors: Set<String> = []
        while entries.count < total, let cursor = page.next {
            visitedCursors.insert(cursor)
            page = try await events(limit: limit, cursor: cursor)
            guard !page.entries.isEmpty, page.next.map({ !visitedCursors.contains($0) }) ?? true else {
                throw QueryError.invalidResponse
            }
            entries += page.entries
            total = max(total, page.total)
        }
        // A single-page response (no cursor pagination) must account for every
        // entry. Once we've paged via cursors and reached the last page (no
        // more `next`), the server may have appended new events while we were
        // paging and bumped `total` past what we collected — that's not truncation.
        if !visitedCursors.isEmpty {
            guard page.next == nil else { throw QueryError.invalidResponse }
        } else {
            guard entries.count == total else { throw QueryError.invalidResponse }
        }

        var spent = 0.0
        for entry in entries {
            guard let failed = entry["failed"] as? Bool else { throw QueryError.invalidResponse }
            if failed { continue }
            guard let at = date(entry["at"]) else { throw QueryError.invalidResponse }
            if at >= start && at <= end {
                guard let amount = number(dictionary(entry["cost"])?["total"]) else { throw QueryError.invalidResponse }
                spent += amount
            }
        }
        guard spent.isFinite else { throw QueryError.invalidResponse }
        return spent
    }

    /// Dollars in one cost-report result. OpenAI gives `amount.value` in
    /// dollars; Claude gives `amount` as a decimal string in cents.
    private func cost(kind: APIKind, _ result: [String: Any]) -> Double {
        if kind == .openAI { return number((result["amount"] as? [String: Any])?["value"]) ?? 0 }
        return (number(result["amount"]) ?? 0) / 100
    }

    private func endpoint(_ base: String, path: String, items: [URLQueryItem] = []) throws -> URL {
        let base = CPAAddress.normalized(base)
        // Also guard older stored configurations that predate HTTPS-only save.
        guard CPAAddress.isValid(base), var parts = URLComponents(string: base) else {
            throw QueryError.invalidURL
        }
        parts.path = parts.path.split(separator: "/").map { "/" + $0 }.joined() + path
        parts.queryItems = items.isEmpty ? nil : items
        guard let url = parts.url else { throw QueryError.invalidURL }
        return url
    }

    private func get(_ url: URL, secret: String, isCPA: Bool = false) async throws -> [String: Any] {
        guard !secret.isEmpty else { throw QueryError.missingSecret }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        if isCPA { request.setValue("curl/8", forHTTPHeaderField: "User-Agent") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let json = try await send(request, isCPA: isCPA)
        if let error = json["error"], !(error is NSNull) { throw QueryError.invalidResponse }
        return json
    }

    private func formRequest(_ url: String, fields: [(String, String)]) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
        // Form decoders interpret a literal plus as a space.
        let encoded = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
        request.httpBody = Data(encoded.utf8)
        return request
    }

    /// The device flow reads the JSON error even on HTTP 400.
    private func postForm(_ request: URLRequest) async throws -> (Int, [String: Any]) {
        let (status, data) = try await responseData(request, isCPA: false, cancellable: true)
        return (status, try jsonObject(data))
    }

    private func send(_ request: URLRequest, isCPA: Bool,
                      delegate: (any URLSessionTaskDelegate)? = nil) async throws -> [String: Any] {
        let (status, data) = try await responseData(request, isCPA: isCPA, delegate: delegate)
        guard (200...299).contains(status) else { throw QueryError.http(status, isCPA) }
        return try jsonObject(data)
    }

    private func responseData(_ request: URLRequest, isCPA: Bool, cancellable: Bool = false,
                              delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Int, Data) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: delegate)
        } catch {
            if cancellable && Task.isCancelled { throw CancellationError() }
            throw QueryError.connection((error as? URLError)?.code == .timedOut, isCPA: isCPA)
        }
        guard let http = response as? HTTPURLResponse else { throw QueryError.invalidResponse }
        return (http.statusCode, data)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw QueryError.invalidResponse
        }
        return json
    }

    private func dictionary(_ value: Any?) -> [String: Any]? { value as? [String: Any] }

    /// "Used %" (0–100) as the remaining fraction the records keep.
    private func remaining(usedPercent: Double) -> Double { min(1, max(0, 1 - usedPercent / 100)) }

    /// A 0–1 fraction given as a number or as "42%".
    private func fraction(_ value: Any?) -> Double? {
        if let value = number(value) { return min(1, max(0, value)) }
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces), text.hasSuffix("%"),
              let percent = Double(text.dropLast()) else { return nil }
        return min(1, max(0, percent / 100))
    }

    /// Claims of an id token: an already-decoded object, or a JWT's payload.
    private func claims(_ value: Any?) -> [String: Any]? {
        if let value = value as? [String: Any] { return value }
        guard let parts = (value as? String)?.split(separator: "."), parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func number(_ value: Any?) -> Double? {
        let result: Double?
        if let value = value as? NSNumber {
            guard CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            result = value.doubleValue
        } else if let value = value as? String { result = Double(value) }
        else { result = nil }
        return result.flatMap { $0.isFinite ? $0 : nil }
    }

    private func string(_ value: Any?) -> String? {
        if let value = value as? String { return value.isEmpty ? nil : value }
        if let value = value as? NSNumber {
            guard CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value.stringValue
        }
        return nil
    }

    private func date(_ value: Any?) -> Date? {
        if let epoch = number(value) {
            return Date(timeIntervalSince1970: epoch > 1_000_000_000_000 ? epoch / 1000 : epoch)
        }
        guard let string = value as? String else { return nil }
        return Self.isoDate(string)
    }

    // MARK: - Exa local ledger and Parallel OAuth files

    static var exaSpendFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/search/exa-spend.jsonl")
    }

    static var parallelConfigDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/parallel")
    }

    static var parallelClientIDFile: URL {
        parallelConfigDirectory.appendingPathComponent("oauth-client-id")
    }

    static var parallelTokenFile: URL {
        parallelConfigDirectory.appendingPathComponent("oauth-token.json")
    }

    /// Parses Exa's JSONL spend ledger. A missing file counts as no spend;
    /// lines that don't parse are skipped.
    static func exaSpentEntries(at url: URL) -> [ExaSpendEntry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let rawDate = object["ts"] as? String,
                  let date = isoDate(rawDate),
                  let cost = (object["cost"] as? NSNumber)?.doubleValue, cost.isFinite else { return nil }
            return ExaSpendEntry(ts: date, cost: cost)
        }
    }

    /// Exa's remaining balances from the local ledger, per UTC calendar month.
    /// Each month starts with `monthlyGrant`; what exceeds it draws down the
    /// permanent balance. Only spend at or after `setAt` draws down permanent,
    /// while any current-month spend (even before `setAt`) reduces the grant.
    static func exaBalance(entries: [ExaSpendEntry], setAt: Date, permanent: Double,
                           monthlyGrant: Double, now: Date) -> ExaBalance {
        let calendar = utcCalendar
        let currentMonth = calendar.dateComponents([.year, .month], from: now)
        var monthlySpent = 0.0
        var permanentSpent = 0.0
        var monthSpent = 0.0
        var monthKey: DateComponents?
        for entry in entries.sorted(by: { $0.ts < $1.ts }) {
            let key = calendar.dateComponents([.year, .month], from: entry.ts)
            if key != monthKey {
                monthKey = key
                monthSpent = 0
            }
            let before = monthSpent
            monthSpent += entry.cost
            if key == currentMonth {
                monthlySpent += entry.cost
            }
            if entry.ts >= setAt {
                permanentSpent += max(0, monthSpent - monthlyGrant) - max(0, before - monthlyGrant)
            }
        }
        return ExaBalance(monthly: max(0, monthlyGrant - monthlySpent),
                          permanent: permanent - permanentSpent)
    }

    private static func isoDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    private static func parallelClientID() throws -> String {
        guard let value = try? String(contentsOf: parallelClientIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            throw QueryError.parallelMissingAuth
        }
        return value
    }

    private static func parallelAuth() throws -> (clientID: String, token: [String: Any]) {
        let clientID = try parallelClientID()
        guard let tokenData = try? Data(contentsOf: Self.parallelTokenFile),
              let token = (try? JSONSerialization.jsonObject(with: tokenData)) as? [String: Any] else {
            throw QueryError.parallelMissingAuth
        }
        return (clientID, token)
    }

    /// Atomically replaces the OAuth token file, keeping the old refresh token
    /// when the refresh response omitted it.
    private static func writeParallelToken(_ refreshed: [String: Any], keepingRefreshFrom token: [String: Any]) throws {
        var updated = refreshed
        if updated["refresh_token"] == nil, let existing = token["refresh_token"] {
            updated["refresh_token"] = existing
        }
        let data = try JSONSerialization.data(withJSONObject: updated)
        let url = Self.parallelTokenFile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".oauth-token-\(UUID().uuidString).tmp")
        try data.write(to: temporary, options: .atomic)
        if rename(temporary.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(.EIO)
        }
    }

    /// True for failures of the CPA itself (wrong management key, no
    /// api-call support, unreachable): no point asking it about the rest of
    /// its accounts — and repeated wrong keys get the management API banned.
    static func isCPAFailure(_ error: Error) -> Bool {
        switch error as? QueryError {
        case .unsupported, .missingSecret, .invalidURL, .connection(_, true): return true
        case .http(let status, let isCPA): return isCPA && [401, 403, 404].contains(status)
        default: return false
        }
    }

    private enum QueryError: LocalizedError {
        case invalidURL
        case missingSecret
        case invalidGrant
        case invalidBalance
        case missingCPA
        case missingCPABilling
        case invalidResponse
        case connection(Bool, isCPA: Bool)
        case http(Int, Bool)
        /// The CPA has no api-call endpoint.
        case unsupported
        /// The provider answered the forwarded request with this status.
        case upstream(Int)
        case missingProject
        case unsupportedKind
        case opencodeInvalidKey
        case opencodeNoEntitlement
        case deeprelayInvalidKey
        case deeprelayNoSubscription
        case parallelMissingAuth
        case parallelAuthExpired
        case parallelAccessDenied
        case parallelAuthTimeout

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "地址须为有效的 https:// 地址。"
            case .missingSecret: return "尚未填写密钥。"
            case .invalidGrant: return "请填写每月发放日（1–28）和大于 0 的每期金额。"
            case .invalidBalance: return "请填写有效的美元余额。"
            case .missingCPA: return "没有可用的 CPA 管理密钥。"
            case .missingCPABilling: return "请在「设置 → API」里选择 CPA 上游"
            case .invalidResponse: return "服务返回的数据格式不正确。"
            case .connection(let timeout, _): return timeout ? "连不上（请求超时）" : "连不上"
            case .http(let status, let isCPA):
                if status == 401 || status == 403 { return isCPA ? "管理密钥不对或访问被拒绝" : "密钥不对或权限不足" }
                if status == 429 { return "查询过于频繁，请稍后再试。" }
                return "请求失败（HTTP \(status)）"
            case .unsupported: return "这个 CPA 不支持转发查询（404）"
            case .upstream(let status):
                if status == 0 { return "CPA 没能连上官方接口" }
                if status == 401 || status == 403 { return "这个号的登录失效或无权查询（官方返回 \(status)）" }
                if status == 429 { return "官方限流（429），过几分钟再查" }
                return "官方返回 HTTP \(status)"
            case .missingProject: return "账号文件里没有 project_id，查不了额度"
            case .unsupportedKind: return "暂不支持查询这类账号的额度"
            case .opencodeInvalidKey: return "密钥无效"
            case .opencodeNoEntitlement: return "没有 Go 订阅，或密钥不在覆盖范围"
            case .deeprelayInvalidKey: return "密钥无效"
            case .deeprelayNoSubscription: return "没有 deeprelay 订阅"
            case .parallelMissingAuth: return "未授权，到「设置 → API」里授权"
            case .parallelAuthExpired: return "授权失效，到「设置 → API」里重新授权"
            case .parallelAccessDenied: return "已拒绝授权"
            case .parallelAuthTimeout: return "授权超时，请重试"
            }
        }
    }
}
