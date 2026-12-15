import Foundation
import Combine

/// Shared by the settings form and persistence: management keys require HTTPS.
enum CPAAddress {
    static func normalized(_ value: String) -> String {
        var value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func isValid(_ value: String) -> Bool { url(value) != nil }

    static func url(_ value: String, allowsQuery: Bool = false) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              (allowsQuery || parts.query == nil), parts.fragment == nil else { return nil }
        return parts.url
    }
}

/// Injectable query and credential boundaries keep scheduling tests local-only.
protocol CPAStoreClient: Sendable {
    func authFiles(source: CPASource, secret: String) async throws -> [CPAAuthFile]
    func fetchQuota(source: CPASource, secret: String, file: CPAAuthFile) async throws -> CPAQuotaData
    func fetchQuick(source: QuickSource, secret: String) async throws -> CPAResult
    func fetchAPI(source: APISource, secret: String, cpaSources: [(source: CPASource, secret: String)],
                  now: Date) async -> APIBalance
    func isSourceFailure(_ error: Error) -> Bool
}

extension CPAQuotaClient: CPAStoreClient {
    func isSourceFailure(_ error: Error) -> Bool { Self.isCPAFailure(error) }
}

protocol CPAStoreSecrets: AnyObject {
    func invalidate()
    func secret(for id: String) throws -> String
    func set(_ secret: String?, for id: String) throws
}

extension SecretStore: CPAStoreSecrets {}

/// The CPA and API pages' shared configuration and query state.
///
/// Results live in `QuotaRecordStore` (one record per account, saved to
/// disk); this class only decides what to query and writes the answers back.
/// Nothing here queries on its own: showing the page reads the records.
@MainActor
final class CPAStore: ObservableObject {
    @Published private(set) var sources: [CPASource] = []
    @Published private(set) var quickSources: [QuickSource] = []
    @Published private(set) var apiSources: [APISource] = []
    /// Record keys with a query in flight (drives each row's refresh icon).
    @Published private(set) var querying: Set<String> = []
    /// Each page reflects only its own requests, including CPA row queries.
    var isRefreshing: Bool { !listing.isEmpty || querying.contains { $0.hasPrefix("cpa/") || $0.hasPrefix("quick/") } }
    var isRefreshingAPI: Bool { querying.contains { $0.hasPrefix("api/") } }

    private let manager: ProfileManager
    private let secrets: any CPAStoreSecrets
    private let client: any CPAStoreClient
    private let records: QuotaRecordStore
    private var recordsObserver: AnyCancellable?
    /// What a query needs to address each account (auth index etc.), from
    /// this session's auth-files calls. Never written to disk.
    private var authFiles: [String: [String: CPAAuthFile]] = [:]
    /// CPAs whose account list is being fetched.
    @Published private var listing: Set<String> = []
    private var tasks: [UUID: (source: String, task: Task<Void, Never>)] = [:]
    private var sweeps = QuotaSweepTracker()

    init(manager: ProfileManager, secrets: any CPAStoreSecrets = SecretStore(),
         client: any CPAStoreClient = CPAQuotaClient(), records: QuotaRecordStore = .shared) {
        self.manager = manager
        self.secrets = secrets
        self.client = client
        self.records = records
        recordsObserver = records.changes.filter { $0.contains(.remote) }.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        reloadConfiguration()
    }

    deinit {
        tasks.values.forEach { $0.task.cancel() }
    }

    // MARK: - What the page shows (read from the records)

    var cpaResults: [String: CPAResult] {
        var results: [String: CPAResult] = [:]
        for source in sources {
            results[source.id] = accountResult(source.id, kind: .cpa)
        }
        return results
    }

    func quickResult(_ id: String) -> CPAResult? {
        accountResult(id, kind: .quick)
    }

    func isVisible(sourceID: String, accountID: String, kind: CPAAccountSourceKind) -> Bool {
        records.file[kind, sourceID]?.hidden?.contains(accountID) != true
    }

