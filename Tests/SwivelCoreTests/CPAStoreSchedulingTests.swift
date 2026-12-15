import Foundation
import Testing
@testable import SwivelCore

private enum SchedulingFailure: Error, Equatable { case source, account, timeout }

private final class SchedulingSecrets: CPAStoreSecrets {
    var values: [String: String] = [:]
    func invalidate() {}
    func secret(for id: String) throws -> String { values[id] ?? "test-secret" }
    func set(_ secret: String?, for id: String) throws { values[id] = secret }
}

private actor SchedulingClient: CPAStoreClient {
    private var files: [String: [CPAAuthFile]] = [:]
    private var heldLists: Set<String> = []
    private var lists: [String: CheckedContinuation<[CPAAuthFile], Error>] = [:]
    private var quotas: [String: CheckedContinuation<CPAQuotaData, Error>] = [:]
    private var balances: [String: CheckedContinuation<APIBalance, Never>] = [:]
    private var quickQueries: [String: CheckedContinuation<CPAResult, Error>] = [:]
    private var quotaCalls: [String] = []
    private var listCalls: [String] = []

    nonisolated func isSourceFailure(_ error: Error) -> Bool {
        (error as? SchedulingFailure) == .source
    }

    func configure(_ sourceID: String, accounts: [String], holdList: Bool = false) {
        files[sourceID] = accounts.map {
            CPAAuthFile(id: $0, kind: "claude", email: $0 + "@fake.invalid", authIndex: $0)
        }
        if holdList { heldLists.insert(sourceID) }
    }

    func authFiles(source: CPASource, secret: String) async throws -> [CPAAuthFile] {
        listCalls.append(source.id)
        if heldLists.contains(source.id) {
            return try await withCheckedThrowingContinuation { lists[source.id] = $0 }
        }
        return files[source.id] ?? []
    }

    func fetchQuota(source: CPASource, secret: String, file: CPAAuthFile) async throws -> CPAQuotaData {
        let key = source.id + "/" + file.id
        quotaCalls.append(key)
        return try await withCheckedThrowingContinuation { quotas[key] = $0 }
    }

    func fetchAPI(source: APISource, secret: String, cpaSources: [(source: CPASource, secret: String)],
                  now: Date) async -> APIBalance {
        await withCheckedContinuation { balances[source.id] = $0 }
    }

    func fetchQuick(source: QuickSource, secret: String) async throws -> CPAResult {
        try await withCheckedThrowingContinuation { quickQueries[source.id] = $0 }
    }

    func hasQuick(_ id: String) -> Bool { quickQueries[id] != nil }

    func finishQuick(_ id: String, accounts: [CPAAccountQuota]) {
        quickQueries.removeValue(forKey: id)?.resume(returning: CPAResult(accounts: accounts))
    }

    func finishList(_ id: String, failure: Bool = false) {
        heldLists.remove(id)
        guard let continuation = lists.removeValue(forKey: id) else { return }
        if failure { continuation.resume(throwing: SchedulingFailure.source) }
        else { continuation.resume(returning: files[id] ?? []) }
    }

    func finishQuota(_ key: String, failure: SchedulingFailure? = nil) {
        guard let continuation = quotas.removeValue(forKey: key) else { return }
        if let failure { continuation.resume(throwing: failure) }
        else { continuation.resume(returning: CPAQuotaData(plan: "fresh")) }
    }

    func finishAPI(_ id: String) { balances.removeValue(forKey: id)?.resume(returning: APIBalance(balance: 42)) }
    func hasList(_ id: String) -> Bool { lists[id] != nil }
    func hasQuota(_ key: String) -> Bool { quotas[key] != nil }
    func hasAPI(_ id: String) -> Bool { balances[id] != nil }
    func requestedQuotas() -> [String] { quotaCalls }
    func requestedLists() -> [String] { listCalls }
}

