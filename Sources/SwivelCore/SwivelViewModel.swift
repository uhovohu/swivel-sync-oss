import AppKit
import Combine

/// Everything a row in the popover needs to render one account.
/// Snapshot value type — rebuilt wholesale on every refresh rather than
/// mutated, so SwiftUI diffing stays trivial.
struct AccountDisplay: Identifiable {
    let name: String
    let colorHex: String?
    let isActive: Bool
    var hidden = false
    /// This account's last live usage (claude.ai), from its stored record.
    /// nil when the account has never been queried successfully.
    var liveUsage: LiveUsage?
    /// Last failed live query; old successful numbers remain visible.
    var usageError: String?
    /// Swivel Sync: usage queries turned off for this account.
    let usageOff: Bool
    /// A live query for this account is in flight.
    var isQuerying: Bool

    var id: String { name }
}

/// Intents flowing from the SwiftUI popover back to AppDelegate's
/// existing handlers (NSAlert dialogs, SwitchCoordinator…).
/// Closures rather than a protocol so AppDelegate can bundle private
/// methods without widening its API, and so every closure can uniformly
/// close the popover before presenting a modal.
struct UIActions {
    var switchTo: (String) -> Void = { _ in }
    /// Query one account's live usage; true if a query really started.
    var refreshUsage: (String) -> Bool = { _ in false }
    var addAccount: () -> Void = {}
    var updateCurrent: () -> Void = {}
    var rename: (String) -> Void = { _ in }
    var move: (_ profile: String, _ offset: Int) -> Void = { _, _ in }
    var toggleUsage: (String) -> Void = { _ in }
    var delete: (String) -> Void = { _ in }
    var setColor: (_ profile: String, _ hex: String?) -> Void = { _, _ in }
    var openStatusPage: () -> Void = {}
    var about: () -> Void = {}
    var help: () -> Void = {}
    var quit: () -> Void = {}
    // Swivel Sync
    var syncNow: () -> Void = {}
    var syncPreview: () -> Void = {}
    var syncSettings: () -> Void = {}
    var settings: () -> Void = {}
    // Gateways
    var switchToGateway: (String) -> Void = { _ in }
    var addGateway: () -> Void = {}
    var renameGateway: (String) -> Void = { _ in }
    var moveGateway: (_ id: String, _ offset: Int) -> Void = { _, _ in }
    var setGatewayColor: (_ id: String, _ hex: String?) -> Void = { _, _ in }
    var deleteGateway: (String) -> Void = { _ in }
}

final class SwivelViewModel: ObservableObject {
    @Published private(set) var accounts: [AccountDisplay] = []
    @Published private(set) var activeName: String?
    @Published private(set) var serviceStatus: ClaudeStatusSnapshot?
    @Published private(set) var gateways: [Gateway] = []
    @Published private(set) var activeGatewayID: String?
    /// Per gateway id, its models' 1d/7d tokens (local usage ledgers).
    @Published private(set) var gatewayUsage: [String: [GatewayModelUsage]] = [:]
    private var scanningGatewayUsage = false
    private let manager: ProfileManager
    private let statusChecker: ClaudeStatusChecker
    private let usageService: UsageServing

    private let records: QuotaRecordStore
    private let usageExportURL: URL
    private var sweep: String?
    private var sweepRequested = false
    private var exportNeeded = true
    private var switching = false

    /// Accounts with a live query in flight.
    private var querying: Set<String> = []
    /// The subset started by a whole-page query (button, notification, …).
    @Published private var batchQuerying: Set<String> = []
    /// True while a whole-page live query is running; spins the page's
    /// refresh icon.
    var isQueryingUsage: Bool { !batchQuerying.isEmpty }

    init(manager: ProfileManager, statusChecker: ClaudeStatusChecker,
         records: QuotaRecordStore = .shared, usageService: UsageServing = UsageService(),
         usageExportURL: URL = SwivelViewModel.defaultUsageExportURL) {
        self.manager = manager
        self.statusChecker = statusChecker
        self.records = records
        self.usageService = usageService
        self.usageExportURL = usageExportURL
        if let data = try? Data(contentsOf: usageExportURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            sweep = obj["sweep"] as? String
        }
    }

    /// The oldest query time among the accounts shown (the header's time).
    /// Accounts never queried, and accounts with queries turned off, don't count.
    var oldestQueryTime: Date? {
        visibleAccounts.filter { !$0.usageOff }.compactMap { $0.liveUsage?.fetchedAt }.min()
    }

    var visibleAccounts: [AccountDisplay] { accounts.filter { !$0.hidden || $0.isActive } }