    func toggleHidden(sourceID: String, accountID: String, kind: CPAAccountSourceKind) {
        updateAccountPreferences(sourceID, kind: kind) { $0.toggleHidden(accountID) }
    }

    func showsGroup(_ id: String, kind: CPAAccountSourceKind) -> Bool {
        guard let list = records.file[kind, id], let accounts = list.accounts, !accounts.isEmpty else { return true }
        return accounts.contains { list.hidden?.contains($0.id) != true }
    }

    func visibleResult(_ id: String, kind: CPAAccountSourceKind) -> CPAResult? {
        accountResult(id, kind: kind, visibleOnly: true)
    }

    private func accountResult(_ id: String, kind: CPAAccountSourceKind, visibleOnly: Bool = false) -> CPAResult? {
        guard let list = records.file[kind, id], list.accounts != nil || list.error != nil else { return nil }
        let prefix = kind.prefix(id)
        let hidden = visibleOnly ? Set(list.hidden ?? []) : []
        let accounts = list.orderedAccounts.filter { !hidden.contains($0.id) }.map { entry in
            records.account(prefix + entry.id,
                            id: entry.id, kind: entry.kind, label: entry.email)
        }
        let fetchedAt = accounts.filter { list.isUsageEnabled($0.id) }.compactMap(\.fetchedAt).min()
        return CPAResult(accounts: accounts, fetchedAt: fetchedAt, error: list.error)
    }

    func isQueryingQuick(_ id: String) -> Bool {
        querying.contains(QuotaRecordStore.quickKey(id))
    }

    var apiResults: [String: APIBalance] {
        var results: [String: APIBalance] = [:]
        for source in apiSources {
            // A record that has only been attempted so far isn't a result yet.
            guard let record = records.record(QuotaRecordStore.apiKey(source.id)),
                  record.fetchedAt != nil || record.error != nil else { continue }
            results[source.id] = APIBalance(balance: record.balance, allowance: record.allowance,
                                            expiresAt: record.expiresAt, permanentBalance: record.permanentBalance,
                                            plan: record.plan,
                                            error: record.error,
                                            cpaCost: record.cpaCost ?? record.cpaTodayCost,
                                            subscriptionWindows: record.subscriptionWindows ?? [],
                                            cooldowns: record.cooldowns ?? [])
        }
        return results
    }

    func isQuerying(sourceID: String, accountID: String) -> Bool {
        querying.contains(QuotaRecordStore.cpaKey(sourceID, accountID))
    }

    func isListing(_ sourceID: String) -> Bool { listing.contains(sourceID) }

    func isUsageEnabled(sourceID: String, accountID: String, kind: CPAAccountSourceKind = .cpa) -> Bool {
        records.file[kind, sourceID]?.isUsageEnabled(accountID) ?? true
    }

    func moveAccount(sourceID: String, accountID: String, delta: Int, kind: CPAAccountSourceKind = .cpa) {
        updateAccountPreferences(sourceID, kind: kind) { $0.moveAccount(accountID, delta: delta) }
    }

    func toggleUsage(sourceID: String, accountID: String, kind: CPAAccountSourceKind = .cpa) {
        updateAccountPreferences(sourceID, kind: kind) { $0.toggleUsage(accountID) }
    }

    private func updateAccountPreferences(_ id: String, kind: CPAAccountSourceKind,
                                          _ update: (inout CPAAccountList) -> Void) {
        let configured = kind == .quick ? quickSources.contains { $0.id == id } : sources.contains { $0.id == id }
        guard configured, var list = records.file[kind, id] else { return }
        update(&list)
        records.mutate { $0[kind, id] = list }
    }

    var visibleAPIs: [APISource] { apiSources.filter { isAPIVisible($0.id) } }
    func isAPIVisible(_ id: String) -> Bool { records.file.apiHidden?.contains(id) != true }
    func isAPIUsageEnabled(_ id: String) -> Bool { records.file.apiUsageDisabled?.contains(id) != true }

    func toggleAPIHidden(_ id: String) {
        records.mutate { file in
            file.apiHidden = (file.apiHidden ?? []).symmetricDifference([id])
        }
    }