@MainActor
private struct SchedulingFixture {
    let manager: ProfileManager
    let records: QuotaRecordStore
    let recordsURL: URL
    let secrets = SchedulingSecrets()
    let client = SchedulingClient()
    let store: CPAStore
    let cpa = CPASource(id: "cpa-a", name: "CPA A", baseURL: "https://a.fake.invalid")
    let otherCPA = CPASource(id: "cpa-b", name: "CPA B", baseURL: "https://b.fake.invalid")
    let api = APISource(id: "api-a", kind: .deepseek, name: "API A")
    let otherAPI = APISource(id: "api-b", kind: .deepseek, name: "API B")

    init(cpaCount: Int = 1, apiCount: Int = 0) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("swivel-scheduling-" + UUID().uuidString)
        manager = ProfileManager(home: home)
        recordsURL = home.appendingPathComponent("test-records.json")
        records = QuotaRecordStore(url: recordsURL)
        func object<T: Encodable>(_ value: T) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        }
        try manager.setStateValue("cpaSources", object(Array([cpa, otherCPA].prefix(cpaCount))))
        try manager.setStateValue("apiSources", object(Array([api, otherAPI].prefix(apiCount))))
        store = CPAStore(manager: manager, secrets: secrets, client: client, records: records)
    }

    func waitFor(_ predicate: @MainActor () async -> Bool) async throws {
        for _ in 0..<10_000 {
            if await predicate() { return }
            await Task.yield()
        }
        throw SchedulingFailure.timeout
    }

    func warmAccountCache(_ names: [String]) async throws {
        await client.configure(cpa.id, accounts: names)
        let started = store.refreshAccount(sourceID: cpa.id, accountID: names[0])
        #expect(started)
        try await waitFor { await client.hasQuota(self.cpa.id + "/" + names[0]) }
        await client.finishQuota(cpa.id + "/" + names[0])
        try await waitFor { !self.store.isRefreshing }
        records.mutate { file in
            for key in file.records.keys { file.records[key]?.attemptedAt = nil }
        }
    }
}

@Suite("CPA store scheduling")
@MainActor
struct CPAStoreSchedulingTests {
    @Test func rowCheckUsesSavedSecretAndOverridesCachedStatus() async throws {
        let fixture = try SchedulingFixture()
        let model = CPASettingsModel(store: fixture.store, section: .cpa, importRoot: fixture.recordsURL.deletingLastPathComponent())
        let id = fixture.cpa.id
        func row() -> SettingsListRow {
            model.row(id: id, title: fixture.cpa.name, error: "cached", hasResult: true)
        }
        model.test(id: id) { secret in
            #expect(secret == "test-secret")
            return nil
        }
        #expect(!row().actionEnabled)
        model.test(id: id) { _ in
            Issue.record("A second click started another check")
            return nil
        }
        try await fixture.waitFor { row().actionEnabled }
        #expect(row().status == "已连接")
        model.test(id: id) { _ in "failure" }
        try await fixture.waitFor { row().actionEnabled }
        #expect(row().status == "failure")
        #expect(row().statusTooltip == "failure")
    }

    @Test func savingInvalidatesPendingRowCheck() async throws {
        let fixture = try SchedulingFixture()
        let model = CPASettingsModel(store: fixture.store, section: .cpa, importRoot: fixture.recordsURL.deletingLastPathComponent())
        let id = fixture.cpa.id
        var completed = false
        model.test(id: id) { _ in
            completed = true
            return "obsolete"
        }
        try model.save(source: fixture.cpa, secret: "replacement")
        try await fixture.waitFor { completed }
        #expect(model.connectionChecks[id] == nil)
    }

