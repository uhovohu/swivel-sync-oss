import Foundation
import Testing
@testable import SwivelCore

private final class DeferredUsageService: UsageServing {
    var live: [(String, Result<LiveUsage, LiveUsageError>) -> Void] = []
    var targets: [[String]] = []
    func queryLive(accounts: [(name: String, dir: URL)],
                   completion: @escaping (String, Result<LiveUsage, LiveUsageError>) -> Void) {
        targets.append(accounts.map(\.name))
        live.append(completion)
    }
}

@Suite("Claude usage lifecycle") @MainActor
struct ClaudeUsageLifecycleTests {
    private func fixture(_ names: [String] = ["A"]) throws
        -> (SwivelViewModel, ProfileManager, QuotaRecordStore, DeferredUsageService, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("claude-lifecycle-\(UUID())")
        let manager = ProfileManager(home: home)
        for name in names {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent("Library/Application Support/Swivel/profiles/\(name)/Claude"),
                withIntermediateDirectories: true)
        }
        try manager.setStateValue("activeProfile", names.first)
        let records = QuotaRecordStore(url: home.appendingPathComponent("records.json"))
        let service = DeferredUsageService()
        let export = home.appendingPathComponent("usage.json")
        let model = SwivelViewModel(manager: manager, statusChecker: ClaudeStatusChecker(),
                                    records: records, usageService: service, usageExportURL: export)
        return (model, manager, records, service, export)
    }

    @Test func menuReadsExternalChangesWithoutRewritingIdleExport() throws {
        let (model, manager, _, _, url) = try fixture(["A", "B", "C"])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(model.refresh().toolTip.contains("A"))
        let old = try FileHandle(forReadingFrom: url)
        defer { try? old.close() }
        let external = ProfileManager(home: url.deletingLastPathComponent(), cleanStaging: false)
        try external.setProfileColorHex("#AA1122", for: "B")
        try external.toggleHidden(for: "C")
        let identity = try url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        model.updateServiceStatus(.init(level: .minor, description: "test"))
        #expect(model.serviceStatus?.level == .minor)
        #expect(model.accounts[1].colorHex == nil)
        model.refresh()
        #expect(model.accounts[1].colorHex == "#AA1122")
        #expect(model.visibleAccounts.map(\.name) == ["A", "B"])
        let next = URL(fileURLWithPath: url.path)
        #expect(try identity?.isEqual(next.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier) == true)
        model.accountSwitchStarted()
        try external.setStateValue("order", ["B", "C", "A"])
        try external.toggleUsage(for: "A")
        try external.setStateValue("activeProfile", "B")
        #expect(model.accountSwitchFinished().toolTip.contains("B"))
        let rows = try #require(try exported(url)["accounts"] as? [[String: Any]])
        #expect(rows.first?["name"] as? String == "B")
        #expect(rows.first?["active"] as? Bool == true)
        #expect(rows.last?["off"] as? Bool == true)
        let gateway = Gateway(id: "g", name: "Relay", baseURL: "https://example.invalid", authScheme: "bearer")
        try external.saveGateways([gateway])
        try external.setStateValue("activeGateway", gateway.id)
        #expect(model.refresh().toolTip.contains("Relay"))
        #expect(model.accounts.allSatisfy { !$0.isActive })
        try manager.setStateValue("incompleteSwitch", "C")
        #expect(model.refresh().toolTip.contains("C 未完成"))
    }

    @Test func emptySweepsStillAcknowledgeEveryRequest() throws {
        let (model, _, _, service, url) = try fixture([])
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(!model.queryUsage())
        let first = try #require(try exported(url)["sweep"] as? String)
        #expect(!model.queryUsage())
        let second = try #require(try exported(url)["sweep"] as? String)
        #expect(first != second)
        #expect(service.targets.isEmpty)
    }

    private var sample: LiveUsage {
        LiveUsage(fiveHour: .init(utilization: 0.4, resetsAt: nil), sevenDay: nil,
                  sevenDayFable: nil, overageActive: false, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func exported(_ url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func hiddenCurrentStaysVisibleAndBackgroundProfileStillQueries() throws {
        let (model, manager, _, service, _) = try fixture(["A", "B"])
        try manager.toggleHidden(for: "A")
        try manager.toggleHidden(for: "B")
        try manager.toggleUsage(for: "A")
        try manager.rename(profile: "B", to: "Background")
        model.refresh()
        #expect(model.visibleAccounts.map(\.name) == ["A"])
        #expect(model.queryUsage())
        #expect(service.targets == [["Background"]])
        service.live[0]("Background", .success(sample))
        #expect(model.oldestQueryTime == nil)
    }

    @Test func failureRetainsNumbersAndExposesReasonThenSuccessClearsIt() throws {
        let (model, _, records, service, _) = try fixture()
        records.update("claude/A") { SwivelViewModel.apply(.success(sample), to: &$0) }
        let before = records.record("claude/A")
        let started = model.queryUsage()
        #expect(started)
        service.live[0]("A", .failure(.http(403)))
        #expect(records.record("claude/A")?.fetchedAt == before?.fetchedAt)
        #expect(records.record("claude/A")?.groups == before?.groups)
        #expect(model.accounts.first?.usageError == LiveUsageError.http(403).localizedDescription)
        #expect(model.accounts.first?.liveUsage?.fiveHour?.utilization == 0.4)
        var record = try #require(records.record("claude/A"))
        SwivelViewModel.apply(.success(sample), to: &record)
        #expect(record.error == nil)
    }

    @Test func malformedResponsePreservesRecordAndValidEmptyClearsWindows() throws {
        var record = QuotaRecord()
        SwivelViewModel.apply(.success(sample), to: &record)
        let old = record
        let client = LiveUsageClient()
        SwivelViewModel.apply(client.parseUsageResponse([:]), to: &record)
        #expect(record.groups == old.groups)
        #expect(record.fetchedAt == old.fetchedAt)
        #expect(record.error != nil)
        SwivelViewModel.apply(client.parseUsageResponse(["five_hour": NSNull(), "seven_day": NSNull()]), to: &record)
        #expect(record.groups?.first?.buckets.isEmpty == true)
        #expect(record.error == nil)
    }

    @Test func deletingAccountRejectsLateResult() throws {
        let (model, manager, records, service, _) = try fixture(["A", "B"])
        let started = model.queryUsage(only: "B")
        #expect(started)
        try manager.delete(profile: "B")
        model.moveRecord(from: "B", to: nil)
        service.live[0]("B", .success(sample))
        #expect(records.record("claude/B") == nil)
    }

    @Test func switchingBlocksQueriesAndDiscardsResultsReturnedDuringSwitch() throws {
        let (model, _, records, service, _) = try fixture()
        #expect(model.queryUsage())
        model.accountSwitchStarted()
        #expect(!model.queryUsage())
        service.live[0]("A", .success(sample))
        #expect(records.record("claude/A")?.fetchedAt == nil)
        #expect(!model.isQueryingUsage)
    }

    @Test func roundWaitsForAllAccountsAndRecordExportsKeepMarkerAndAge() throws {
        let (model, _, records, service, url) = try fixture(["A", "B"])
        let started = model.queryUsage()
        #expect(started)
        service.live[0]("A", .success(sample))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        service.live[0]("B", .failure(.timedOut))
        let first = try exported(url)
        let marker = try #require(first["sweep"] as? String)
        let rows = try #require(first["accounts"] as? [[String: Any]])
        #expect(rows.first?["fetchedAt"] as? String == ISO8601DateFormatter().string(from: sample.fetchedAt))
        model.refresh()
        #expect(try exported(url)["sweep"] as? String == marker)
        let skipped = model.queryUsage()
        #expect(!skipped)
        #expect(try exported(url)["sweep"] as? String != marker)
        #expect(records.record("claude/A")?.fetchedAt == sample.fetchedAt)
        #expect(service.targets.count == 1)
    }

    @Test func wholePageRequestJoinsSingleQueryAndStartsOtherDueAccounts() throws {
        let (model, _, _, service, url) = try fixture(["A", "B"])
        let single = model.queryUsage(only: "A")
        let full = model.queryUsage()
        #expect(single && full)
        #expect(service.targets == [["A"], ["B"]])
        service.live[1]("B", .success(sample))
        #expect(model.isQueryingUsage)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        service.live[0]("A", .success(sample))
        #expect(try exported(url)["sweep"] as? String != nil)
    }
}
