import Foundation
import Testing
@testable import SwivelCore

/// Gateway config files, switching and local usage, all inside a temp home.
@Suite("Gateway", .serialized)
struct GatewayTests {
    let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("swivel-gw-\(UUID().uuidString)")
    var support: URL { home.appendingPathComponent("Library/Application Support") }
    let gateway = Gateway(id: "g1", name: "Relay", baseURL: "https://relay.example.com", authScheme: "bearer")
    let otherID = "00000000-0000-4000-8000-000000157210"

    private func cleanup() { try? FileManager.default.removeItem(at: home) }

    private func json(_ url: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    }

    private func write(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    /// Someone else's library entry and file, plus other keys in both configs.
    private func seedForeignState() throws {
        let library = DesktopGatewayConfig.library(support)
        try write(["inferenceProvider": "gateway"], to: library.appendingPathComponent("\(otherID).json"))
        try write(["entries": [["id": otherID, "name": "Other"]], "appliedId": otherID],
                  to: DesktopGatewayConfig.metaFile(support))
        try write(["mcpServers": ["x": ["command": "y"]], "deploymentMode": "1p"],
                  to: support.appendingPathComponent("Claude/claude_desktop_config.json"))
    }

    // MARK: - Config files

    @Test func applyAndRestoreTouchOnlySwivelsParts() throws {
        defer { cleanup() }
        try seedForeignState()
        try DesktopGatewayConfig.apply(gateway, apiKey: "sk-secret", support: support)
        try DesktopGatewayConfig.apply(gateway, apiKey: "sk-secret", support: support)   // idempotent

        let claudeConfig = try json(support.appendingPathComponent("Claude/claude_desktop_config.json"))
        #expect(claudeConfig["deploymentMode"] as? String == "3p")
        #expect(claudeConfig["mcpServers"] != nil)
        #expect(try json(support.appendingPathComponent("Claude-3p/claude_desktop_config.json"))["deploymentMode"] as? String == "3p")

        let meta = try json(DesktopGatewayConfig.metaFile(support))
        let ids = (meta["entries"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        #expect(ids == [otherID, DesktopGatewayConfig.swivelConfigID])
        #expect(meta["appliedId"] as? String == DesktopGatewayConfig.swivelConfigID)

        let file = DesktopGatewayConfig.swivelConfigFile(support)
        let config = try json(file)
        #expect(config["inferenceGatewayBaseUrl"] as? String == gateway.baseURL)
        #expect(config["inferenceGatewayApiKey"] as? String == "sk-secret")
        #expect(config["inferenceGatewayAuthScheme"] as? String == "bearer")
        #expect(config["inferenceModels"] == nil)
        let perms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(DesktopGatewayConfig.isLive(baseURL: gateway.baseURL, support: support))
        #expect(!DesktopGatewayConfig.isLive(baseURL: "https://elsewhere.example.com", support: support))

        try DesktopGatewayConfig.restoreOfficial(support: support)
        #expect(try json(support.appendingPathComponent("Claude/claude_desktop_config.json"))["deploymentMode"] as? String == "1p")
        #expect(try json(support.appendingPathComponent("Claude-3p/claude_desktop_config.json"))["deploymentMode"] as? String == "1p")
        let after = try json(DesktopGatewayConfig.metaFile(support))
        #expect((after["entries"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == [otherID])
        #expect(after["appliedId"] == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: DesktopGatewayConfig.library(support)
            .appendingPathComponent("\(otherID).json").path))
    }

    @Test func restoreLeavesSomeoneElsesAppliedEntry() throws {
        defer { cleanup() }
        try seedForeignState()
        try DesktopGatewayConfig.restoreOfficial(support: support)
        #expect(try json(DesktopGatewayConfig.metaFile(support))["appliedId"] as? String == otherID)
    }

    @Test func externalChangeIsDetected() throws {
        defer { cleanup() }
        try seedForeignState()
        try DesktopGatewayConfig.apply(gateway, apiKey: "k", support: support)
        var meta = try json(DesktopGatewayConfig.metaFile(support))
        meta["appliedId"] = otherID
        try write(meta, to: DesktopGatewayConfig.metaFile(support))
        #expect(!DesktopGatewayConfig.isLive(baseURL: gateway.baseURL, support: support))
    }

    // MARK: - Switching

    private func makeManager(launches: LaunchCounter) -> ProfileManager {
        ProfileManager(home: home, cleanStaging: false, keychainReader: { "key" },
                       claudeApp: ClaudeAppHooks(isRunning: { false }, quitAndWait: { _ in true },
                                                 launch: { launches.count += 1 }))
    }

    @Test func gatewayRoundTripKeepsTheAccount() throws {
        defer { cleanup() }
        let launches = LaunchCounter()
        let manager = makeManager(launches: launches)
        let live = support.appendingPathComponent("Claude")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try "work-session".write(to: live.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        try manager.setStateValue("syncOnSwitch", false)
        try manager.saveCurrent(as: "Work")
        try manager.saveGateways([gateway])

        try manager.switchTo(.gateway(gateway, apiKey: "k"), progress: { _ in })
        #expect(manager.activeGateway() == gateway.id)
        #expect(manager.isCurrent(.gateway(gateway, apiKey: "k")))
        #expect(!manager.isCurrent(.profile("Work")))
        #expect(manager.gatewayHistory().map(\.gateway) == [gateway.id])
        #expect(launches.count == 1)

        // Back to the account Claude's folder still holds: only the mode changes.
        try manager.switchTo(.profile("Work"), progress: { _ in })
        #expect(manager.activeGateway() == nil)
        #expect(manager.activeProfile() == "Work")
        #expect(manager.gatewayHistory().map(\.gateway) == [gateway.id, nil])
        #expect(try String(contentsOf: live.appendingPathComponent("Cookies"), encoding: .utf8) == "work-session")
        #expect(try json(support.appendingPathComponent("Claude-3p/claude_desktop_config.json"))["deploymentMode"] as? String == "1p")
        #expect(!FileManager.default.fileExists(atPath: DesktopGatewayConfig.swivelConfigFile(support).path))
        #expect(launches.count == 2)
    }

    // MARK: - Usage

    private func line(id: String, time: String, model: String = "claude-opus-5-5",
                      entrypoint: String = "claude-desktop", input: Int = 10, output: Int = 5,
                      cacheWrite: Int = 100, cacheRead: Int = 1000) -> String {
        let obj: [String: Any] = [
            "entrypoint": entrypoint, "timestamp": time,
            "message": ["id": id, "model": model,
                        "usage": ["input_tokens": input, "output_tokens": output,
                                  "cache_creation_input_tokens": cacheWrite, "cache_read_input_tokens": cacheRead]],
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
    }

    @Test func parseDedupesAndFilters() {
        let lines = [
            line(id: "a", time: "2026-11-26T01:00:00.000Z", output: 1),
            line(id: "a", time: "2026-11-26T01:00:01.000Z", output: 50),          // later line wins
            line(id: "b", time: "2026-11-26T01:00:00Z", entrypoint: "cli"),        // not desktop
            line(id: "c", time: "2026-11-26T01:00:00Z", input: 0, output: 0, cacheWrite: 0, cacheRead: 0),
            "not json claude-desktop",
        ]
        let records = GatewayUsageScanner.parse(Data(lines.joined(separator: "\n").utf8))
        #expect(Set(records.keys) == ["a"])
        #expect(records["a"]?.tokens == 10 + 50 + 100 + 1000)
    }

    @Test func attributionFollowsPeriods() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func at(_ hoursAgo: Double) -> Date { now.addingTimeInterval(-hoursAgo * 3600) }
        func rec(_ id: String, _ hoursAgo: Double, _ model: String = "m1", _ tokens: Int = 10) -> UsageRecord {
            UsageRecord(id: id, time: at(hoursAgo), model: model, tokens: tokens)
        }
        let history = [GatewayPeriod(at: at(100), gateway: "g1"),
                       GatewayPeriod(at: at(50), gateway: nil),
                       GatewayPeriod(at: at(20), gateway: "g2")]
        let records = [
            rec("before", 120),              // before any record: no one
            rec("g1-week", 90),              // g1, 7d only
            rec("official", 30),             // official: no one
            rec("g2-day", 2, "m1", 7),       // g2, today
            rec("g2-week", 19, "m2", 100),   // g2, before today
            rec("old", 200),                 // outside 7 days
        ]
        let usage = GatewayUsageScanner.attribute(records, history: history, untrustedSince: nil,
                                                  now: now, dayStart: at(5))
        #expect(usage["g1"] == [GatewayModelUsage(model: "m1", day: 0, week: 10)])
        #expect(usage["g2"] == [GatewayModelUsage(model: "m2", day: 0, week: 100),
                                GatewayModelUsage(model: "m1", day: 7, week: 7)])

        // Changed outside Swivel since its last switch: that stretch is no one's.
        let untrusted = GatewayUsageScanner.attribute(records, history: history, untrustedSince: at(20),
                                                      now: now, dayStart: at(5))
        #expect(untrusted["g2"] == nil)
        #expect(untrusted["g1"] != nil)
    }

