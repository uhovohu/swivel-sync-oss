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

    @Test @MainActor func settingsGatewayDropOrderIsPersisted() throws {
        defer { cleanup() }
        let manager = ProfileManager(home: home)
        let other = Gateway(id: "g2", name: "Other", baseURL: "https://other.example.com", authScheme: "x-api-key")
        try manager.saveGateways([gateway, other])
        let secrets = SecretStore(
            secretsURL: home.appendingPathComponent("secrets.json"),
            lockURL: home.appendingPathComponent("secrets.lock")
        )
        let model = GatewaySettingsModel(manager: manager, secretStore: secrets, onChange: {})
        try model.reorder([other.id, gateway.id])
        #expect(model.gateways.map(\.id) == [other.id, gateway.id])
        #expect(manager.gateways().map(\.id) == [other.id, gateway.id])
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

    private func writeLedger(_ lines: String, session: String, now: Date) throws {
        let dir = home.appendingPathComponent("\(session)/usage-ledger")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("2026-11-26.ndjson")
        try lines.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    }

    @Test func ledgerAddsFourCountsForEachModelAndSkipsBadLines() throws {
        defer { cleanup() }
        let now = Date(timeIntervalSince1970: 1795737600)
        try writeLedger("""
            {"ts":1795737600000,"origin":"turn","models":{"a":{"inputTokens":1,"outputTokens":2,"cacheReadTokens":4,"cacheWriteTokens":8,"cacheWrite5mTokens":8},"b":{"inputTokens":2,"outputTokens":3,"cacheReadTokens":4,"cacheWriteTokens":5}}}
            not json
            {"ts":"bad","models":{}}
            """, session: "one/two", now: now)
        try writeLedger("""
            {"ts":1795737600000,"origin":"title","models":{"a":{"inputTokens":3,"outputTokens":0,"cacheReadTokens":0,"cacheWriteTokens":0}}}
            """, session: "three/four", now: now)
        let usage = GatewayUsageScanner.usage(sessions: home, history: [.init(at: now, gateway: "g")], now: now)
        #expect(usage["g"] == [.init(model: "a", day: 18, week: 18), .init(model: "b", day: 14, week: 14)])
    }

    @Test func ledgerAttributesBySwitchTime() throws {
        defer { cleanup() }
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
        let switchTime = Int(now.timeIntervalSince1970) * 1000
        // First record is older than 168h. The last three straddle the
        // official interval, with millisecond precision at the switch to g2.
        let timestamps = [switchTime - 168 * 3600000 - 1, switchTime - 86400000,
                          switchTime - 2, switchTime - 1, switchTime]
        try writeLedger(timestamps.map { ts in
            #"{"ts":\#(ts),"origin":"connection_probe","models":{"m":{"inputTokens":1,"outputTokens":0,"cacheReadTokens":0,"cacheWriteTokens":0}}}"#
        }.joined(separator: "\n"), session: "account/session", now: now)
        let history = [GatewayPeriod(at: now.addingTimeInterval(-8 * 86400), gateway: "g1"),
                       GatewayPeriod(at: Date(timeIntervalSince1970: Double(switchTime - 1) / 1000), gateway: nil),
                       GatewayPeriod(at: now, gateway: "g2")]
        let usage = GatewayUsageScanner.usage(sessions: home, history: history, now: now)
        #expect(usage == ["g1": [.init(model: "m", day: 1, week: 2)], "g2": [.init(model: "m", day: 1, week: 1)]])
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