    func togglePreference(_ name: String, visibility: Bool) {
        do {
            if visibility { try manager.toggleHidden(for: name) }
            else { try manager.toggleUsage(for: name) }
            refresh()
        } catch {
            Dialogs.alert("保存设置失败", style: .warning, detail: error.localizedDescription)
        }
    }

    /// Rebuild the published snapshot from profile metadata and stored records.
    /// Never touches the network.
    func updateServiceStatus(_ status: ClaudeStatusSnapshot) {
        serviceStatus = status
    }

    @discardableResult
    func refresh() -> ProfileManager.MenuState {
        let state = manager.menuState()
        refresh(state)
        return state
    }

    private func refresh(_ state: ProfileManager.MenuState) {
        dispatchPrecondition(condition: .onQueue(.main))

        activeName = state.active
        serviceStatus = statusChecker.latest

        gateways = state.gateways
        activeGatewayID = state.activeGateway
        refreshGatewayUsage()

        let rows = state.profiles.map { name in
            // In gateway mode the ✓ belongs to the gateway.
            let record = records.record(QuotaRecordStore.claudeKey(name))
            return AccountDisplay(
                name: name,
                colorHex: state.colors[name],
                isActive: name == activeName && activeGatewayID == nil,
                hidden: state.hidden.contains(name),
                liveUsage: recordedLive(record),
                usageError: record?.error,
                usageOff: state.disabled.contains(name),
                isQuerying: querying.contains(name)
            )
        }

        if !accounts.elementsEqual(rows, by: Self.sameExport) { exportNeeded = true }
        accounts = rows
        exportUsage()
    }

    private static func sameExport(_ lhs: AccountDisplay, _ rhs: AccountDisplay) -> Bool {
        lhs.name == rhs.name && lhs.isActive == rhs.isActive && lhs.usageOff == rhs.usageOff
            && lhs.liveUsage == rhs.liveUsage && lhs.usageError == rhs.usageError
    }