    @Test func scannerReadsTranscriptsAndSubagents() throws {
        defer { cleanup() }
        let projects = home.appendingPathComponent("projects")
        let main = projects.appendingPathComponent("p1/s1.jsonl")
        let sub = projects.appendingPathComponent("p1/s1/subagents/agent-1.jsonl")
        try FileManager.default.createDirectory(at: sub.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Date()
        let stamp = ISO8601DateFormatter().string(from: now)
        try line(id: "x", time: stamp).write(to: main, atomically: true, encoding: .utf8)
        try line(id: "y", time: stamp).write(to: sub, atomically: true, encoding: .utf8)
        let scanner = GatewayUsageScanner(projects: projects)
        #expect(Set(scanner.records(now: now).map(\.id)) == ["x", "y"])
        try (line(id: "x", time: stamp) + "\n" + line(id: "z", time: stamp)).write(to: main, atomically: true, encoding: .utf8)
        #expect(Set(scanner.records(now: now).map(\.id)) == ["x", "y", "z"])
    }

    // MARK: - Formatting

    @Test func modelNames() {
        #expect(GatewayUsageScanner.modelName("claude-opus-5-5") == "Opus 5.5")
        #expect(GatewayUsageScanner.modelName("claude-sonnet-5") == "Sonnet 5")
        #expect(GatewayUsageScanner.modelName("claude-haiku-4-5-20251001") == "Haiku 4.5")
        #expect(GatewayUsageScanner.modelName("claude-opus-5-5[1m]") == "Opus 5.5")
        #expect(GatewayUsageScanner.modelName("gpt-5") == "gpt-5")
    }

    @Test func tokenCounts() {
        #expect(GatewayUsageScanner.tokenCount(950) == "950")
        #expect(GatewayUsageScanner.tokenCount(820_000) == "820K")
        #expect(GatewayUsageScanner.tokenCount(48_200_000) == "48.2M")
        #expect(GatewayUsageScanner.tokenCount(312_000_000) == "312M")
        #expect(GatewayUsageScanner.tokenCount(1_400_000_000) == "1.4B")
        #expect(GatewayUsageScanner.tokenCount(999_999) == "1.0M")
        for n in [1_000, 99_960, 999_499, 123_456_789_012] {
            #expect(GatewayUsageScanner.tokenCount(n).count <= 5)
        }
    }
}

final class LaunchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
}
