import Foundation
import Testing
@testable import SwivelCore

@Suite("CLI quota sweeps")
struct QuotaSweepTests {
    @Test func oldFilesDecodeWithoutSweepsOrCooldowns() throws {
        let data = Data(#"{"version":1,"records":{"cpa/a/b":{"plan":"pro"}},"cpaLists":{}}"#.utf8)
        let file = try JSONDecoder().decode(QuotaRecordFile.self, from: data)
        #expect(file.sweeps == nil)
        #expect(file.records["cpa/a/b"]?.plan == "pro")
        #expect(file.records["cpa/a/b"]?.cooldowns == nil)
    }

    @Test func newFieldsRoundTripWithDiskDateStrategy() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var record = QuotaRecord()
        record.cooldowns = [CPACooldown(model: "test-model", until: now)]
        var file = QuotaRecordFile(records: ["cpa/a/b": record])
        file.completeSweep(.cpa)
        file.completeSweep(.api)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(QuotaRecordFile.self, from: encoder.encode(file)) == file)
    }

    @Test func noWorkRoundCompletesImmediatelyAndOnlyOnce() {
        var tracker = QuotaSweepTracker()
        let requested1 = tracker.request(.cpa)
        #expect(requested1)
        #expect(tracker.takeCompleted() == [.cpa])
        #expect(tracker.takeCompleted().isEmpty)
    }

    @Test func notificationJoinsAllRunningTasksOfItsKind() {
        var tracker = QuotaSweepTracker()
        let a = UUID(), b = UUID(), api = UUID()
        tracker.begin(a, kind: .cpa)
        tracker.begin(b, kind: .cpa)
        tracker.begin(api, kind: .api)
        let requested2 = tracker.request(.cpa)
        #expect(!requested2)
        let requested3 = tracker.request(.api)
        #expect(!requested3)
        #expect(tracker.takeCompleted().isEmpty)
        tracker.finish(a)
        #expect(tracker.takeCompleted().isEmpty)
        tracker.finish(b)
        #expect(tracker.takeCompleted() == [.cpa])
        tracker.finish(api)
        #expect(tracker.takeCompleted() == [.api])
    }

    @Test func unrequestedButtonWorkDoesNotCompleteANotificationSweep() {
        var tracker = QuotaSweepTracker()
        let id = UUID()
        tracker.begin(id, kind: .api)
        tracker.finish(id)
        #expect(tracker.takeCompleted().isEmpty)
    }

    @Test @MainActor func removingARecordPreservesOtherAccountsAndPersists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quota-remove-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("quota-records.json")
        let records = QuotaRecordStore(url: url)
        records.update("local/agy:old") { $0.plan = "Pro" }
        records.update("local/agy:keep") { $0.plan = "Ultra" }
        records.remove("local/agy:old")
        #expect(records.record("local/agy:old") == nil)
        #expect(records.record("local/agy:keep")?.plan == "Ultra")
        #expect(QuotaRecordStore(url: url).record("local/agy:old") == nil)
        #expect(QuotaRecordStore(url: url).record("local/agy:keep")?.plan == "Ultra")
    }

}
