import Foundation
import CommonCrypto
import CoreFoundation
import os.log

/// Live rate-limit utilization for one account, fetched from claude.ai.
///
/// Queried only by an explicit refresh or a `claude-usage` notification;
/// the per-account usage setting and refresh interval are enforced by the
/// view model.
///
/// Mechanism (the same data the claude.ai web app shows on its usage page):
///   1. Read the account's `sessionKey` + `lastActiveOrg` cookies from the
///      profile's Chromium cookie store.
///   2. Decrypt them with the device-local "Claude Safe Storage" key (the
///      same key Swivel already reads to swap cookies on a switch).
///   3. `GET /api/organizations/<org>/usage` with that cookie.
///
/// Read-only, the user's own session, the user's own account — the network
/// equivalent of opening claude.ai in a browser. Nothing is written, and the
/// decrypted cookie never leaves the process except as the `Cookie` header on
/// that one request to claude.ai.
struct LiveUsage {
    struct Window {
        let utilization: Double    // 0.0–1.0
        let resetsAt: Date?
    }
    let fiveHour: Window?
    let sevenDay: Window?
    let sevenDayFable: Window?
    /// True when the account has paid overage / extra usage active.
    let overageActive: Bool
    let fetchedAt: Date
}

enum LiveUsageError: LocalizedError, Equatable {
    case missingSafeStorageKey
    case cookieStoreMissing
    case sessionUnavailable
    case organizationUnavailable
    case connection
    case timedOut
    case http(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingSafeStorageKey: return "读不到 Claude 登录密钥"
        case .cookieStoreMissing: return "没有 Claude 登录 Cookie"
        case .sessionUnavailable: return "读不到登录会话，可能需要重新登录"
        case .organizationUnavailable: return "没有可查询的 Claude 组织"
        case .connection: return "连不上"
        case .timedOut: return "连不上（请求超时）"
        case .http(let status):
            if status == 401 || status == 403 { return "这个号的登录失效或无权查询" }
            if status == 429 { return "查询过于频繁，请稍后再试。" }
            return "请求失败（HTTP \(status)）"
        case .invalidResponse: return "服务返回的数据格式不正确。"
        }
    }
}

/// Stateless: every call queries. Whether an account is due (the
/// three-minute rule) and its last result live in `QuotaRecordStore`.
final class LiveUsageClient {
    private let session: URLSession
    private let requestTimeout: TimeInterval
    private let waitTimeout: TimeInterval

    /// Injectable protocol classes allow isolated, offline networking tests.
    init(protocolClasses: [AnyClass]? = nil,
         requestTimeout: TimeInterval = 15, waitTimeout: TimeInterval = 20) {
        self.session = URLSession(configuration: Self.sessionConfiguration(protocolClasses: protocolClasses))
        self.requestTimeout = requestTimeout
        self.waitTimeout = waitTimeout
    }

    static func sessionConfiguration(protocolClasses: [AnyClass]? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses = protocolClasses { configuration.protocolClasses = protocolClasses }
        return configuration
    }

    deinit { session.invalidateAndCancel() }

    /// Blocking — call off the main thread. Failures retain their reason;
    /// callers keep the last successful quota instead of replacing it.
    func fetch(claudeDir: URL, safeStorageKey: String) -> Result<LiveUsage, LiveUsageError> {
        let cookiesPath = claudeDir.appendingPathComponent("Cookies").path
        guard FileManager.default.fileExists(atPath: cookiesPath) else { return .failure(.cookieStoreMissing) }
        let cookies = decryptCookies(named: ["sessionKey", "lastActiveOrg"], cookiesPath: cookiesPath, key: safeStorageKey)
        guard let session = cookies["sessionKey"],
              !session.isEmpty else { return .failure(.sessionUnavailable) }

        return resolveOrg(lastActiveOrg: cookies["lastActiveOrg"], sessionCookie: session).flatMap { org in
            getJSON("https://claude.ai/api/organizations/\(org)/usage", sessionCookie: session).flatMap { object in
                guard let json = object as? [String: Any] else { return .failure(.invalidResponse) }
                return parseUsageResponse(json)
            }
        }
    }

    /// `extra_usage` ships inside the usage payload — no extra request.
    /// True only when overage is actively being drawn *right now*.
    ///
    /// Two fields have already proven misleading here:
    ///   - `is_enabled` means overage is merely *available* on the plan, not
    ///     in use. Keying on it lit the chip for every enabled account.
    ///   - `used_credits` appears to be cumulative, so any historical overage
    ///     would pin the chip on permanently.
    /// Current utilization of the extra-usage bucket is the only field that
    /// tracks "kicking in", so it's the sole signal.
    private func overageActive(_ any: Any?) -> Bool {
        guard let d = any as? [String: Any] else { return false }
        guard let u = numeric(d["utilization"]) else { return false }
        return u > 0
    }