    func toggleAPIUsage(_ id: String) {
        records.mutate { file in
            file.apiUsageDisabled = (file.apiUsageDisabled ?? []).symmetricDifference([id])
        }
        if !isAPIUsageEnabled(id) {
            stopQueries(apiIDs: [id])
            finishSweepsIfIdle()
        }
    }

    var oldestAPIQueryTime: Date? {
        visibleAPIs.filter { !$0.kind.isSubscription && isAPIUsageEnabled($0.id) }
            .compactMap { apiQueryTime(id: $0.id) }.min()
    }

    func apiQueryTime(id: String) -> Date? {
        records.record(QuotaRecordStore.apiKey(id))?.fetchedAt
    }

    func isQueryingAPI(id: String) -> Bool {
        querying.contains(QuotaRecordStore.apiKey(id))
    }

    var apiServiceKinds: [APIKind] {
        records.file.orderedAPIServiceKinds(in: apiSources)
    }

    func moveAPIService(_ kind: APIKind, delta: Int) {
        records.mutate { $0.moveAPIService(kind, delta: delta, in: apiSources) }
    }

    // MARK: - Configuration

    /// Reload external configuration without relaxing unrelated sources' limits.
    /// The caller identifies only credentials actually changed by the import.
    func reloadFromDisk(changedSourceIDs: Set<String> = []) {
        secrets.invalidate()
        reloadConfiguration()
        for id in changedSourceIDs { resetCredentialState(id: id) }
        finishSweepsIfIdle()
    }

    private func resetCredentialState(id: String) {
        if sources.contains(where: { $0.id == id }) {
            stopQueries(cpaIDs: [id])
            authFiles[id] = nil
            let prefix = QuotaRecordStore.cpaPrefix(id)
            records.mutate { file in
                file.cpaLists[id]?.error = nil
                file.cpaLists[id]?.attemptedAt = nil
                file.cpaLists[id]?.failedAt = nil
                for key in file.records.keys where key.hasPrefix(prefix) {
                    file.records[key]?.attemptedAt = nil
                    file.records[key]?.error = nil
                }
            }
        }
        if apiSources.contains(where: { $0.id == id }) {
            stopQueries(apiIDs: [id])
            records.update(QuotaRecordStore.apiKey(id)) {
                $0.attemptedAt = nil
                $0.error = nil
            }
        }
        if quickSources.contains(where: { $0.id == id }) {
            stopQueries(quickIDs: [id])
            records.mutate { file in
                file.quickLists?[id]?.attemptedAt = nil
                file.quickLists?[id]?.error = nil
            }
        }
    }

    func reloadConfiguration() {
        let newCPA = manager.cpaSources()
        let newQuick = manager.quickSources()
        let newAPI = manager.apiSources()
        records.mutate { $0.reconcileAPIServiceOrder(in: newAPI) }
        guard newCPA != sources || newAPI != apiSources || newQuick != quickSources else { return }
        // A removed source, or one that now points somewhere else, no longer
        // describes the same accounts: its records go. Renames keep them.
        let droppedCPA = sources.filter { old in
            newCPA.first(where: { $0.id == old.id })?.baseURL != old.baseURL
        }.map(\.id)
        let droppedQuick = quickSources.filter { old in
            newQuick.first(where: { $0.id == old.id })?.url != old.url
        }.map(\.id)
        let droppedAPI = apiSources.filter { old in
            guard let new = newAPI.first(where: { $0.id == old.id }) else { return true }
            return new.kind != old.kind || new.grantDay != old.grantDay || new.grantAmount != old.grantAmount
                || new.cpaBilling != old.cpaBilling || new.balance != old.balance
                || new.balanceSetAt != old.balanceSetAt
                || new.cpaBilling.contains { droppedCPA.contains($0.cpa) }
        }.map(\.id)
        if !droppedCPA.isEmpty || !droppedAPI.isEmpty || !droppedQuick.isEmpty {
            stopQueries(cpaIDs: Set(droppedCPA), apiIDs: Set(droppedAPI), quickIDs: Set(droppedQuick))
            for id in droppedCPA { authFiles[id] = nil }
            records.mutate { file in
                for id in droppedCPA {
                    file.cpaLists[id] = nil
                    let prefix = QuotaRecordStore.cpaPrefix(id)
                    file.records = file.records.filter { !$0.key.hasPrefix(prefix) }
                }
                for id in droppedAPI { file.records[QuotaRecordStore.apiKey(id)] = nil }
                for id in droppedQuick {
                    file.quickLists?[id] = nil
                    let prefix = QuotaRecordStore.quickKey(id) + "/"
                    file.records = file.records.filter { !$0.key.hasPrefix(prefix) }
                }
            }
        }
        sources = newCPA
        quickSources = newQuick
        apiSources = newAPI
        finishSweepsIfIdle()
    }

