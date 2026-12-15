import Combine
import Foundation
import Testing
@testable import SwivelCore

@Suite("Local OAuth")
struct LocalLoginTests {
    private let plain = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test","expiry":"2026-11-22T12:00:00Z"}"#.utf8)

    @Test func groupedAgyUsage() throws {
        let output = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 1,
                      "reset_time": "2026-12-20T04:59:06Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1,
                      "reset_time": "2026-12-14T02:16:13Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 1
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1
                    }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let quota = try CPAQuotaClient().parseAgyUsage(output)
        #expect(quota.plan == nil)
        #expect(quota.groups.map(\.name) == ["Gemini Models", "Claude and GPT models"])
        for group in quota.groups {
            #expect(group.buckets.map(\.window) == ["weekly", "five_hour"])
            #expect(group.buckets.map(\.remainingFraction) == [1, 1])
        }
        let gemini = try #require(quota.groups.first)
        let formatter = ISO8601DateFormatter()
        #expect(gemini.buckets.map(\.resetTime) == [formatter.date(from: "2026-12-20T04:59:06Z"),
                                                   formatter.date(from: "2026-12-14T02:16:13Z")])
        let claude = try #require(quota.groups.last)
        #expect(claude.buckets.allSatisfy { $0.resetTime == nil })
    }

    @Test func failedAgyUsage() {
        let output = Data(#"{"status":"ERROR","response":"Please sign in"}"#.utf8)
        let error = #expect(throws: AgyUsageError.self) { try CPAQuotaClient().parseAgyUsage(output) }
        #expect(error?.localizedDescription.contains("Please sign in") == true)
    }

    @Test func plainJSON() throws {
        let credential = try LocalOAuthCredential.decode(plain)
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(credential.access.expiry == ISO8601DateFormatter().date(from: "2026-11-22T12:00:00Z"))
    }

    @Test func goKeyringBase64WithGoTimestamp() throws {
        let json = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test","expiry":"2026-11-22T20:00:00.125123456+08:00"}"#.utf8)
        let wrapped = Data(("go-keyring-base64:" + json.base64EncodedString()).utf8)
        let credential = try LocalOAuthCredential.decode(wrapped)
        let base = try #require(ISO8601DateFormatter().date(from: "2026-11-22T12:00:00Z"))
        let expiry = try #require(credential.access.expiry)
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(abs(expiry.timeIntervalSince(base) - 0.125) < 0.001)
    }

    @Test func agyEnvelope() throws {
        let json = Data(#"{"token":{"access_token":"access-for-test","token_type":"Bearer","refresh_token":"refresh-for-test","expiry":"2026-11-22T21:03:18.244168+08:00","expires_in":3599},"auth_method":"consumer","id_token_email":"person@example.com"}"#.utf8)
        let credential = try LocalOAuthCredential.decode(Data(("go-keyring-base64:" + json.base64EncodedString()).utf8))
        #expect(credential.access.value == "access-for-test")
        #expect(credential.refreshToken == "refresh-for-test")
        #expect(credential.email == "person@example.com")
        #expect(credential.access.expiry != nil)
    }

    @Test func invalidCredential() {
        #expect(throws: (any Error).self) {
            try LocalOAuthCredential.decode(Data("go-keyring-base64:???".utf8))
        }
        #expect(throws: (any Error).self) {
            try LocalOAuthCredential.decode(Data(#"{"access_token":"access-for-test","refresh_token":""}"#.utf8))
        }
    }

    @Test func expiredOrNearExpiry() {
        let now = Date(timeIntervalSince1970: 1_000)
        for seconds in [-1.0, 0, 59, 60, 61] {
            let token = LocalAccessToken(value: "token-for-test", expiry: now.addingTimeInterval(seconds))
            #expect(token.needsRefresh(at: now) == (seconds <= 60))
        }
        #expect(LocalAccessToken(value: "token-for-test", expiry: nil).needsRefresh(at: now))
    }

    @Test func preparesProject() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalPreparationURLProtocol.self]
        let client = CPAQuotaClient(session: URLSession(configuration: configuration))
        let login = LocalLogin(id: "agy:test", name: "Test", kind: "antigravity",
                               isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })
        let prepared = try await login.prepare(token: "token-for-test", client: client)
        #expect(prepared.projectID == "fixture-project")
        #expect(prepared.planType == "Ultra")
    }

    @Test func agyPlanPrefersPaidTier() {
        let reply: [String: Any] = [
            "paidTier": ["id": "g1-pro-tier", "name": "Google AI Pro"],
            "currentTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]
        ]
        #expect(LocalLogin.agyPlan(reply) == "Pro")
    }

    @Test func agyPlanMapsKnownTiers() {
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"]]) == "Ultra")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "custom", "name": "Google AI Pro"]]) == "Pro")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "free-tier", "name": "Google AI"]]) == "Free")
    }

    @Test func agyPlanUsesUnknownTierName() {
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "standard-tier", "name": "Google AI Standard"]]) == "Standard")
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "custom-tier", "name": "Custom Plan"]]) == "Custom Plan")
    }

    @Test func agyPlanHandlesMissingFields() {
        #expect(LocalLogin.agyPlan([:]) == nil)
        #expect(LocalLogin.agyPlan(["currentTier": ["id": "standard-tier"]]) == nil)
        #expect(LocalLogin.agyPlan(["currentTier": ["name": "Google AI Ultra"]]) == "Ultra")
        #expect(LocalLogin.agyPlan([
            "paidTier": ["id": "standard-tier"],
            "currentTier": ["id": "g1-pro-tier", "name": "Google AI Pro"]
        ]) == "Pro")
    }

    @Test func agyHomesAreFoldersWithTheirOwnKeychain() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-homes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["work", "alt"] {
            let keychains = root.appendingPathComponent("\(name)/Library/Keychains")
            try FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true)
            try Data().write(to: keychains.appendingPathComponent("login.keychain-db"))
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("stray"), withIntermediateDirectories: true)
        #expect(LocalLogin.agyHomes(in: root).map(\.name) == ["alt", "work"])
        #expect(LocalLogin.agyHomes(in: root.appendingPathComponent("missing")).isEmpty)
    }

    @Test func agyHomesAlsoCountFoldersWithOnlyTheLoginFile() throws {
        let root = temporaryHome()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLoginFile(home: root.appendingPathComponent("filed"), envelope("file@example.com"))
        let keychains = root.appendingPathComponent("chained/Library/Keychains")
        try FileManager.default.createDirectory(at: keychains, withIntermediateDirectories: true)
        try Data().write(to: keychains.appendingPathComponent("login.keychain-db"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("stray/.gemini"), withIntermediateDirectories: true)
        #expect(LocalLogin.agyHomes(in: root).map(\.name) == ["chained", "filed"])
    }

    @Test func loginFileWinsWithoutTouchingTheKeychain() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLoginFile(home: home, envelope("file@example.com"))
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        #expect(try source.read().email == "file@example.com")
        #expect(keychain.calls == 0)
    }

    @Test func keychainStillReadWithoutTheFile() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        #expect(try source.read().email == "keychain@example.com")
        #expect(!AgyLoginSource(home: home, keychain: FakeKeychain(data: nil)).isPresent())
    }

    @Test func brokenLoginFileIsAnErrorNotAFallback() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLoginFile(home: home, Data("{not json".utf8))
        let keychain = FakeKeychain(data: Data(("go-keyring-base64:" + envelope("keychain@example.com").base64EncodedString()).utf8))
        let source = AgyLoginSource(home: home, keychain: keychain)
        #expect(source.isPresent())
        let error = #expect(throws: (any Error).self) { try source.read() }
        #expect(error?.localizedDescription.contains("登录文件格式不正确") == true)
        #expect(keychain.calls == 0)
    }

    @Test func subaccountDiscoveryReadsEmail() {
        let subaccount = LoginCallCounter()
        let login = LocalLogin(id: "agy:work", name: "Work", kind: "antigravity",
                               isPresent: { subaccount.present() }, read: { try subaccount.read(email: "work@example.com") })

        let detected = LocalLogin.detect([login])
        #expect(detected["agy:work"]! == "work@example.com")
        #expect(subaccount.readCalls == 1)
    }

    @Test @MainActor func loadingDropsMainLoginSelectionAndRecord() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(
            home: home,
            keychainReader: { "test-key" },
            claudeApp: ClaudeAppHooks(isRunning: { false }, quitAndWait: { _ in true }, launch: {})
        )
        let main = LocalLoginSelection(id: "agy", name: "main@example.com", kind: "antigravity")
        let work = LocalLoginSelection(id: "agy:work", name: "work@example.com", kind: "antigravity")
        try manager.saveLocalLogins([main, work])
        let recordsURL = home.appendingPathComponent("Library/Application Support/Swivel/quota-records.json")
        let records = QuotaRecordStore(url: recordsURL)
        records.update("local/agy") { $0.plan = "Pro" }
        records.update("local/agy:work") { $0.plan = "Ultra" }
        let login = LocalLogin(id: work.id, name: "Work", kind: work.kind,
                               isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })

        let store = LocalQuotaStore(manager: manager, records: records, logins: [login])

        #expect(store.selections.map(\.id) == [work.id])
        #expect(manager.localLogins().map(\.id) == [work.id])
        #expect(records.record("local/agy") == nil)
        #expect(records.record("local/agy:work")?.plan == "Ultra")
        records.flush()
        let reloaded = QuotaRecordStore(url: recordsURL)
        #expect(reloaded.record("local/agy") == nil)
        #expect(reloaded.record("local/agy:work")?.plan == "Ultra")
    }

    @Test @MainActor func legacySelectionMigratesAndFlagsRoundTripIndependently() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let logins = ["work", "other"].map { name in
            LocalLogin(id: "agy:" + name, name: name, kind: "antigravity",
                       isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })
        }
        let id = logins[0].id
        try manager.setStateValue("localLogins", [["id": id, "name": "work", "kind": "antigravity", "plan": "Pro"]])
        let store = LocalQuotaStore(manager: manager, records: records, logins: logins)
        #expect(store.isVisible(id) && store.isUsageEnabled(id))
        #expect(!store.isVisible(logins[1].id) && !store.isUsageEnabled(logins[1].id))
        try store.update(id, visible: true, query: false)
        #expect(store.accounts.first?.plan == "Pro")
        #expect(!store.refreshAll())
        try store.update(id, visible: false, query: true)
        let next = LocalQuotaStore(manager: manager, records: records, logins: logins)
        #expect(next.accounts.isEmpty && next.isUsageEnabled(id))
        try next.update(id, visible: false, query: false)
        #expect(manager.localLogins().isEmpty && !next.isEnabled(id))
    }

    @Test @MainActor func unmanagedLoginDetailsPersist() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let login = LocalLogin(id: "agy:work", name: "work", kind: "antigravity",
                               isPresent: { true }, read: { throw URLError(.fileDoesNotExist) })
        let store = LocalQuotaStore(manager: manager, records: records, logins: [login])
        store.setDisplayName(" 工作 账号 ", for: login.id)
        store.setPlan("Ultra", for: login.id)
        #expect(manager.localLoginDetails().isEmpty)
        store.flushDetails()
        #expect(manager.localLogins().isEmpty)
        try manager.saveLocalLogins([LocalLoginSelection(id: login.id, name: "work@example.invalid", kind: login.kind)])
        let next = LocalQuotaStore(manager: manager, records: records, logins: [login])
        #expect(next.accounts.first?.displayName == "工作 账号")
        #expect(next.accounts.first?.email == "work@example.invalid")
        #expect(next.accounts.first?.plan == "Ultra")
        try next.update(login.id, visible: true, query: false)
        try next.didRelogin(login.id, email: "updated@example.invalid")
        #expect(next.accounts.first?.email == "updated@example.invalid")
        #expect(!next.isUsageEnabled(login.id) && !next.isRefreshing)
        try next.update(login.id, visible: false, query: false)
        try next.didRelogin(login.id, email: "other@example.invalid")
        #expect(!next.isEnabled(login.id) && next.account(for: login) == "other@example.invalid")
        let reloaded = LocalQuotaStore(manager: manager, records: records, logins: [login])
        #expect(reloaded.displayName(for: login.id) == " 工作 账号 ")
        #expect(reloaded.plan(for: login.id) == "Ultra")
        reloaded.setDisplayName("  ", for: login.id)
        reloaded.flushDetails()
        #expect(manager.localLoginDetails()[login.id] == LocalLoginDetails(plan: "Ultra"))
        reloaded.setPlan("", for: login.id)
        reloaded.flushDetails()
        #expect(manager.localLoginDetails().isEmpty)
    }

    @Test @MainActor func delayedDetailsRetryAfterFailure() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let store = LocalQuotaStore(manager: manager, records: QuotaRecordStore(url: home.appendingPathComponent("records")), logins: [])
        let state = home.appendingPathComponent("Library/Application Support/Swivel/state.json")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        for text in ["gong", "工", "工作"] { store.setDisplayName(text, for: "work") }
        store.setPlan("Ultra", for: "work")
        #expect(store.detailsError == nil)
        try await waitUntil { store.detailsError != nil }
        #expect(store.displayName(for: "work") == "工作")
        try FileManager.default.removeItem(at: state)
        store.flushDetails()
        #expect(store.detailsError == nil)
        #expect(manager.localLoginDetails()["work"] == LocalLoginDetails(displayName: "工作", plan: "Ultra"))
    }

    @Test @MainActor func recordChangesStayInTheirStore() {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records"))
        let local = LocalQuotaStore(manager: manager, records: records, logins: [])
        let remote = CPAStore(manager: manager, records: records)
        var localCount = 0, remoteCount = 0
        let subscriptions = [local.objectWillChange.sink { localCount += 1 }, remote.objectWillChange.sink { remoteCount += 1 }]
        defer { withExtendedLifetime(subscriptions) {}; records.flush() }
        records.update("claude/test") { $0.error = "offline" }
        #expect(localCount == 0 && remoteCount == 0)
        records.markAttempt(["local/test"])
        #expect(localCount == 1 && remoteCount == 0)
        records.mutate { $0.updateQuickList("test") { $0.error = "offline" } }
        #expect(localCount == 1 && remoteCount == 1)
    }

    @Test @MainActor func staleDiscoveryCannotReplaceLatestLogin() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records"))
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let first = DispatchSemaphore(value: 1)
        let store = LocalQuotaStore(manager: manager, records: records) {
            let old = first.wait(timeout: .now()) == .success
            if old {
                started.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
            return [LocalLogin(id: old ? "old" : "new", name: "test", kind: "test", isPresent: { true },
                               read: { throw URLError(.cancelled) })]
        }
        let stale = store.discover()
        try await waitUntil { started.wait(timeout: .now()) == .success }
        await store.discover()?.value
        resume.signal()
        await stale?.value
        first.signal()
        #expect(store.logins.map(\.id) == ["new"])
        #expect(Set(store.detected.keys) == ["new"])
    }

    @Test @MainActor func registryReadOncePerSweep() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records"))
        let counter = LoginCallCounter()
        let entries = ["one", "two"].map { LocalLogin(id: $0, name: $0, kind: "test", isPresent: { false }, read: { throw URLError(.cancelled) }) }
        try manager.saveLocalLogins(entries.map { LocalLoginSelection(id: $0.id, name: $0.name, kind: $0.kind) })
        let store = LocalQuotaStore(manager: manager, records: records) {
            #expect(!Thread.isMainThread)
            _ = counter.present()
            return entries
        }
        try await waitUntil { store.logins.count == 2 }
        store.refreshFromNotification()
        try await waitUntil { !store.isRefreshing }
        #expect(counter.presentCalls == 2)
        records.flush()
    }

    @Test func migrateLoginPlansOnce() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        try manager.saveLocalLoginDetails(["agy:work": LocalLoginDetails(displayName: "工作"),
                                           "agy:other": LocalLoginDetails(plan: "Ultra")])
        try manager.setStateValue("localLogins", ["work", "other"].map { name in
            ["id": "agy:\(name)", "name": name, "kind": "antigravity", "plan": "Pro"]
        })
        let migrated = manager.localLoginDetails()
        #expect(migrated["agy:work"] == LocalLoginDetails(displayName: "工作", plan: "Pro"))
        #expect(migrated["agy:other"]?.plan == "Ultra")
        #expect(manager.localLogins().count == 2)
        try manager.saveLocalLoginDetails([:])
        #expect(manager.localLoginDetails().isEmpty)
    }

    @Test func retryBoundary() {
        let now = Date()
        #expect(QuotaRecordStore.isDue(since: nil, now: now))
        #expect(!QuotaRecordStore.isDue(since: now.addingTimeInterval(-179.9), now: now))
        #expect(QuotaRecordStore.isDue(since: now.addingTimeInterval(-180), now: now))
    }

    @Test @MainActor func cancellationBeforeLocalAdmissionDoesNotStartCooldown() async throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let logins = ["one", "two", "three"].map { name in
            LocalLogin(id: name, name: name, kind: "antigravity", isPresent: { false },
                       read: { throw URLError(.fileDoesNotExist) })
        }
        try manager.saveLocalLogins(logins.map { LocalLoginSelection(id: $0.id, name: $0.name, kind: $0.kind) })
        let store = LocalQuotaStore(manager: manager, records: records, logins: logins)
        store.refreshFromNotification()
        try store.disable("three")
        try await waitUntil { !store.isRefreshing }
        records.flush()
        #expect(records.isDue("local/three"))
        #expect(!records.isDue("local/one"))
        #expect(records.record("local/one")?.attemptedAt == records.record("local/two")?.attemptedAt)
        #expect(records.file.sweeps?["local"] != nil)
    }

    @Test @MainActor func localFailuresRespectCooldown() async throws {
        let home = temporaryHome()
        let manager = ProfileManager(home: home)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let logins = [true, false].map { present in
            LocalLogin(id: "agy:\(present)", name: "Test", kind: "antigravity",
                       isPresent: { present }, read: { throw URLError(.fileDoesNotExist) })
        }
        try manager.saveLocalLogins(logins.map { LocalLoginSelection(id: $0.id, name: $0.name, kind: $0.kind) })
        let store = LocalQuotaStore(manager: manager, records: records, logins: logins)
        store.refreshFromNotification()
        try await waitUntil { !store.isRefreshing }
        for login in logins {
            let key = QuotaRecordStore.localKey(login.id)
            #expect(records.record(key)?.error != nil)
            #expect(!records.isDue(key))
            #expect(!store.refresh(login.id))
        }
        #expect(!store.refreshAll())
        try store.disable(logins[0].id)
        await #expect(throws: URLError.self) { try await store.enable(logins[0]) }
        #expect(!store.isAuthorizing)
    }

    @Test @MainActor func loginProcessOutcomes() async throws {
        let adder = AgyAccountAdder()
        var successes = 0
        for outcome in ["echo OK test", "echo FAIL rejected", "kill -9 $$", "exit 1", "cancel"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "echo URL https://example.invalid; read -r code || exit 1; \(outcome)"]
            adder.run(process) { email in
                #expect(email == "test")
                successes += 1
            }
            try await waitUntil { adder.phase == .waiting }
            #expect(adder.url?.absoluteString == "https://example.invalid")
            if outcome == "cancel" {
                adder.cancel()
                #expect(adder.phase == .idle)
            } else {
                adder.code = "test"
                adder.submitCode()
                #expect(adder.phase == .submitting)
                #expect(adder.isBusy)
                try await waitUntil { !adder.isBusy }
                if outcome == "echo OK test" { #expect(adder.phase == .idle) }
                else if case .failed = adder.phase {} else { Issue.record("Expected login failure") }
            }
            #expect(adder.url == nil)
            #expect(successes == 1)
        }
    }

    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    private func temporaryHome() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-home-\(UUID().uuidString)")
    }

    private func envelope(_ email: String) -> Data {
        Data(#"{"token":{"access_token":"access-for-test","token_type":"Bearer","refresh_token":"refresh-for-test","expiry":"2026-11-22T21:03:18.244168+08:00","expires_in":3599},"auth_method":"consumer","id_token_email":"\#(email)"}"#.utf8)
    }

    private func writeLoginFile(home: URL, _ data: Data) throws {
        let file = home.appendingPathComponent(AgyLoginSource.filePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
}

private final class LoginCallCounter: @unchecked Sendable {
    private(set) var presentCalls = 0
    private(set) var readCalls = 0

    func present() -> Bool {
        presentCalls += 1
        return true
    }

    func read(email: String) throws -> LocalOAuthCredential {
        readCalls += 1
        let data = Data(#"{"access_token":"access-for-test","refresh_token":"refresh-for-test"}"#.utf8)
        var credential = try LocalOAuthCredential.decode(data)
        credential.email = email
        return credential
    }
}

/// Stands in for a keychain item and counts every access.
private final class FakeKeychain: LocalCredentialSource, @unchecked Sendable {
    let data: Data?
    private(set) var calls = 0
    init(data: Data?) { self.data = data }

    func isPresent() -> Bool { calls += 1; return data != nil }
    func read() throws -> Data {
        calls += 1
        guard let data else { throw URLError(.fileDoesNotExist) }
        return data
    }
}

private final class LocalPreparationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization == "Bearer token-for-test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let status: Int
        let body: String
        switch (request.httpMethod, url.absoluteString) {
        case ("POST", "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"):
            (status, body) = (200, #"{"cloudaicompanionProject":"fixture-project","paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}"#)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