    /// Coerce a JSON number (Double or Int; `NSNull`/missing → nil).
    private func numeric(_ any: Any?) -> Double? {
        guard let n = any as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    // MARK: - Response parsing

    /// Reject error payloads and unknown envelopes; unreadable fields stay empty.
    func parseUsageResponse(_ json: [String: Any]) -> Result<LiveUsage, LiveUsageError> {
        guard json["error"] == nil,
              json.keys.contains(where: {
                  $0 == "five_hour" || $0 == "seven_day" || $0.hasPrefix("seven_day_")
                      || $0 == "limits" || $0 == "extra_usage"
              }) else { return .failure(.invalidResponse) }
        return .success(LiveUsage(
            fiveHour: window(json["five_hour"]), sevenDay: window(json["seven_day"]),
            sevenDayFable: selectFable(json), overageActive: overageActive(json["extra_usage"]),
            fetchedAt: Date()))
    }

    /// Older response shapes that carried the weekly Fable cap as a window.
    private static let legacyFableKeys = ["seven_day_overage_included", "seven_day_fable"]

    /// The `limits` entry for the weekly Fable cap:
    ///   {"kind": "weekly_scoped", "percent": 30, "resets_at": "…",
    ///    "scope": {"model": {"display_name": "Fable"}}}
    private func isFableLimit(_ item: [String: Any]) -> Bool {
        guard (item["kind"] as? String) == "weekly_scoped" else { return false }
        let model = (item["scope"] as? [String: Any])?["model"] as? [String: Any]
        return (model?["display_name"] as? String)?.lowercased().contains("fable") == true
    }

    private func selectFable(_ json: [String: Any]) -> LiveUsage.Window? {
        if let limits = json["limits"] as? [Any] {
            for case let item as [String: Any] in limits where isFableLimit(item) {
                let percent = item["percent"]
                if let pct = numeric(percent) {
                    let reset = (item["resets_at"] as? String).flatMap { parseISO($0) }
                    return LiveUsage.Window(utilization: max(0, min(1, pct / 100)), resetsAt: reset)
                }
            }
        }
        for key in Self.legacyFableKeys {
            guard let value = json[key], !(value is NSNull) else { continue }
            if let found = window(value) { return found }
        }
        return nil
    }

    private func window(_ any: Any?) -> LiveUsage.Window? {
        guard let dict = any as? [String: Any] else { return nil }
        // The endpoint reports utilization as a PERCENTAGE (0–100), e.g.
        // 48.0 for 48%. Store it as a 0–1 fraction for the gauges.
        guard let rawUtil = numeric(dict["utilization"]) else { return nil }
        var reset: Date?
        if let s = dict["resets_at"] as? String { reset = parseISO(s) }
        return LiveUsage.Window(utilization: max(0, min(1, rawUtil / 100)), resetsAt: reset)
    }

    private let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain = ISO8601DateFormatter()
    private func parseISO(_ s: String) -> Date? {
        isoFractional.date(from: s) ?? isoPlain.date(from: s)
    }

    // MARK: - Org resolution

    /// The usage endpoint is org-scoped. Prefer the cheap `lastActiveOrg`
    /// cookie; fall back to the org list if it's absent.
    private func resolveOrg(lastActiveOrg: String?, sessionCookie: String) -> Result<String, LiveUsageError> {
        if let last = lastActiveOrg,
           !last.isEmpty {
            let decoded = last.removingPercentEncoding ?? last
            if let uuid = firstUUID(in: decoded) { return .success(uuid) }
        }
        return getJSON("https://claude.ai/api/organizations", sessionCookie: sessionCookie).flatMap { object in
            guard let organizations = object as? [[String: Any]] else { return .failure(.invalidResponse) }
            guard let uuid = organizations.compactMap({ $0["uuid"] as? String }).first(where: { !$0.isEmpty }) else {
                return .failure(.organizationUnavailable)
            }
            return .success(uuid)
        }
    }

    private func firstUUID(in s: String) -> String? {
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        guard let r = s.range(of: pattern, options: .regularExpression) else {
            // No dashes? Accept a bare 32-hex too, unlikely but cheap.
            return s.range(of: "[0-9a-fA-F]{32}", options: .regularExpression).map { String(s[$0]) }
        }
        return String(s[r])
    }

    // MARK: - Networking

    /// A single delivery slot shared by the blocking waiter and callback.
    /// The first result wins, including timeout; late callbacks cannot change it.
    private final class JSONDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<Any, LiveUsageError>?

        func finish(_ candidate: Result<Any, LiveUsageError>) {
            lock.lock()
            defer { lock.unlock() }
            if result == nil { result = candidate }
        }

        func take() -> Result<Any, LiveUsageError> {
            lock.lock()
            defer { lock.unlock() }
            return result ?? .failure(.invalidResponse)
        }
    }