    @Test func hiddenAPIRefreshesWhilePausedAPIStaysVisible() async throws {
        let fixture = try SchedulingFixture(apiCount: 2)
        let store = fixture.store
        store.toggleAPIHidden(fixture.api.id)
        store.toggleAPIUsage(fixture.otherAPI.id)
        #expect(store.visibleAPIs.map(\.id) == [fixture.otherAPI.id])
        #expect(store.refreshAllAPI())
        try await fixture.waitFor { await fixture.client.hasAPI(fixture.api.id) }
        #expect(!store.isQueryingAPI(id: fixture.otherAPI.id))
        await fixture.client.finishAPI(fixture.api.id)
        try await fixture.waitFor { !store.isRefreshingAPI }
        #expect(store.oldestAPIQueryTime == nil)
        fixture.records.flush()
        let saved = QuotaRecordStore(url: fixture.recordsURL).file
        #expect(saved.apiHidden == [fixture.api.id])
        #expect(saved.apiUsageDisabled == [fixture.otherAPI.id])
        #expect(saved.records[QuotaRecordStore.apiKey(fixture.api.id)]?.balance == 42)
        try fixture.manager.setStateValue("apiSources", [])
        store.reloadConfiguration()
        #expect(fixture.records.file.apiHidden?.isEmpty == true)
        #expect(fixture.records.file.apiUsageDisabled?.isEmpty == true)
    }

    @Test func fullQueueRefillsOnOutOfOrderCompletion() async throws {
        let fixture = try SchedulingFixture()
        let names = ["one", "two", "three", "four", "five", "six"]
        let prefix = fixture.cpa.id + "/"
        await fixture.client.configure(fixture.cpa.id, accounts: names)
        #expect(fixture.store.refreshAll())
        try await fixture.waitFor { await fixture.client.requestedQuotas().count == 4 }
        #expect(fixture.records.record(QuotaRecordStore.cpaKey(fixture.cpa.id, "five"))?.attemptedAt == nil)
        await fixture.client.finishQuota(prefix + "three", failure: .account)
        try await fixture.waitFor { await fixture.client.hasQuota(prefix + "five") }
        await fixture.client.finishQuota(prefix + "five")
        try await fixture.waitFor { await fixture.client.hasQuota(prefix + "six") }
        for name in ["six", "four", "two", "one"] { await fixture.client.finishQuota(prefix + name) }
        try await fixture.waitFor { !fixture.store.isRefreshing }
        #expect(await fixture.client.requestedQuotas().count == 6)
        #expect(!fixture.store.refreshAll())
    }

    @Test func quickJoinsCPASweepAndPersistsGroupCooldown() async throws {
        let f = try SchedulingFixture(cpaCount: 0)
        let quick = QuickSource(id: "quick-a", name: "Quick A", url: "https://quick.invalid/query")
        try f.store.save(quick: quick, secret: "key")
        let now = Date(timeIntervalSince1970: 1795367515)
        let accounts = [
            CPAAccountQuota(id: "1", kind: "quick", email: "one@fake.invalid", plan: "Plus 试用", fetchedAt: now),
            CPAAccountQuota(id: "2", kind: "quick", email: "two@fake.invalid", error: "登录过期", fetchedAt: now)
        ]
        #expect(f.store.refreshAll())
        try await f.waitFor { await f.client.hasQuick(quick.id) }
        f.store.refreshFromNotification(.cpa)
        #expect(f.records.file.sweeps?["cpa"] == nil)
        await f.client.finishQuick(quick.id, accounts: accounts)
        try await f.waitFor { f.records.file.sweeps?["cpa"] != nil }

        f.records.flush()
        let reloaded = QuotaRecordStore(url: f.recordsURL)
        let store = CPAStore(manager: f.manager, secrets: f.secrets, client: f.client, records: reloaded)
        #expect(store.quickResult(quick.id)?.accounts.map(\.id) == ["1", "2"])
        #expect(store.quickResult(quick.id)?.fetchedAt == now)
        #expect(reloaded.record("quick/quick-a/2")?.error == "登录过期")
        #expect(!store.refreshAll())
    }