    // MARK: - Queries

    /// CLI notifications use exactly the page refresh paths, or join the
    /// currently running work. No new request bypasses the normal limits.
    func refreshFromNotification(_ kind: QuotaSweep) {
        switch kind {
        case .cpa:
            _ = sweeps.request(kind)
            refreshAll()
        case .api:
            if sweeps.request(kind) { refreshAllAPI() }
        default:
            return
        }
        // Also acknowledges an empty configuration / all-skipped round.
        finishSweepsIfIdle()
    }

    private func finishSweepsIfIdle() {
        let completed = sweeps.takeCompleted()
        guard !completed.isEmpty else { return }
        records.mutate { file in
            for kind in completed { file.completeSweep(kind) }
        }
    }

    /// CPA page refresh: only subscription accounts, under the three-minute rule.
    /// Returns true if anything was actually queried.
    @discardableResult
    func refreshAll() -> Bool {
        var started = false
        for source in sources where refreshCPA(source, only: nil) { started = true }
        for source in quickSources where refreshQuick(source) { started = true }
        return started
    }

    func refreshQuick(id: String) -> Bool {
        quickSources.first { $0.id == id }.map(refreshQuick) ?? false
    }

    private func refreshQuick(_ source: QuickSource) -> Bool {
        let key = QuotaRecordStore.quickKey(source.id)
        let list = records.file[.quick, source.id]
        guard !querying.contains(key),
              list?.hasOnlyDisabledAccounts != true,
              QuotaRecordStore.isDue(since: list?.attemptedAt) else { return false }
        let secret: String
        do { secret = try secrets.secret(for: source.id) }
        catch {
            records.mutate { $0.updateQuickList(source.id) { $0.error = error.localizedDescription } }
            return false
        }
        querying.insert(key)
        start(.cpa, sourceKey: key) { [self, client] token in
            defer { if isCurrent(token) { querying.remove(key) } }
            guard records.file[.quick, source.id]?.hasOnlyDisabledAccounts != true else { return }
            records.mutate { $0.updateQuickList(source.id) { $0.attemptedAt = Date() } }
            do {
                let result = try await client.fetchQuick(source: source, secret: secret)
                guard isCurrent(token) else { return }
                records.mutate { file in
                    let prefix = key + "/"
                    let entries = result.accounts.map { CPAAccountList.Entry(id: $0.id, kind: $0.kind, email: $0.email) }
                    let list = file.acceptAccounts(entries, kind: .quick, id: source.id)
                    for account in result.accounts where list.isUsageEnabled(account.id) {
                        file.records[prefix + account.id] = QuotaRecord(
                            fetchedAt: account.fetchedAt, error: account.error, plan: account.plan,
                            groups: account.groups, cooldowns: account.cooldowns)
                    }
                }
            } catch {
                guard isCurrent(token) else { return }
                records.mutate { $0.updateQuickList(source.id) { $0.error = error.localizedDescription } }
            }
        }
        return true
    }

    /// One account's own refresh button. Same three-minute rule.
    @discardableResult
    func refreshAccount(sourceID: String, accountID: String) -> Bool {
        guard isUsageEnabled(sourceID: sourceID, accountID: accountID),
              let source = sources.first(where: { $0.id == sourceID }) else { return false }
        return refreshCPA(source, only: accountID)
    }

