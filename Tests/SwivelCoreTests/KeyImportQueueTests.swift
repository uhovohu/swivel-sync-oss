import Foundation
import Testing
@testable import SwivelCore

private final class ImportTestSecrets: CPAStoreSecrets {
    var values: [String: String] = [:]
    func invalidate() {}
    func secret(for id: String) throws -> String { values[id] ?? "" }
    func set(_ secret: String?, for id: String) throws { values[id] = secret }
}

/// Behaves like SecretStore: one stored item, cached until invalidated.
private final class CachingTestSecrets: CPAStoreSecrets {
    var stored: [String: String] = [:]
    private var cache: [String: String]?
    private(set) var secretReads = 0
    private(set) var itemReads = 0
    private(set) var itemWrites = 0
    func invalidate() { cache = nil }
    func secret(for id: String) throws -> String {
        secretReads += 1
        if cache == nil { itemReads += 1; cache = stored }
        return cache?[id] ?? ""
    }
    func set(_ secret: String?, for id: String) throws {
        itemWrites += 1
        stored[id] = secret
        cache = stored
    }
}

@Suite("Key import handoff")
struct KeyImportQueueTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("swivel-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A real on-disk layout (state + quota files under Library/Application Support)
    /// with a store wired to the given secrets, as the app constructs it.
    @MainActor
    private func makeStore(secrets: any CPAStoreSecrets) throws -> (root: URL, manager: ProfileManager, records: QuotaRecordStore, store: CPAStore) {
        let home = try fixture()
        let root = home.appendingPathComponent("Library/Application Support/Swivel")
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: root.appendingPathComponent("quota-records.json"))
        let store = CPAStore(manager: manager, secrets: secrets, records: records)
        return (root, manager, records, store)
    }

    @Test func cliOnlyQueuesConfigurationAndPreservesStateAndQuota() throws {
        let root = try fixture()
        let state = Data(#"{"active":"work","apiSources":[{"id":"existing","kind":"deepseek","name":"test"}]}"#.utf8)
        let quota = Data(#"{"records":{"claude/work":{"plan":"keep"}}}"#.utf8)
        try state.write(to: root.appendingPathComponent("state.json"))
        try quota.write(to: root.appendingPathComponent("quota-records.json"))
        var keys = ["existing": "old-secret"]
        let queue = KeyImportQueue(root: root)
        let request = try queue.submit(.api(kind: .deepseek, name: "test", day: nil, amount: nil), secret: "new-secret",
                                       readSecret: { keys[$0] ?? "" }, writeSecret: { keys[$0] = $1 })
        #expect(request.sourceID == "existing")
        #expect(request.keyChanged)
        #expect(keys["existing"] == "new-secret")
        #expect(try Data(contentsOf: root.appendingPathComponent("state.json")) == state)
        #expect(try Data(contentsOf: root.appendingPathComponent("quota-records.json")) == quota)
        let raw = try String(contentsOf: root.appendingPathComponent("key-import-requests.json"), encoding: .utf8)
        #expect(!raw.contains("new-secret"))
        var applied: [KeyImportRequest] = []
        try queue.drain { applied.append($0) }
        #expect(applied == [request])
        #expect(try queue.pending().isEmpty)
        try queue.drain { _ in Issue.record("A consumed request was replayed") }
    }

    @Test func failureKeepsUnappliedRequestsAndKeychainFailureUnpublishes() throws {
        struct Failure: Error {}
        let queue = KeyImportQueue(root: try fixture())
        #expect(throws: Failure.self) {
            try queue.submit(.cpa(name: "test", url: "https://test.invalid"), secret: "key",
                             readSecret: { _ in "" }, writeSecret: { _, _ in throw Failure() })
        }
        #expect(try queue.pending().isEmpty)
        let request = try queue.submit(.cpa(name: "test", url: "https://test.invalid"), secret: "key",
                                       readSecret: { _ in "" }, writeSecret: { _, _ in })
        #expect(throws: Failure.self) { try queue.drain { _ in throw Failure() } }
        #expect(try queue.pending() == [request])
    }

    @Test func invalidConfigurationNeverWritesKey() throws {
        let queue = KeyImportQueue(root: try fixture())
        #expect(throws: KeyImport.UsageError.self) {
            try queue.submit(.cpa(name: "test", url: "http://test.invalid"), secret: "key",
                             readSecret: { _ in "" }, writeSecret: { _, _ in Issue.record("Invalid input wrote a key") })
        }
        #expect(try queue.pending().isEmpty)
    }

    @Test @MainActor func emptyInputUpdatesSettingsWithoutAccessingKeys() throws {
        let secrets = CachingTestSecrets()
        let (root, manager, _, store) = try makeStore(secrets: secrets)
        let cpa = CPASource(id: "cpa-test", name: "test", baseURL: "https://old.invalid")
        let api = APISource(id: "api-test", kind: .openAI, name: "test", grantDay: 1, grantAmount: 10)
        try store.save(source: cpa, secret: "cpa-key")
        try store.save(api: api, secret: "api-key")
        let reads = secrets.secretReads
        let writes = secrets.itemWrites
        let queue = KeyImportQueue(root: root)
        let cpaUpdate = try queue.submit(.cpa(name: "test", url: "https://new.invalid"), secret: "",
                                         readSecret: { try secrets.secret(for: $0) },
                                         writeSecret: { try secrets.set($1, for: $0) })
        let apiUpdate = try queue.submit(.api(kind: .openAI, name: "test", day: 2, amount: 20, cpaUpstream: "upstream"),
                                         secret: " \n", readSecret: { try secrets.secret(for: $0) },
                                         writeSecret: { try secrets.set($1, for: $0) })
        #expect(!cpaUpdate.keyChanged)
        #expect(!apiUpdate.keyChanged)
        try KeyImport.applyPending(to: store, root: root)
        #expect(secrets.secretReads == reads)
        #expect(secrets.itemWrites == writes)
        #expect(secrets.stored == [cpa.id: "cpa-key", api.id: "api-key"])
        #expect(manager.cpaSources() == [CPASource(id: cpa.id, name: "test", baseURL: "https://new.invalid")])
        #expect(manager.apiSources() == [APISource(id: api.id, kind: .openAI, name: "test",
                                                   grantDay: 2, grantAmount: 20,
                                                   cpaBilling: [CPABillingRef(cpa: cpa.id, match: "upstream")])])
        #expect(try queue.pending().isEmpty)
    }

    @Test func emptyInputRejectsNewEntries() throws {
        let queue = KeyImportQueue(root: try fixture())
        let targets: [KeyImport.Target] = [
            .cpa(name: "new", url: "https://new.invalid"),
            .quick(name: "new", url: "https://quick.invalid/query"),
            .api(kind: .openAI, name: "new", day: 1, amount: 10),
        ]
        for target in targets {
            #expect {
                try queue.submit(target, secret: "", readSecret: { _ in
                    Issue.record("Empty input read a key")
                    return ""
                }, writeSecret: { _, _ in Issue.record("Empty input wrote a key") })
            } throws: { $0.localizedDescription == "请填写密钥。" }
        }
        #expect(try queue.pending().isEmpty)
    }

    @Test @MainActor func quickImportsAndUpdatesByName() throws {
        let secrets = ImportTestSecrets()
        let (root, _, _, store) = try makeStore(secrets: secrets)
        let queue = KeyImportQueue(root: root)
        func submit(_ address: String, key: String) throws -> KeyImportRequest {
            let target = try KeyImport.parse(["quick", "Quick Test", address])
            return try queue.submit(target, secret: key, readSecret: { try secrets.secret(for: $0) },
                                    writeSecret: { try secrets.set($1, for: $0) })
        }
        let initial = try submit("https://quick.invalid/first", key: "fixture")
        let address = "https://quick.invalid/cached/?scope=all"
        let update = try submit(address, key: "")
        #expect(update.sourceID == initial.sourceID)
        #expect(update.preserveKey == true)
        try KeyImport.applyPending(to: store, root: root)
        #expect(store.quickSources == [QuickSource(id: initial.sourceID, name: "Quick Test", url: address)])
        #expect(secrets.values[initial.sourceID] == "fixture")
        #expect(try queue.pending().isEmpty)
        #expect(!store.isRefreshing)
    }

    @Test @MainActor func geminiOnlyResetsBillingStartOnABalanceUpdate() throws {
        let secrets = CachingTestSecrets()
        let (root, manager, _, store) = try makeStore(secrets: secrets)
        let settings = CPASettingsModel(store: store, section: .api, importRoot: root)
        let queue = KeyImportQueue(root: root)
        let cpas = ["first", "second"].map { CPASource(id: $0, name: $0, baseURL: "https://\($0).invalid") }
        try manager.setStateValue("cpaSources", JSONSerialization.jsonObject(with: JSONEncoder().encode(cpas)))
        let refs = cpas.map { CPABillingRef(cpa: $0.id, match: "custom") }
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func submit(_ args: [String], at now: Date) throws {
            _ = try queue.submit(KeyImport.parse(["api", "gemini", "Studio"] + args), secret: "",
                                 readSecret: { try secrets.secret(for: $0) },
                                 writeSecret: { try secrets.set($1, for: $0) }, now: now)
        }

        #expect(throws: KeyImport.UsageError.self) { try submit([], at: start) }
        try submit(["--balance", "73.84", "--expires", "2027-01-31"], at: start)
        try submit(["--cpa-upstream", "custom"], at: start.addingTimeInterval(60))
        try KeyImport.applyPending(to: store, root: root)
        var source = try #require(manager.apiSources().first)
        #expect(source.balance == 73.84)
        #expect(source.balanceSetAt == start)
        #expect(source.cpaBilling == refs)
        #expect(source.expiresAt == APISource.parseExpiryDate("2027-01-31"))

        let next = start.addingTimeInterval(120)
        try submit(["--balance", "73.84"], at: next)
        try KeyImport.applyPending(to: store, root: root)
        source = try #require(manager.apiSources().first)
        #expect(source.balanceSetAt == next)
        #expect(source.cpaBilling == refs)

        source.expiresAt = nil
        source.cpaBilling = []
        try settings.save(api: source, secret: nil)
        source = try #require(manager.apiSources().first)
        #expect(source.balanceSetAt == next)
        #expect(source.expiresAt == nil)
        #expect(source.cpaBilling.isEmpty)

        source.balance = 42
        let editTime = Date()
        try settings.save(api: source, secret: nil)
        let updated = try #require(manager.apiSources().first)
        #expect(updated.balance == 42)
        let updatedStart = try #require(updated.balanceSetAt)
        #expect(updatedStart >= editTime)
        #expect(updatedStart != next)
        settings.reload()
        #expect(secrets.secretReads == 0)
        #expect(secrets.itemWrites == 0)
    }

    @Test @MainActor func exaRequiresBothAmountsAndPreservesMonthlyGrantOnUpdate() throws {
        let secrets = CachingTestSecrets()
        let (root, manager, _, store) = try makeStore(secrets: secrets)
        let queue = KeyImportQueue(root: root)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func submit(_ args: [String], at now: Date) throws {
            _ = try queue.submit(KeyImport.parse(["api", "exa", "Exa"] + args), secret: "",
                                 readSecret: { try secrets.secret(for: $0) },
                                 writeSecret: { try secrets.set($1, for: $0) }, now: now)
        }

        #expect(throws: KeyImport.UsageError.self) { try submit(["--balance", "12.5"], at: start) }
        #expect(throws: KeyImport.UsageError.self) { try submit(["--amount", "10"], at: start) }

        try submit(["--balance", "12.5", "--amount", "10"], at: start)
        try KeyImport.applyPending(to: store, root: root)
        var source = try #require(manager.apiSources().first)
        #expect(source.balance == 12.5)
        #expect(source.grantAmount == 10)
        #expect(source.balanceSetAt == start)
        #expect(source.expiresAt == nil)

        let next = start.addingTimeInterval(120)
        try submit(["--balance", "15"], at: next)
        try KeyImport.applyPending(to: store, root: root)
        source = try #require(manager.apiSources().first)
        #expect(source.balance == 15)
        #expect(source.grantAmount == 10)
        #expect(source.balanceSetAt == next)

        try submit(["--amount", "20"], at: next.addingTimeInterval(120))
        try KeyImport.applyPending(to: store, root: root)
        source = try #require(manager.apiSources().first)
        #expect(source.balance == 15)
        #expect(source.grantAmount == 20)
        #expect(source.balanceSetAt == next)
        #expect(secrets.secretReads == 0)
        #expect(secrets.itemWrites == 0)
    }

    @Test func stateMigratesLegacyUpstreamsToTheExistingCPAIDs() throws {
        let manager = ProfileManager(home: try fixture())
        let cpas = ["first", "second"].map { CPASource(id: $0, name: $0, baseURL: "https://\($0).invalid") }
        try manager.setStateValue("cpaSources", JSONSerialization.jsonObject(with: JSONEncoder().encode(cpas)))
        try manager.setStateValue("apiSources", [
            ["id": "o", "kind": "openAI", "name": "OpenAI", "cpaUpstream": " upstream "],
            ["id": "c", "kind": "claudeGrant", "name": "Claude", "cpaUpstream": "claude"],
            ["id": "g", "kind": "gemini", "name": "Gemini", "cpaUpstream": "gemini-paid"],
            ["id": "n", "kind": "gemini", "name": "No upstream"],
            ["id": "e", "kind": "gemini", "name": "Explicitly empty", "cpaUpstream": "stale", "cpaBilling": []],
        ] as [[String: Any]])
        let before = manager.apiSources()
        #expect(before.map(\.cpaBilling) == ["upstream", "claude", "gemini-paid"].map { name in
            cpas.map { CPABillingRef(cpa: $0.id, match: name) }
        } + [[], []])
        let replacement = CPASource(id: "new", name: "new", baseURL: "https://new.invalid")
        try manager.setStateValue("cpaSources", JSONSerialization.jsonObject(with: JSONEncoder().encode([replacement])))
        #expect(manager.apiSources() == before)
    }

    @Test @MainActor func appAppliesImportAndRefreshesSettings() throws {
        let secrets = ImportTestSecrets()
        let (root, manager, records, store) = try makeStore(secrets: secrets)
        let source = APISource(id: "api-test", kind: .deepseek, name: "test")
        try store.save(api: source, secret: "old-key")
        try manager.setStateValue("activeProfile", "keep-current-profile")
        records.mutate {
            $0.records[QuotaRecordStore.apiKey(source.id)] = QuotaRecord(error: "old error", balance: 42)
            $0.records["claude/untouched"] = QuotaRecord(plan: "keep-plan")
        }
        let model = CPASettingsModel(store: store, section: .api, importRoot: root)
        #expect(model.secrets[source.id] == "old-key")
        var draft = CPASettingsAPIDraft(source: source, secret: "editing")
        draft.name = "unsaved"
        let queue = KeyImportQueue(root: root)
        _ = try queue.submit(.api(kind: .deepseek, name: "test", day: nil, amount: nil), secret: "new-key",
                             readSecret: { try secrets.secret(for: $0) },
                             writeSecret: { try secrets.set($1, for: $0) })
        try KeyImport.applyPending(to: store, root: root)
        model.reload()
        #expect(model.secrets[source.id] == "new-key")
        #expect(draft.name == "unsaved" && draft.secret == "editing")
        #expect(records.record(QuotaRecordStore.apiKey(source.id))?.error == nil)
        #expect(records.record(QuotaRecordStore.apiKey(source.id))?.balance == 42)
        #expect(records.record("claude/untouched")?.plan == "keep-plan")
        #expect(manager.activeProfile() == "keep-current-profile")
        #expect(try queue.pending().isEmpty)
    }

    @Test @MainActor func settingsReloadReadsSharedKeychainItemOnce() throws {
        let secrets = CachingTestSecrets()
        let (root, _, _, store) = try makeStore(secrets: secrets)
        for index in 0..<3 {
            try store.save(api: APISource(id: "api-\(index)", kind: .deepseek, name: "test \(index)"), secret: "key-\(index)")
        }
        let before = secrets.itemReads
        let model = CPASettingsModel(store: store, section: .api, importRoot: root)
        #expect(secrets.itemReads == before + 1)
        #expect(model.secrets == ["api-0": "key-0", "api-1": "key-1", "api-2": "key-2"])
        // Another process changes one key; the next reload sees it with one read.
        secrets.stored["api-1"] = "cli-key"
        model.reload()
        #expect(secrets.itemReads == before + 2)
        #expect(model.secrets["api-1"] == "cli-key")
    }
}