    @Test func quickRefreshKeepsLocalOrderAndReconcilesChangedAccounts() async throws {
        let f = try SchedulingFixture(cpaCount: 0)
        let quick = QuickSource(id: "quick-a", name: "Quick A", url: "https://quick.invalid/query")
        try f.store.save(quick: quick, secret: "key")
        func account(_ id: String) -> CPAAccountQuota {
            CPAAccountQuota(id: id, kind: "quick", email: "\(id)@fake.invalid")
        }

        // A pre-menu Quick list has neither accountOrder nor usageDisabled.
        f.records.mutate {
            $0.quickLists = [quick.id: CPAAccountList(accounts: ["a", "b", "gone"].map {
                .init(id: $0, kind: "quick", email: "\($0)@fake.invalid")
            })]
        }
        f.store.moveAccount(sourceID: quick.id, accountID: "a", delta: 1, kind: .quick)
        f.store.toggleUsage(sourceID: quick.id, accountID: "gone", kind: .quick)
        f.store.toggleHidden(sourceID: quick.id, accountID: "gone", kind: .quick)
        f.store.toggleHidden(sourceID: quick.id, accountID: "a", kind: .quick)
        #expect(f.store.visibleResult(quick.id, kind: .quick)?.accounts.map(\.id) == ["b"])
        #expect(f.store.quickResult(quick.id)?.accounts.map(\.id) == ["b", "a", "gone"])

        #expect(f.store.refreshQuick(id: quick.id))
        try await f.waitFor { await f.client.hasQuick(quick.id) }
        await f.client.finishQuick(quick.id, accounts: ["new", "a", "b"].map(account))
        try await f.waitFor { !f.store.isRefreshing }

        f.records.flush()
        let reloaded = QuotaRecordStore(url: f.recordsURL)
        #expect(reloaded.file.quickLists?[quick.id]?.accountOrder == ["b", "a", "new"])
        #expect(reloaded.file.quickLists?[quick.id]?.usageDisabled == [])
        #expect(reloaded.file.quickLists?[quick.id]?.hidden == ["a"])
        #expect(f.store.quickResult(quick.id)?.accounts.map(\.id) == ["b", "a", "new"])
    }

    @Test func quickRefreshPreservesDisabledQuotaAndSkipsAnAllDisabledGroup() async throws {
        let f = try SchedulingFixture(cpaCount: 0)
        let quick = QuickSource(id: "quick-a", name: "Quick A", url: "https://quick.invalid/query")
        try f.store.save(quick: quick, secret: "key")
        let ids = ["paused", "active"]
        let pausedKey = "quick/quick-a/paused"
        let old = QuotaRecord(fetchedAt: Date(timeIntervalSince1970: 1), plan: "old")
        f.records.mutate { file in
            file.updateQuickList(quick.id) { list in
                list.acceptAccounts(ids.map { .init(id: $0, kind: "quick", email: "") })
            }
            file.records[pausedKey] = old
        }

        #expect(f.store.refreshAll())
        try await f.waitFor { await f.client.hasQuick(quick.id) }
        f.store.toggleUsage(sourceID: quick.id, accountID: "paused", kind: .quick)
        let now = Date()
        await f.client.finishQuick(quick.id, accounts: ids.map {
            CPAAccountQuota(id: $0, kind: "quick", email: "", plan: "fresh", fetchedAt: now)
        })
        try await f.waitFor { !f.store.isRefreshing }
        #expect(f.records.record(pausedKey) == old)
        #expect(f.records.record("quick/quick-a/active")?.plan == "fresh")
        #expect(f.store.quickResult(quick.id)?.fetchedAt == now)

        f.records.mutate { $0.quickLists?[quick.id]?.attemptedAt = nil }
        f.store.toggleUsage(sourceID: quick.id, accountID: "active", kind: .quick)
        #expect(!f.store.refreshQuick(id: quick.id))
        #expect(!f.store.refreshAll())
        #expect(f.records.file.quickLists?[quick.id]?.attemptedAt == nil)
    }

