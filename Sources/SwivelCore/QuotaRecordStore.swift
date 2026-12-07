import Foundation
import Combine

/// One account's (or one API balance's) last query, as kept on disk.
///
/// Only quota numbers, reset times, plan names and query times live here —
/// never a key, cookie or token.
struct QuotaRecord: Codable, Equatable {
    /// Last query attempt, successful or not. Subscription accounts use
    /// this for the three-minute rule; API balances have no cooldown.
    var attemptedAt: Date?
    /// When the data below was fetched (last successful query).
    var fetchedAt: Date?
    /// Why the last attempt failed; nil after a success.
    var error: String?

    // Subscription quota (Claude/CPA accounts and API subscriptions).
    var plan: String?
    var groups: [CPAQuotaGroup]?
    var overageActive: Bool?
    /// Codex: rate-limit resets the account can still redeem.
    var resetCredits: Int?
    /// Forwarder or Quick session cooldowns, or rate-limited OpenCode Go windows.
    var cooldowns: [CPACooldown]?

    // API balances.
    var balance: Double?
    var allowance: Double?
    var expiresAt: Date?
    var permanentBalance: Double?
    var cpaTodayCost: Double?
    var cpaCost: Double?
    /// OpenCode Go or DeepRelay subscription windows, shown as progress bars.
    var subscriptionWindows: [CPAQuotaBucket]?

    mutating func acceptQuota(_ data: CPAQuotaData) {
        fetchedAt = Date()
        error = nil
        plan = data.plan ?? plan
        groups = data.groups
        resetCredits = data.resetCredits
    }
}

enum CPAAccountSourceKind {
    case cpa, quick

    func prefix(_ id: String) -> String {
        self == .cpa ? QuotaRecordStore.cpaPrefix(id) : QuotaRecordStore.quickKey(id) + "/"
    }
}

/// One CPA or Quick source's last successful account list.
struct CPAAccountList: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var id: String
        var kind: String
        var email: String
    }
    var attemptedAt: Date?
    var error: String?
    var accounts: [Entry]?
    /// A source-wide management failure suppresses both list and quota calls.
    /// Separate from account-list freshness and each account's retry clock.
    var failedAt: Date?
    /// Local preferences, keyed by the source's stable ID.
    /// Optional for compatibility with records written before these existed.
    var accountOrder: [String]?
    var usageDisabled: [String]?

    var orderedAccounts: [Entry] {
        let entries = accounts ?? []
        let ranks = Dictionary((accountOrder ?? []).enumerated().map { ($0.element, $0.offset) },
                               uniquingKeysWith: { first, _ in first })
        return entries.sorted { (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max) }
    }

    func isUsageEnabled(_ id: String) -> Bool {
        !(usageDisabled?.contains(id) ?? false)
    }

    var hasOnlyDisabledAccounts: Bool {
        guard let accounts, !accounts.isEmpty else { return false }
        return accounts.allSatisfy { !isUsageEnabled($0.id) }
    }

    mutating func moveAccount(_ id: String, delta: Int) {
        guard let accounts else { return }
        var updated = self
        updated.acceptAccounts(accounts)
        var order = updated.accountOrder ?? []
        guard let from = order.firstIndex(of: id), delta == -1 || delta == 1,
              order.indices.contains(from + delta) else { return }
        order.swapAt(from, from + delta)
        updated.accountOrder = order
        self = updated
    }

    mutating func toggleUsage(_ id: String) {
        guard accounts?.contains(where: { $0.id == id }) == true else { return }
        var disabled = usageDisabled ?? []
        if isUsageEnabled(id) { disabled.append(id) }
        else { disabled.removeAll { $0 == id } }
        usageDisabled = disabled
    }

    /// Retain local ordering, append new accounts, and forget removed ones.
    mutating func acceptAccounts(_ entries: [Entry]) {
        let orderedIDs = entries.map(\.id)
        let ids = Set(orderedIDs)
        var seen: Set<String> = []
        accountOrder = ((accountOrder ?? accounts?.map(\.id) ?? []) + orderedIDs)
            .filter { ids.contains($0) && seen.insert($0).inserted }
        usageDisabled = usageDisabled?.filter { ids.contains($0) }
        accounts = entries
    }
}

struct QuotaRecordFile: Codable, Equatable {
    var version = 1
    var records: [String: QuotaRecord] = [:]
    var cpaLists: [String: CPAAccountList] = [:]
    var quickLists: [String: CPAAccountList]?
    /// Completion UUIDs; optional for pre-CLI files.
    var sweeps: [String: String]?
    /// Local API service order; nil preserves the configuration's legacy order.
    var apiServiceOrder: [String]?

    subscript(kind: CPAAccountSourceKind, id: String) -> CPAAccountList? {
        get {
            switch kind {
            case .cpa: return cpaLists[id]
            case .quick: return quickLists?[id]
            }
        }
        set {
            switch kind {
            case .cpa: cpaLists[id] = newValue
            case .quick:
                if quickLists == nil { quickLists = [:] }
                quickLists?[id] = newValue
            }
        }
    }

    mutating func updateQuickList(_ id: String, _ change: (inout CPAAccountList) -> Void) {
        var list = self[.quick, id] ?? CPAAccountList()
        change(&list)
        self[.quick, id] = list
    }