    /// Queries the due accounts of one CPA (`only`: just that account).
    /// The account list is fetched first when it's needed to address them,
    /// and, for a whole-CPA refresh, when it's older than three minutes.
    private func refreshCPA(_ source: CPASource, only: String?) -> Bool {
        guard !listing.contains(source.id) else { return false }
        let now = Date()
        let list = records.file.cpaLists[source.id]
        guard QuotaRecordStore.isDue(since: list?.failedAt, now: now) else { return false }
        let key = { QuotaRecordStore.cpaKey(source.id, $0) }
        let targets = only.map { [$0] } ?? (list?.accounts ?? []).map(\.id)
        let due = targets.filter {
            isUsageEnabled(sourceID: source.id, accountID: $0) &&
                !querying.contains(key($0)) && records.isDue(key($0), now: now)
        }
        let known = authFiles[source.id] ?? [:]

        let needList = due.contains { known[$0] == nil }
            || (only == nil && QuotaRecordStore.isDue(since: list?.attemptedAt, now: now))
        guard needList || !due.isEmpty else { return false }

        let secret: String
        do { secret = try secrets.secret(for: source.id) }
        catch {
            records.mutate { $0.cpaLists[source.id, default: CPAAccountList()].error = error.localizedDescription }
            return false
        }

        querying.formUnion(due.map(key))
        if needList { listing.insert(source.id) }

        start(.cpa, sourceKey: "cpa/" + source.id) { [self, client] token in
            var files = known
            var queue = due
            if needList {
                do {
                    records.mutate { $0.cpaLists[source.id, default: CPAAccountList()].attemptedAt = Date() }
                    let listed = try await client.authFiles(source: source, secret: secret)
                    guard isCurrent(token) else { return }
                    listing.remove(source.id)
                    files = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    authFiles[source.id] = files
                    acceptList(listed, for: source)
                    // Accounts that are gone can't be queried; on a whole-CPA
                    // refresh, accounts that just appeared are due as well.
                    querying.subtract(queue.filter { files[$0] == nil }.map(key))
                    queue = queue.filter { files[$0] != nil }
                    if only == nil {
                        let added = listed.map(\.id).filter {
                            isUsageEnabled(sourceID: source.id, accountID: $0) &&
                                !querying.contains(key($0)) && records.isDue(key($0))
                        }
                        querying.formUnion(added.map(key))
                        queue += added
                    }
                } catch {
                    guard isCurrent(token) else { return }
                    listing.remove(source.id)
                    querying.subtract(queue.map(key))
                    records.mutate {
                        $0.cpaLists[source.id, default: CPAAccountList()].error = error.localizedDescription
                        $0.cpaLists[source.id, default: CPAAccountList()].failedAt = Date()
                    }
                    return
                }
            }

            // At most four provider queries at a time per CPA. Unless this
            // run just proved the management key with the account list, the
            // first query goes alone: a wrong key then costs one failed
            // attempt, not four.
            do {
                let (results, sender) = AsyncStream<(String, Result<CPAQuotaData, Error>)>.makeStream()
                var iterator = results.makeAsyncIterator()
                var running: [String: Task<Void, Never>] = [:]
                defer {
                    sender.finish()
                    for task in running.values { task.cancel() }
                }
                var next = 0
                var width = needList ? 4 : 1
                var cpaError: String?
                @MainActor func nextFile() -> CPAAuthFile? {
                    while next < queue.count {
                        let id = queue[next]
                        next += 1
                        let file = files[id]!
                        // A menu toggle may disable a queued account while
                        // earlier requests are still running. Keep its record.
                        guard isUsageEnabled(sourceID: source.id, accountID: file.id) else {
                            querying.remove(key(file.id))
                            continue
                        }
                        return file
                    }
                    return nil
                }
                while true {
                    var admitted: [String] = []
                    while cpaError == nil, isCurrent(token), running.count < width, let file = nextFile() {
                        admitted.append(key(file.id))
                        running[file.id] = Task {
                            do {
                                try Task.checkCancellation()
                                let data = try await client.fetchQuota(source: source, secret: secret, file: file)
                                sender.yield((file.id, .success(data)))
                            } catch { sender.yield((file.id, .failure(error))) }
                        }
                    }
                    if !admitted.isEmpty { records.markAttempt(admitted) }
                    guard !running.isEmpty, let (id, result) = await iterator.next(), isCurrent(token) else { break }
                    running[id] = nil
                    querying.remove(key(id))
                    if let cpaError {
                        // Cancelled along with the CPA's failure.
                        records.update(key(id)) { $0.error = cpaError }
                        continue
                    }
                    switch result {
                    case .success(let data):
                        records.mutate { file in
                            file.records[key(id), default: QuotaRecord()].acceptQuota(data)
                            file.cpaLists[source.id]?.error = nil
                            file.cpaLists[source.id]?.failedAt = nil
                        }
                    case .failure(let error) where client.isSourceFailure(error):
                        // The CPA itself is the problem: stop asking it.
                        let message = error.localizedDescription
                        cpaError = message
                        for task in running.values { task.cancel() }
                        let waiting = queue[next...].map(key)
                        querying.subtract(waiting)
                        records.mutate { file in
                            for failed in [key(id)] + waiting {
                                file.records[failed, default: QuotaRecord()].error = message
                            }
                            file.cpaLists[source.id, default: CPAAccountList()].error = message
                            file.cpaLists[source.id, default: CPAAccountList()].failedAt = Date()
                        }
                    case .failure(let error):
                        records.update(key(id)) { $0.error = error.localizedDescription }
                    }
                    width = 4
                }
            }
        }
        return true
    }