    @Test func failedListDoesNotConsumeAccountAttemptsAndPersistsSourceCooldown() async throws {
        let f = try SchedulingFixture()
        let key = QuotaRecordStore.cpaKey(f.cpa.id, "alpha")
        f.records.mutate {
            $0.cpaLists[f.cpa.id] = CPAAccountList(accounts: [.init(id: "alpha", kind: "claude", email: "")])
        }
        await f.client.configure(f.cpa.id, accounts: ["alpha"], holdList: true)
        let started = f.store.refreshAll()
        #expect(started)
        try await f.waitFor { await f.client.hasList(f.cpa.id) }
        #expect(f.records.record(key)?.attemptedAt == nil)
        await f.client.finishList(f.cpa.id, failure: true)
        try await f.waitFor { !f.store.isRefreshing }
        #expect(f.records.record(key)?.attemptedAt == nil)
        #expect(f.records.file.cpaLists[f.cpa.id]?.failedAt != nil)
        let retry = f.store.refreshAll()
        #expect(!retry)
        f.records.flush()
        let reloaded = QuotaRecordStore(url: f.recordsURL)
        let relaunched = CPAStore(manager: f.manager, secrets: f.secrets, client: f.client, records: reloaded)
        let afterRelaunch = relaunched.refreshAll()
        #expect(!afterRelaunch)
        #expect(await f.client.requestedLists() == [f.cpa.id])
    }