    /// Recount gateway tokens off the main thread. Local files only.
    private func refreshGatewayUsage() {
        guard !gateways.isEmpty, !scanningGatewayUsage else { return }
        scanningGatewayUsage = true
        let sessions = manager.support.appendingPathComponent("Claude-3p/local-agent-mode-sessions")
        let history = manager.gatewayHistory()
        // Changed outside Swivel since its last switch: that stretch is no one's.
        let lastGateway = history.last?.gateway.flatMap { id in gateways.first { $0.id == id } }
        let tampered = lastGateway.map { !DesktopGatewayConfig.isLive(baseURL: $0.baseURL, support: manager.support) } ?? false
        let untrustedSince = tampered ? history.last?.at : nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let usage = GatewayUsageScanner.usage(sessions: sessions, history: history, untrustedSince: untrustedSince)
            DispatchQueue.main.async {
                guard let self else { return }
                self.scanningGatewayUsage = false
                if self.gatewayUsage != usage { self.gatewayUsage = usage }
            }
        }
    }

    /// Query live usage: every account, or just `name`. An account queried
    /// (successfully or not) less than three minutes ago is skipped and keeps
    /// showing its record. Returns true if any query actually started.
    @discardableResult
    func queryUsage(only name: String? = nil) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if name == nil {
            sweepRequested = true
            batchQuerying.formUnion(querying)
        }
        guard !switching else {
            if sweepRequested { exportUsage() }
            return false
        }
        let state = manager.menuState()
        let targets: [(name: String, dir: URL)] = state.profiles.compactMap { profile in
            let isActive = (profile == state.active)
            guard (name == nil || name == profile), !state.disabled.contains(profile), !querying.contains(profile),
                  records.isDue(QuotaRecordStore.claudeKey(profile)),
                  let dir = isActive ? manager.claudeDir : manager.snapshotDirForListedProfile(profile)
            else { return nil }
            return (profile, dir)
        }
        guard !targets.isEmpty else { refresh(state); return false }

        let names = targets.map(\.name)
        records.markAttempt(names.map(QuotaRecordStore.claudeKey))
        querying.formUnion(names)
        if name == nil {
            batchQuerying.formUnion(names)
        }
        usageService.queryLive(accounts: targets) { [weak self] profile, live in
            guard let self = self else { return }
            if !self.switching && self.manager.listProfiles().contains(profile) {
                self.records.update(QuotaRecordStore.claudeKey(profile)) { record in
                    Self.apply(live, to: &record)
                }
            }
            self.querying.remove(profile)
            self.batchQuerying.remove(profile)
            if let index = self.accounts.firstIndex(where: { $0.name == profile }) {
                let record = self.records.record(QuotaRecordStore.claudeKey(profile))
                var row = self.accounts[index]
                row.isQuerying = false
                row.liveUsage = self.recordedLive(record)
                row.usageError = record?.error
                if !Self.sameExport(self.accounts[index], row) { self.exportNeeded = true }
                self.accounts[index] = row
            }
            self.exportUsage()
        }
        refresh(state)
        return true
    }

    /// Failures update only their reason; a successful empty response clears old windows.
    static func apply(_ result: Result<LiveUsage, LiveUsageError>, to record: inout QuotaRecord) {
        switch result {
        case .failure(let error):
            record.error = error.localizedDescription
        case .success(let live):
            func bucket(_ window: String, _ value: LiveUsage.Window?) -> CPAQuotaBucket? {
                value.map { CPAQuotaBucket(window: window, remainingFraction: 1 - $0.utilization,
                                           resetTime: $0.resetsAt) }
            }
            record.fetchedAt = live.fetchedAt
            record.error = nil
            record.overageActive = live.overageActive
            record.groups = [CPAQuotaGroup(name: "Claude", buckets: [
                bucket("five_hour", live.fiveHour), bucket("seven_day", live.sevenDay),
                bucket("seven_day_fable", live.sevenDayFable)
            ].compactMap { $0 })]
        }
    }

    /// Called synchronously before the switch worker can touch Claude's folders.
    func accountSwitchStarted() {
        switching = true
    }

    @discardableResult
    func accountSwitchFinished() -> ProfileManager.MenuState {
        switching = false
        return refresh()
    }

    /// An account's stored record, in the shape the row draws.
    private func recordedLive(_ record: QuotaRecord?) -> LiveUsage? {
        guard let record, let fetchedAt = record.fetchedAt else { return nil }
        let buckets = record.groups?.flatMap(\.buckets) ?? []
        func window(_ name: String) -> LiveUsage.Window? {
            guard let bucket = buckets.first(where: { $0.window == name }),
                  let remaining = bucket.remainingFraction else { return nil }
            return LiveUsage.Window(utilization: max(0, min(1, 1 - remaining)), resetsAt: bucket.resetTime)
        }
        return LiveUsage(fiveHour: window("five_hour"), sevenDay: window("seven_day"),
                         sevenDayFable: window("seven_day_fable"),
                         overageActive: record.overageActive ?? false, fetchedAt: fetchedAt)
    }

    /// An account was renamed or deleted: its record follows.
    func moveRecord(from oldName: String, to newName: String?) {
        records.mutate([.claude]) { file in
            let record = file.records.removeValue(forKey: QuotaRecordStore.claudeKey(oldName))
            if let newName = newName, let record = record {
                file.records[QuotaRecordStore.claudeKey(newName)] = record
            }
        }
    }

    static let defaultUsageExportURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Swivel/usage.json")

    /// Swivel Sync: write the latest per-account usage to
    /// ~/Library/Application Support/Swivel/usage.json for the
    /// `claude-usage` terminal command. Best-effort; errors are ignored.
    ///
    /// The separate sweep marker changes only when an explicit whole-page
    /// round finishes. Local refreshes never mark a query complete.
    private func exportUsage() {
        guard querying.isEmpty, sweepRequested || exportNeeded else { return }
        if sweepRequested {
            sweep = UUID().uuidString
            sweepRequested = false
            exportNeeded = true
        }
        func win(_ w: LiveUsage.Window?) -> Any {
            guard let w = w else { return NSNull() }
            return ["pct": Int((w.utilization * 100).rounded()),
                    "resetsAt": w.resetsAt.map { $0.ISO8601Format() } ?? NSNull()] as [String: Any]
        }
        let rows: [[String: Any]] = accounts.map { a in
            var r: [String: Any] = ["name": a.name, "active": a.isActive]
            if a.usageOff { r["off"] = true }
            if let error = a.usageError { r["error"] = error }
            if let live = a.liveUsage {
                r["fiveHour"] = win(live.fiveHour)
                r["sevenDay"] = win(live.sevenDay)
                r["sevenDayFable"] = win(live.sevenDayFable)
                r["fetchedAt"] = live.fetchedAt.ISO8601Format()
            }
            return r
        }
        var obj: [String: Any] = ["updatedAt": Date().ISO8601Format(), "accounts": rows]
        if let sweep { obj["sweep"] = sweep }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]),
           (try? data.write(to: usageExportURL, options: .atomic)) != nil {
            exportNeeded = false
        }
    }
}