    @discardableResult
    mutating func acceptAccounts(_ entries: [CPAAccountList.Entry], kind: CPAAccountSourceKind, id: String) -> CPAAccountList {
        var list = self[kind, id] ?? CPAAccountList()
        list.acceptAccounts(entries)
        list.error = nil
        if kind == .cpa { list.failedAt = nil }
        self[kind, id] = list
        let prefix = kind.prefix(id)
        let keep = Set(entries.map { prefix + $0.id })
        records = records.filter { !$0.key.hasPrefix(prefix) || keep.contains($0.key) }
        return list
    }

    func orderedAPIServiceKinds(in sources: [APISource]) -> [APIKind] {
        let available = Set(sources.map(\.kind)).subtracting([.opencode, .deeprelay])
        var seen: Set<APIKind> = []
        return ((apiServiceOrder ?? []).compactMap(APIKind.init(rawValue:)) + sources.map(\.kind))
            .filter { available.contains($0) && seen.insert($0).inserted }
    }

    mutating func reconcileAPIServiceOrder(in sources: [APISource]) {
        guard apiServiceOrder != nil else { return }
        apiServiceOrder = orderedAPIServiceKinds(in: sources).map(\.rawValue)
    }

    mutating func moveAPIService(_ kind: APIKind, delta: Int, in sources: [APISource]) {
        var order = orderedAPIServiceKinds(in: sources)
        guard delta == -1 || delta == 1, let from = order.firstIndex(of: kind),
              order.indices.contains(from + delta) else { return }
        order.swapAt(from, from + delta)
        apiServiceOrder = order.map(\.rawValue)
    }

    mutating func completeSweep(_ kind: QuotaSweep) {
        if sweeps == nil { sweeps = [:] }
        sweeps?[kind.rawValue] = UUID().uuidString
    }
}

enum QuotaSweep: String, Hashable {
    case cpa, api, local
}

/// Tracks whole tasks, rather than row spinners (which clear before results
/// are saved). A notification joins existing work of the same kind.
struct QuotaSweepTracker {
    private var active: [UUID: QuotaSweep] = [:]
    private var requested: Set<QuotaSweep> = []

    mutating func request(_ kind: QuotaSweep) -> Bool {
        requested.insert(kind)
        return !active.values.contains(kind)
    }

    mutating func begin(_ id: UUID, kind: QuotaSweep) { active[id] = kind }
    mutating func finish(_ id: UUID) { active[id] = nil }

    mutating func takeCompleted() -> Set<QuotaSweep> {
        let completed = requested.filter { !active.values.contains($0) }
        requested.subtract(completed)
        return completed
    }
}

/// Shared on-disk quota records. Mutations run on the main thread.
final class QuotaRecordStore: ObservableObject {
    static let shared = QuotaRecordStore()

    /// An account queried less than this long ago is not queried again.
    static let minimumInterval: TimeInterval = 180

    static func claudeKey(_ profile: String) -> String { "claude/" + profile }
    static func cpaPrefix(_ sourceID: String) -> String { "cpa/" + sourceID + "/" }
    static func cpaKey(_ sourceID: String, _ accountID: String) -> String { cpaPrefix(sourceID) + accountID }
    static func quickKey(_ sourceID: String) -> String { "quick/" + sourceID }
    static func localKey(_ id: String) -> String { "local/" + id }
    static func apiKey(_ sourceID: String) -> String { "api/" + sourceID }

    @Published private(set) var file = QuotaRecordFile()
    private let url: URL

    init(url: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Swivel/quota-records.json")) {
        self.url = url
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url),
           let stored = try? decoder.decode(QuotaRecordFile.self, from: data) {
            file = stored
        }
    }

    func record(_ key: String) -> QuotaRecord? { file.records[key] }

    func account(_ key: String, id: String, kind: String, label: String) -> CPAAccountQuota {
        let record = record(key)
        return CPAAccountQuota(id: id, kind: kind, email: label, plan: record?.plan,
                               groups: record?.groups ?? [], error: record?.error, fetchedAt: record?.fetchedAt,
                               cooldowns: record?.cooldowns ?? [])
    }

    /// True when the account may be queried: never tried, or last tried at
    /// least three minutes ago.
    func isDue(_ key: String, now: Date = Date()) -> Bool {
        Self.isDue(since: file.records[key]?.attemptedAt, now: now)
    }

    static func isDue(since attempt: Date?, now: Date = Date()) -> Bool {
        guard let attempt else { return true }
        return now.timeIntervalSince(attempt) >= minimumInterval
    }

    /// Start the three-minute clock for accounts about to be queried.
    func markAttempt(_ keys: [String]) {
        let date = Date()
        mutate { file in
            for key in keys { file.records[key, default: QuotaRecord()].attemptedAt = date }
        }
    }

    func update(_ key: String, _ change: (inout QuotaRecord) -> Void) {
        mutate { change(&$0.records[key, default: QuotaRecord()]) }
    }

    func remove(_ key: String) {
        mutate { $0.records[key] = nil }
    }

    /// All changes go through here: one publish and one save per change.
    func mutate(_ change: (inout QuotaRecordFile) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        var updated = file
        change(&updated)
        guard updated != file else { return }
        file = updated
        save()
    }

    /// Owner-only file, replaced atomically. Best-effort.
    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(file) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".quota-records-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: data,
                            attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temporary.path, url.path) != 0 {
            try? fm.removeItem(at: temporary)
        }
    }

    /// "HH:mm" in the system time zone — the query time shown on rows and headers.
    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    static func clock(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }
}