    /// Stores a fresh account list and forgets accounts that are gone.
    private func acceptList(_ listed: [CPAAuthFile], for source: CPASource) {
        records.mutate { file in
            file.acceptAccounts(listed.map { .init(id: $0.id, kind: $0.kind, email: $0.email) },
                                kind: .cpa, id: source.id)
            for entry in listed {
                let key = QuotaRecordStore.cpaKey(source.id, entry.id)
                file.records[key, default: QuotaRecord()].cooldowns = entry.cooldowns
            }
        }
    }

    /// API page refresh: all query-enabled sources, with no cooldown.
    @discardableResult
    func refreshAllAPI() -> Bool {
        guard !isRefreshingAPI else { return false }
        var started = false
        for source in apiSources where refreshAPI(source) { started = true }
        return started
    }

    func refreshAPI(id: String) -> Bool {
        apiSources.first { $0.id == id }.map(refreshAPI) ?? false
    }

    func billingSources(for source: APISource) -> [(source: CPASource, secret: String)] {
        let billingIDs = Set(source.cpaBilling.map(\.cpa))
        return sources.compactMap { cpa in
            guard billingIDs.contains(cpa.id),
                  let secret = try? secrets.secret(for: cpa.id), !secret.isEmpty else { return nil }
            return (cpa, secret)
        }
    }

    private func refreshAPI(_ source: APISource) -> Bool {
        guard isAPIUsageEnabled(source.id), !isQueryingAPI(id: source.id) else { return false }
        let key = QuotaRecordStore.apiKey(source.id)
        let secret: String
        do { secret = source.kind.requiresSecret ? try secrets.secret(for: source.id) : "" }
        catch {
            records.update(key) { $0.error = error.localizedDescription }
            return false
        }
        records.markAttempt([key])
        querying.insert(key)
        let cpaSources = billingSources(for: source)
        start(.api, sourceKey: key) { [self, client] token in
            let result = await client.fetchAPI(source: source, secret: secret, cpaSources: cpaSources, now: Date())
            guard isCurrent(token) else { return }
            querying.remove(key)
            records.update(key) { record in
                record.error = result.error
                guard result.error == nil else { return }
                record.fetchedAt = Date()
                record.balance = result.balance
                record.allowance = result.allowance
                record.expiresAt = result.expiresAt
                record.permanentBalance = result.permanentBalance
                if source.kind.usesEnteredBalance { record.cpaCost = result.cpaCost }
                else { record.cpaTodayCost = result.cpaCost }
                if source.kind.isSubscription {
                    record.plan = result.plan
                    record.subscriptionWindows = result.subscriptionWindows
                    record.cooldowns = result.cooldowns
                }
            }
        }
        return true
    }