    @Test func cachedSourceFailureLeavesUndispatchedAccountsDueAndBlocksListRetry() async throws {
        let f = try SchedulingFixture()
        try await f.warmAccountCache(["alpha", "beta", "gamma"])
        let started = f.store.refreshAll()
        #expect(started)
        try await f.waitFor { await f.client.hasQuota(f.cpa.id + "/alpha") }
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "alpha"))?.attemptedAt != nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "beta"))?.attemptedAt == nil)
        await f.client.finishQuota(f.cpa.id + "/alpha", failure: .source)
        try await f.waitFor { !f.store.isRefreshing }
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "beta"))?.attemptedAt == nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "gamma"))?.attemptedAt == nil)
        // A fresh source failure must win over a stale list timestamp.
        f.records.mutate { $0.cpaLists[f.cpa.id]?.attemptedAt = Date(timeIntervalSince1970: 0) }
        let retry = f.store.refreshAll()
        #expect(!retry)
        #expect(await f.client.requestedQuotas() == ["cpa-a/alpha", "cpa-a/alpha"])
        #expect(await f.client.requestedLists() == [f.cpa.id])
    }

    @Test func disablingAQueuedAccountDoesNotStartItsRetryClock() async throws {
        let f = try SchedulingFixture()
        try await f.warmAccountCache(["alpha", "beta", "gamma"])
        let started = f.store.refreshAll()
        #expect(started)
        try await f.waitFor { await f.client.hasQuota("cpa-a/alpha") }
        f.store.toggleUsage(sourceID: f.cpa.id, accountID: "beta")
        await f.client.finishQuota("cpa-a/alpha")
        try await f.waitFor { await f.client.hasQuota("cpa-a/gamma") }
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "beta"))?.attemptedAt == nil)
        await f.client.finishQuota("cpa-a/gamma")
        try await f.waitFor { !f.store.isRefreshing }
        #expect(await f.client.requestedQuotas() == ["cpa-a/alpha", "cpa-a/alpha", "cpa-a/gamma"])
    }

    @Test func managementKeyChangeClearsOnlyItsSourceAttemptsAndFailures() throws {
        let f = try SchedulingFixture(cpaCount: 2)
        let now = Date()
        f.records.mutate { file in
            for source in [f.cpa, f.otherCPA] {
                var list = CPAAccountList(attemptedAt: now, error: "old management error")
                list.failedAt = now
                file.cpaLists[source.id] = list
                file.records[QuotaRecordStore.cpaKey(source.id, "alpha")] = QuotaRecord(attemptedAt: now, error: "old account error")
            }
        }
        try f.store.save(source: f.cpa, secret: "new-secret")
        #expect(f.records.file.cpaLists[f.cpa.id]?.failedAt == nil)
        #expect(f.records.file.cpaLists[f.cpa.id]?.attemptedAt == nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "alpha"))?.attemptedAt == nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "alpha"))?.error == nil)
        #expect(f.records.file.cpaLists[f.otherCPA.id]?.failedAt == now)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.otherCPA.id, "alpha"))?.attemptedAt == now)
        #expect(!f.store.isRefreshing)
    }

    @Test func externalKeyReloadAndSameKeySavePreserveUnchangedSources() throws {
        let f = try SchedulingFixture(cpaCount: 2, apiCount: 1)
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        f.records.mutate { file in
            for source in [f.cpa, f.otherCPA] {
                var list = CPAAccountList(attemptedAt: now, error: "old")
                list.failedAt = now
                file.cpaLists[source.id] = list
                file.records[QuotaRecordStore.cpaKey(source.id, "alpha")] = QuotaRecord(attemptedAt: now)
            }
            file.records[QuotaRecordStore.apiKey(f.api.id)] = QuotaRecord(error: "wrong key")
        }
        try f.store.save(source: f.otherCPA, secret: "test-secret")
        f.store.reloadFromDisk(changedSourceIDs: [f.cpa.id, f.api.id])
        #expect(f.records.file.cpaLists[f.cpa.id]?.failedAt == nil)
        #expect(f.records.file.cpaLists[f.otherCPA.id]?.failedAt == now)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.otherCPA.id, "alpha"))?.attemptedAt == now)
        #expect(f.records.record(QuotaRecordStore.apiKey(f.api.id))?.error == nil)
    }

    @Test func notificationDuringCachedRowQuerySchedulesTheRemainingDueAccounts() async throws {
        let f = try SchedulingFixture()
        try await f.warmAccountCache(["alpha", "beta", "gamma"])
        let started = f.store.refreshAccount(sourceID: f.cpa.id, accountID: "alpha")
        #expect(started)
        try await f.waitFor { await f.client.hasQuota("cpa-a/alpha") }
        f.store.refreshFromNotification(.cpa)
        try await f.waitFor { await f.client.hasQuota("cpa-a/beta") }
        #expect(f.records.file.sweeps?["cpa"] == nil)
        await f.client.finishQuota("cpa-a/beta")
        try await f.waitFor { await f.client.hasQuota("cpa-a/gamma") }
        await f.client.finishQuota("cpa-a/gamma")
        try await f.waitFor { !f.store.isQuerying(sourceID: f.cpa.id, accountID: "gamma") }
        #expect(f.records.file.sweeps?["cpa"] == nil)
        await f.client.finishQuota("cpa-a/alpha")
        try await f.waitFor { f.records.file.sweeps?["cpa"] != nil }
        #expect(await f.client.requestedQuotas() == ["cpa-a/alpha", "cpa-a/alpha", "cpa-a/beta", "cpa-a/gamma"])
    }

    @Test func apiConfigChangeKeepsOtherAPIAndCPAQueriesAlive() async throws {
        let f = try SchedulingFixture(apiCount: 2)
        await f.client.configure(f.cpa.id, accounts: ["alpha"])
        let cpaStarted = f.store.refreshAll()
        let apiStarted = f.store.refreshAllAPI()
        #expect(cpaStarted && apiStarted)
        try await f.waitFor { await f.client.hasQuota("cpa-a/alpha") }
        try await f.waitFor { await f.client.hasAPI(f.api.id) }
        try await f.waitFor { await f.client.hasAPI(f.otherAPI.id) }
        var changed = f.api
        changed.kind = .ollama
        try f.store.save(api: changed, secret: "test-secret")
        #expect(f.store.isQuerying(sourceID: f.cpa.id, accountID: "alpha"))
        #expect(f.store.querying.contains(QuotaRecordStore.apiKey(f.otherAPI.id)))
        #expect(!f.store.querying.contains(QuotaRecordStore.apiKey(f.api.id)))
        await f.client.finishAPI(f.api.id)
        await f.client.finishAPI(f.otherAPI.id)
        await f.client.finishQuota("cpa-a/alpha")
        try await f.waitFor { !f.store.isRefreshing && !f.store.isRefreshingAPI }
        #expect(f.records.record(QuotaRecordStore.apiKey(f.api.id)) == nil)
        #expect(f.records.record(QuotaRecordStore.apiKey(f.otherAPI.id))?.balance == 42)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "alpha"))?.plan == "fresh")
    }

    @Test func cpaAddressChangeKeepsOtherCPAAndAPIQueriesAlive() async throws {
        let f = try SchedulingFixture(cpaCount: 2, apiCount: 1)
        await f.client.configure(f.cpa.id, accounts: ["alpha"])
        await f.client.configure(f.otherCPA.id, accounts: ["beta"])
        let cpaStarted = f.store.refreshAll()
        let apiStarted = f.store.refreshAllAPI()
        #expect(cpaStarted && apiStarted)
        try await f.waitFor { await f.client.hasQuota("cpa-a/alpha") }
        try await f.waitFor { await f.client.hasQuota("cpa-b/beta") }
        try await f.waitFor { await f.client.hasAPI(f.api.id) }
        var changed = f.cpa
        changed.baseURL = "https://new.fake.invalid"
        try f.store.save(source: changed, secret: "test-secret")
        #expect(!f.store.isQuerying(sourceID: f.cpa.id, accountID: "alpha"))
        #expect(f.store.isQuerying(sourceID: f.otherCPA.id, accountID: "beta"))
        #expect(f.store.isRefreshingAPI)
        await f.client.finishQuota("cpa-a/alpha")
        await f.client.finishQuota("cpa-b/beta")
        await f.client.finishAPI(f.api.id)
        try await f.waitFor { !f.store.isRefreshing && !f.store.isRefreshingAPI }
        #expect(f.records.file.cpaLists[f.cpa.id] == nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.cpa.id, "alpha")) == nil)
        #expect(f.records.record(QuotaRecordStore.cpaKey(f.otherCPA.id, "beta"))?.plan == "fresh")
        #expect(f.records.record(QuotaRecordStore.apiKey(f.api.id))?.balance == 42)
    }

    @Test func correctedAPIKeyClearsOldErrorWithoutQueryingOrDiscardingBalance() throws {
        let f = try SchedulingFixture(cpaCount: 0, apiCount: 1)
        let key = QuotaRecordStore.apiKey(f.api.id)
        f.records.update(key) {
            $0.attemptedAt = Date()
            $0.fetchedAt = Date()
            $0.balance = 12.5
            $0.error = "wrong key"
        }
        try f.store.save(api: f.api, secret: "corrected-secret")
        #expect(f.records.record(key)?.error == nil)
        #expect(f.records.record(key)?.attemptedAt == nil)
        #expect(f.records.record(key)?.balance == 12.5)
        #expect(!f.store.isRefreshingAPI)
    }

    @Test func settingsDropOrderingAndPersistenceCoverCPAQuickAndAPI() throws {

        let f = try SchedulingFixture(cpaCount: 2, apiCount: 2)
        let quickA = QuickSource(id: "quick-a", name: "Quick A", url: "https://a.quick.invalid")
        let quickB = QuickSource(id: "quick-b", name: "Quick B", url: "https://b.quick.invalid")
        try f.store.save(quick: quickA, secret: "key-a")
        try f.store.save(quick: quickB, secret: "key-b")

        try f.store.reorderCPA([f.otherCPA.id, f.cpa.id])
        try f.store.reorderQuick([quickB.id, quickA.id])
        try f.store.reorderAPI([f.otherAPI.id, f.api.id])
        #expect(f.store.sources.map(\.id) == [f.otherCPA.id, f.cpa.id])
        #expect(f.store.quickSources.map(\.id) == [quickB.id, quickA.id])
        #expect(f.store.apiSources.map(\.id) == [f.otherAPI.id, f.api.id])
        #expect(f.manager.cpaSources().map(\.id) == [f.otherCPA.id, f.cpa.id])
        #expect(f.manager.quickSources().map(\.id) == [quickB.id, quickA.id])
        #expect(f.manager.apiSources().map(\.id) == [f.otherAPI.id, f.api.id])

        // An incomplete drop payload cannot discard configured entries.
        try f.store.reorderCPA([f.cpa.id])
        #expect(f.manager.cpaSources().map(\.id) == [f.otherCPA.id, f.cpa.id])
    }
}