    func getJSON(_ urlStr: String, sessionCookie: String) -> Result<Any, LiveUsageError> {
        guard let url = URL(string: urlStr) else { return .failure(.invalidResponse) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("sessionKey=\(sessionCookie)", forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        let delivery = JSONDelivery()
        let sema = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { data, response, error in
            defer { sema.signal() }
            if let error = error {
                delivery.finish(.failure((error as? URLError)?.code == .timedOut ? .timedOut : .connection))
            } else if let http = response as? HTTPURLResponse {
                if http.statusCode != 200 {
                    delivery.finish(.failure(.http(http.statusCode)))
                } else if let data = data, let object = try? JSONSerialization.jsonObject(with: data) {
                    delivery.finish(.success(object))
                } else {
                    delivery.finish(.failure(.invalidResponse))
                }
            } else {
                delivery.finish(.failure(.invalidResponse))
            }
        }
        task.resume()
        if sema.wait(timeout: .now() + waitTimeout) == .timedOut {
            delivery.finish(.failure(.timedOut))
            task.cancel()
        }
        return delivery.take()
    }

    // MARK: - Cookie decryption (Chromium v10, macOS scheme)

    /// Decrypt the requested cookies from one snapshot, omitting missing or unreadable values.
    private func decryptCookies(named names: [String], cookiesPath: String, key: String) -> [String: String] {
        guard !names.isEmpty else { return [:] }
        // Copy out so we never lock the live DB Claude may be using.
        let fm = FileManager.default
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("swivel-cookie-\(UUID().uuidString)", isDirectory: true)
        // Removing the private directory also removes any sidecars SQLite
        // creates while reading the copied database.
        defer { try? fm.removeItem(at: directory) }
        let tmp = directory.appendingPathComponent("Cookies").path
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            for suffix in ["", "-wal", "-shm"] {
                let source = cookiesPath + suffix
                guard suffix.isEmpty || fm.fileExists(atPath: source) else { continue }
                try fm.copyItem(atPath: source, toPath: tmp + suffix)
                // Include WAL data that Claude has not checkpointed yet,
                // keeping every copied file owner-only.
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp + suffix)
            }
        } catch {
            return [:]
        }

        let quotedNames = names.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }
        // Keep one row per name, as with the previous individual LIMIT 1 queries.
        let query = """
            SELECT name, hex(encrypted_value) FROM (
                SELECT name, encrypted_value, row_number() OVER (PARTITION BY name) AS cookie_row
                FROM cookies WHERE host_key LIKE '%claude.ai%' AND name IN (\(quotedNames.joined(separator: ", ")))
            ) WHERE cookie_row = 1;
            """
        guard let rows = sqliteOutput(db: tmp, query: query), !rows.isEmpty else { return [:] }
        let derived = pbkdf2(password: key)
        var cookies: [String: String] = [:]
        for row in rows.split(whereSeparator: \.isNewline) {
            let fields = row.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { continue }
            let blob = dataFromHex(String(fields[1]))
            guard blob.count > 3, let raw = aesCBCDecrypt(Data(blob.dropFirst(3)), key: derived) else { continue }
            // Newer Chromium prepends a 32-byte SHA256(domain); the value is the
            // printable tail. Try whole first, then drop the prefix.
            cookies[String(fields[0])] = printableUTF8(raw)
                ?? (raw.count > 32 ? printableUTF8(Data(raw.dropFirst(32))) : nil)
        }
        return cookies
    }

    private func printableUTF8(_ d: Data) -> String? {
        guard let s = String(data: d, encoding: .utf8), !s.isEmpty,
              s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7f }) else { return nil }
        return s
    }

    private func dataFromHex(_ s: String) -> Data {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex {
            let n = s.index(i, offsetBy: 2)
            if n <= s.endIndex, let b = UInt8(s[i..<n], radix: 16) { d.append(b) }
            i = n
        }
        return d
    }

    private func pbkdf2(password: String) -> Data {
        var key = Data(count: 16)
        let salt = Array("saltysalt".utf8)
        _ = key.withUnsafeMutableBytes { kb in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                1003, kb.bindMemory(to: UInt8.self).baseAddress, 16
            )
        }
        return key
    }

    private func aesCBCDecrypt(_ ct: Data, key: Data) -> Data? {
        let iv = Data(repeating: 0x20, count: 16)
        let outLen = ct.count + kCCBlockSizeAES128
        var out = Data(count: outLen)
        var moved = 0
        let status = out.withUnsafeMutableBytes { o in
            ct.withUnsafeBytes { c in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                CCCrypt(
                    CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    k.baseAddress, 16, v.baseAddress,
                    c.baseAddress, ct.count,
                    o.baseAddress, outLen, &moved
                )
            }}}
        }
        guard status == kCCSuccess else { return nil }
        out.removeSubrange(moved..<out.count)
        return out
    }

    private func sqliteOutput(db: String, query: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = ["-batch", "-list", "-separator", "|", db, query]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: output, encoding: .utf8)
    }
}