    private func start(_ kind: QuotaSweep, sourceKey: String,
                       _ body: @escaping @MainActor (UUID) async -> Void) {
        let id = UUID()
        sweeps.begin(id, kind: kind)
        let task = Task { [weak self] in
            guard let self, self.isCurrent(id) else { return }
            await body(id)
            guard self.isCurrent(id) else { return }
            self.tasks[id] = nil
            self.sweeps.finish(id)
            self.finishSweepsIfIdle()
        }
        tasks[id] = (sourceKey, task)
    }

    private func isCurrent(_ token: UUID) -> Bool { tasks[token] != nil }

    /// Cancel only the edited sources; other CPA/API answers remain valid.
    private func stopQueries(cpaIDs: Set<String> = [], apiIDs: Set<String> = [], quickIDs: Set<String> = []) {
        let wholeSourceKeys = Set(apiIDs.map(QuotaRecordStore.apiKey) + quickIDs.map(QuotaRecordStore.quickKey))
        let affected = wholeSourceKeys.union(cpaIDs.map { "cpa/" + $0 })
        for (id, entry) in tasks where affected.contains(entry.source) {
            entry.task.cancel()
            tasks[id] = nil
            sweeps.finish(id)
        }
        querying = querying.filter { key in
            !cpaIDs.contains(where: { key.hasPrefix(QuotaRecordStore.cpaPrefix($0)) }) &&
                !wholeSourceKeys.contains(key)
        }
        listing.subtract(cpaIDs)
    }

    func secret(for id: String, fresh: Bool = false) throws -> String {
        if fresh { secrets.invalidate() }
        return try secrets.secret(for: id)
    }

    func save(source: CPASource, secret: String?) throws {
        var source = source
        source.name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        source.baseURL = CPAAddress.normalized(source.baseURL)
        guard !source.name.isEmpty else { throw ConfigurationError.nameRequired }
        guard CPAAddress.isValid(source.baseURL) else { throw ConfigurationError.invalidURL }
        try saveConfiguration(source, in: sources, key: "cpaSources", secret: secret)
    }

    func save(quick: QuickSource, secret: String?) throws {
        try saveConfiguration(quick, in: quickSources, key: "quickSources", secret: secret)
    }

    func save(api: APISource, secret: String?, imported: Bool = false, preserveCPABilling: Bool = false) throws {
        var api = api
        api.name = api.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !api.name.isEmpty else { throw ConfigurationError.nameRequired }
        let previous = apiSources.first { $0.id == api.id }
        if !api.kind.supportsCPABilling {
            api.cpaBilling = []
        } else if preserveCPABilling {
            api.cpaBilling = previous?.cpaBilling ?? []
        }
        if api.kind == .openAI || api.kind == .claudeGrant {
            guard let day = api.grantDay, (1...28).contains(day),
                  let amount = api.grantAmount, amount.isFinite, amount > 0 else {
                throw ConfigurationError.invalidGrant
            }
        } else if api.kind == .exa {
            api.grantDay = nil
            guard let amount = api.grantAmount, amount.isFinite, amount > 0 else {
                throw ConfigurationError.invalidGrant
            }
        } else {
            api.grantDay = nil
            api.grantAmount = nil
        }
        if api.kind.usesEnteredBalance {
            if imported {
                api.balance = api.balance ?? previous?.balance
            }
            guard let balance = api.balance, balance.isFinite else { throw ConfigurationError.invalidBalance }
            api.balanceSetAt = (imported ? api.balanceSetAt : nil)
                ?? (previous?.balance == balance ? previous?.balanceSetAt : nil) ?? Date()
        } else {
            api.balance = nil
            api.balanceSetAt = nil
        }
        if api.kind.usesEnteredExpiry {
            if imported { api.expiresAt = api.expiresAt ?? previous?.expiresAt }
        } else {
            api.expiresAt = nil
        }
        try saveConfiguration(api, in: apiSources, key: "apiSources", secret: secret,
                              requiresSecret: api.kind.requiresSecret, hadSecret: previous?.kind.requiresSecret == true)
    }

    /// An omitted secret leaves the existing secrets-file entry untouched when the source needs it.
    private func saveConfiguration<T: Identifiable & Encodable>(_ value: T, in sources: [T], key: String,
                                                                secret: String?, requiresSecret: Bool = true,
                                                                hadSecret: Bool = true) throws where T.ID == String {
        let id = value.id
        var values = sources
        let index = values.firstIndex { $0.id == id }
        if let index { values[index] = value }
        else { values.append(value) }
        var changedSecret = false
        if requiresSecret, let secret {
            let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !secret.isEmpty else { throw ConfigurationError.secretRequired }
            let previousSecret = (try? secrets.secret(for: id)) ?? ""
            try persist(values, key: key, id: id, secret: secret)
            changedSecret = secret != previousSecret
        } else if !requiresSecret && hadSecret {
            try persist(values, key: key, id: id, secret: nil)
        } else {
            guard !requiresSecret || (index != nil && hadSecret) else { throw ConfigurationError.secretRequired }
            try manager.setEncodedStateValue(key, values)
        }
        reloadConfiguration()
        if changedSecret { resetCredentialState(id: id) }
        finishSweepsIfIdle()
    }

    func removeCPA(id: String) throws { try remove(sources, id: id, key: "cpaSources") }
    func removeQuick(id: String) throws { try remove(quickSources, id: id, key: "quickSources") }

    func removeAPI(id: String) throws {
        guard let source = apiSources.first(where: { $0.id == id }) else { return }
        try remove(apiSources, id: id, key: "apiSources", removeSecret: source.kind.requiresSecret)
    }

    private func remove<Source: Identifiable & Encodable>(_ values: [Source], id: String, key: String,
                                                         removeSecret: Bool = true) throws where Source.ID == String {
        try manager.setEncodedStateValue(key, values.filter { $0.id != id })
        if removeSecret { try secrets.set(nil, for: id) }
        reloadConfiguration()
    }

    func reorderCPA(_ ids: [String]) throws {
        try reorder(sources, ids: ids, key: "cpaSources")
    }

    func reorderAPI(_ ids: [String]) throws {
        try reorder(apiSources, ids: ids, key: "apiSources")
    }

    func reorderQuick(_ ids: [String]) throws {
        try reorder(quickSources, ids: ids, key: "quickSources")
    }

    func moveAPI(id: String, offset: Int) throws {
        var ids = apiSources.map(\.id)
        guard let from = ids.firstIndex(of: id), ids.indices.contains(from + offset), offset != 0 else { return }
        ids.swapAt(from, from + offset)
        try reorderAPI(ids)
    }

    private func reorder<T: Identifiable & Encodable>(_ sources: [T], ids: [String], key: String) throws where T.ID == String {
        guard let values = SettingsOrdering.reorder(sources, ids: ids), values.map(\.id) != sources.map(\.id) else { return }
        try manager.setEncodedStateValue(key, values)
        reloadConfiguration()
    }

    private func persist<T: Encodable>(_ values: [T], key: String, id: String, secret: String?) throws {
        try manager.setEncodedStateValue(key, values)
        try secrets.set(secret, for: id)
    }

    enum ConfigurationError: LocalizedError {
        case nameRequired
        case secretRequired
        case invalidURL
        case invalidGrant
        case invalidBalance

        var errorDescription: String? {
            switch self {
            case .nameRequired: return "请填写名称。"
            case .secretRequired: return "请填写密钥。"
            case .invalidURL: return "地址须为有效的 https:// 地址。"
            case .invalidGrant: return "发放日须为 1–28，每期金额须大于 0。"
            case .invalidBalance: return "请填写有效的美元余额。"
            }
        }
    }
}
