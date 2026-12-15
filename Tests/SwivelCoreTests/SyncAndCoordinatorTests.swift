import AppKit
import SwiftUI
import Foundation
import Testing
@testable import SwivelCore

private final class SyncTestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
    func withValue<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }
}

@Suite("SyncEngine, SyncSettings & SwitchCoordinator")
struct SyncAndCoordinatorTests {
    @Test @MainActor func toolbarResourcesAreUniformTemplates() throws {
        for page in SettingsPage.allCases {
            let image = try #require(page.image)
            #expect(image.isTemplate)
            #expect(image.size == NSSize(width: 32, height: 32))
            #expect(image.representations.first is NSPDFImageRep)
        }
    }

    @Test @MainActor func settingsSheetStopsAfterThirteenRows() throws {
        final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
            var count = 13
            func numberOfRows(in tableView: NSTableView) -> Int { count }
        }
        let rows = Rows()
        let (scroll, table) = SettingsTableBuilder.makeScrollView(
            columns: [.init(id: "account", title: "账号"), .init(id: "action", title: "显示", width: 48)],
            dataSource: rows, delegate: rows)
        let proposal = ProposedViewSize(width: 520, height: nil)
        table.reloadData()
        let size = try #require(SettingsTableBuilder.sheetSize(proposal, scroll: scroll))
        let header = try #require(table.headerView)
        #expect(size.height == header.frame.height + table.rect(ofRow: 12).maxY)
        rows.count = 14
        table.reloadData()
        #expect(SettingsTableBuilder.sheetSize(proposal, scroll: scroll) == size)
        #expect(table.tableColumns[0].resizingMask == .autoresizingMask)
        #expect(table.tableColumns[1].minWidth == 48 && table.tableColumns[1].maxWidth == 48)
    }

    private func makeTempHome() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("swivel-sync-test-\(UUID().uuidString)")
    }

    private func makeManager(
        home: URL,
        claudeApp: ClaudeAppHooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in true },
            launch: {}
        )
    ) -> ProfileManager {
        ProfileManager(
            home: home,
            cleanStaging: false,
            keychainReader: { "test-key" },
            claudeApp: claudeApp
        )
    }

    private func setupProfileWithSidebar(
        in home: URL,
        name: String,
        uuid: String,
        createSidebar: Bool
    ) throws -> URL? {
        let fm = FileManager.default
        let claudeSnap = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles")
            .appendingPathComponent(name)
            .appendingPathComponent("Claude")
        try fm.createDirectory(at: claudeSnap, withIntermediateDirectories: true)
        let cfg = try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": uuid])
        try cfg.write(to: claudeSnap.appendingPathComponent("config.json"))

        guard createSidebar else { return nil }
        let orgDir = home
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
            .appendingPathComponent(uuid)
            .appendingPathComponent("org-main")
        try fm.createDirectory(at: orgDir, withIntermediateDirectories: true)
        return orgDir
    }

    private func writeCard(in dir: URL, sid: String, title: String, lastActivityAt: Int64) throws {
        let obj: [String: Any] = ["title": title, "lastActivityAt": lastActivityAt]
        let data = try JSONSerialization.data(withJSONObject: obj)
        try data.write(to: dir.appendingPathComponent("local_\(sid).json"))
    }

    private func awaitSemaphore(_ sem: DispatchSemaphore) async -> DispatchTimeoutResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: sem.wait(timeout: .now() + 5))
            }
        }
    }

    @MainActor
    private func waitUntilIdle(
        _ coordinator: SwitchCoordinator,
        timeoutSeconds: TimeInterval = 5
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while coordinator.isBusy {
            try #require(Date() < deadline, "Timed out waiting for SwitchCoordinator to become idle")
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Saves two live profiles ("Alpha", "Beta") under `home`, leaving Beta as the live state.
    private func saveTwoProfiles(in home: URL, manager: ProfileManager) throws {
        let fm = FileManager.default
        let liveDir = home.appendingPathComponent("Library/Application Support/Claude")
        try fm.createDirectory(at: liveDir, withIntermediateDirectories: true)

        try "a".write(to: liveDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        try manager.saveCurrent(as: "Alpha")

        try "b".write(to: liveDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        try manager.saveCurrent(as: "Beta")
    }

    @Test func syncEngineUsesInjectedHomeAndCreatesBackup() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let mgr = makeManager(home: home)

        let dirOne = try #require(try setupProfileWithSidebar(in: home, name: "One", uuid: "uuid-1", createSidebar: true))
        _ = try #require(try setupProfileWithSidebar(in: home, name: "Two", uuid: "uuid-2", createSidebar: true))
        let thirdDir = home
            .appendingPathComponent("Library/Application Support/Claude-3p/claude-code-sessions/acc/org")
        try fm.createDirectory(at: thirdDir, withIntermediateDirectories: true)

        let discovered = SyncEngine.discoverSides(manager: mgr)
        #expect(discovered.map(\.name) == ["One", "Two", "Claude-3p"])
        let resolvedHome = home.resolvingSymlinksInPath().path
        for side in discovered {
            let sideDir = try #require(side.dir)
            #expect(sideDir.resolvingSymlinksInPath().path.hasPrefix(resolvedHome))
        }

        // SyncEngine.run checks manager.isClaudeRunning() via injected hooks.
        let runningMgr = makeManager(
            home: home,
            claudeApp: ClaudeAppHooks(isRunning: { true }, quitAndWait: { _ in true }, launch: {})
        )
        let runningRes = SyncEngine.run(manager: runningMgr)
        #expect(runningRes.ok == false)
        #expect(runningRes.output == "全量同步要先退出 Claude App")

        try writeCard(in: dirOne, sid: "c1", title: "First", lastActivityAt: 1000)
        try mgr.setStateValue("syncDisabled", ["Claude-3p"])
        #expect(!SyncEngine.run(manager: mgr, dryRun: true).output.contains("-> Gateway"))
        try mgr.setStateValue("syncDisabled", [String]())
        let result = SyncEngine.run(manager: mgr)
        #expect(result.output.contains("One -> Gateway"))
        #expect(result.ok)
        #expect(result.changed > 0)
        let bkRoot = SyncEngine.backupRoot(for: mgr)
        #expect(bkRoot.path.hasPrefix(home.path))
        let allBackups = try fm.contentsOfDirectory(atPath: bkRoot.path).filter { $0.hasPrefix("列表同步_") }
        #expect(allBackups.count == 1)
    }

    @Test func createBackupDirectoryRetriesWithSuffixOnSameSecondCollision() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let mgr = makeManager(home: home)
        let bkRoot = SyncEngine.backupRoot(for: mgr)
        let stamp = "20260101_000007"

        let first = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: stamp)
        let second = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: stamp)
        let third = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: stamp)

        #expect(first.lastPathComponent == "列表同步_\(stamp)")
        #expect(second.lastPathComponent == "列表同步_\(stamp)-1")
        #expect(third.lastPathComponent == "列表同步_\(stamp)-2")
        for dir in [first, second, third] {
            #expect(FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func syncCopiesTheActiveAccountsFolderOrderToTheOthersAndClaude3p() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let mgr = makeManager(home: home)
        for (name, uuid) in [("One", "uuid-1"), ("Two", "uuid-2"), ("Three", "uuid-3")] {
            _ = try setupProfileWithSidebar(in: home, name: name, uuid: uuid, createSidebar: true)
        }
        try mgr.setStateValue("activeProfile", "One")
        let live = home.appendingPathComponent("Library/Application Support/Claude")
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "uuid-1"])
            .write(to: live.appendingPathComponent("config.json"))
        let config = live.appendingPathComponent("claude_desktop_config.json")
        let prefs: [String: Any] = ["code-projects-order.uuid-1": ["/b", "/a"],
                                    "code-projects-order.uuid-3": ["/b", "/a"],
                                    "starred-session-groups": ["x"]]
        try JSONSerialization.data(withJSONObject: ["mcpServers": [:], "preferences": ["epitaxyPrefs": prefs]])
            .write(to: config)
        let third = home.appendingPathComponent("Library/Application Support/Claude-3p")
        try FileManager.default.createDirectory(at: third.appendingPathComponent("claude-code-sessions/acc/org"),
                                                withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "uuid-3p"])
            .write(to: third.appendingPathComponent("config.json"))
        let thirdConfig = third.appendingPathComponent("claude_desktop_config.json")
        try JSONSerialization.data(withJSONObject: ["deploymentMode": "3p"]).write(to: thirdConfig)

        let preview = SyncEngine.run(manager: mgr, dryRun: true)
        #expect(preview.output.contains("文件夹顺序 One -> Two"))
        #expect(preview.output.contains("文件夹顺序 One -> Gateway"))
        #expect(!preview.output.contains("-> Three"))

        #expect(SyncEngine.run(manager: mgr).ok)
        let saved = try String(contentsOf: config, encoding: .utf8)
        #expect(!saved.contains("\\/"))
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        let epitaxy = try #require((root["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any])
        #expect(epitaxy["code-projects-order.uuid-2"] as? [String] == ["/b", "/a"])
        #expect(epitaxy["starred-session-groups"] as? [String] == ["x"])
        #expect(root["mcpServers"] != nil)
        let thirdRoot = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: thirdConfig)) as? [String: Any])
        let thirdPrefs = (thirdRoot["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any]
        #expect(thirdPrefs?["code-projects-order.uuid-3p"] as? [String] == ["/b", "/a"])
        #expect(thirdRoot["deploymentMode"] as? String == "3p")

        #expect(SyncEngine.run(manager: mgr).changed == 0)
    }

    @Test @MainActor func restoredClaudePageLoadsExactlyOnce() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.setVolatileDomain(["settingsSelectedPage": SettingsPage.claude.rawValue],
                                   forName: UserDefaults.argumentDomain)
        let selection = SettingsSelection(defaults: defaults)
        let model = SyncSettingsModel(manager: makeManager(home: home), onSyncNow: {}, onRestore: {})
        var loads: [Task<Void, Never>] = []
        let tabs = SettingsTabController(selection: selection, onPageVisible: { page in
            if page == .claude { loads.append(model.reload()) }
        }, makePage: { _ in AnyView(EmptyView()) })
        #expect(tabs.selectedTabViewItemIndex == SettingsPage.allCases.firstIndex(of: .claude))
        #expect(loads.count == 1)
        for load in loads { await load.value }
        #expect(model.rows.map(\.name) == [SyncEngine.thirdPartyName])
    }

    @Test @MainActor func lazySidebarDiscoveryIgnoresSupersededOverrides() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = makeManager(home: home)
        let original = try #require(try setupProfileWithSidebar(in: home, name: "Work", uuid: "id", createSidebar: true))
        let replacement = home.appendingPathComponent("replacement")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        try manager.setStateValue("backupKeep", 20)
        let model = SyncSettingsModel(manager: manager, onSyncNow: {}, onRestore: {})
        #expect(model.rows.isEmpty && model.keep == 10)
        await model.reload().value
        #expect(model.keep == 20)
        #expect(model.rows.first?.dir?.resolvingSymlinksInPath().path == original.resolvingSymlinksInPath().path)
        let stale = model.reload()
        try manager.setStateValue("syncDirOverrides", ["Work": replacement.path])
        try manager.setStateValue("activeGateway", "gateway")
        let latest = model.reload()
        model.setEnabled("Work", false)
        await stale.value
        await latest.value
        #expect(model.rows.first?.dir?.path == replacement.path)
        #expect(model.rows.first?.userDisabled == true)
        #expect(model.rows.last?.isActive == true)
    }

    @Test func sidebarPrefersMostCardsThenNewestDirectory() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let manager = makeManager(home: home)
        let first = try #require(try setupProfileWithSidebar(in: home, name: "Work", uuid: "id", createSidebar: true))
        let second = first.deletingLastPathComponent().appendingPathComponent("other")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try writeCard(in: first, sid: "first", title: "First", lastActivityAt: 1)
        #expect(SyncEngine.discoverSides(manager: manager).first?.dir?.lastPathComponent == "org-main")
        try writeCard(in: second, sid: "second", title: "Second", lastActivityAt: 2)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: first.path)
        #expect(SyncEngine.discoverSides(manager: manager).first?.dir?.lastPathComponent == "other")
    }

    @Test @MainActor func syncSettingsSavesOnlyChangedItemsAndProtectsMissingDirsAndBackupKeep() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let mgr = makeManager(home: home)

        let dirReady = try #require(try setupProfileWithSidebar(in: home, name: "Ready", uuid: "uuid-r1", createSidebar: true))
        let dirReady2 = try #require(try setupProfileWithSidebar(in: home, name: "ReadyTwo", uuid: "uuid-r2", createSidebar: true))
        _ = try setupProfileWithSidebar(in: home, name: "MissingYet", uuid: "uuid-missing", createSidebar: false)

        let model = SyncSettingsModel(manager: mgr, onSyncNow: {}, onRestore: {})
        await model.reload().value
        #expect(model.keep == 10)
        #expect(mgr.syncBackupKeep() == nil)
        #expect(mgr.syncDisabledSides().isEmpty)

        // Changing unrelated sync options must NOT write MissingYet into syncDisabled or set backupKeep.
        model.set(\.notify, "syncNotify", true)
        model.set(\.deletes, "syncDeletes", false)
        #expect(mgr.syncState().notify == true)
        #expect(mgr.syncDeletes == false)
        #expect(mgr.syncDisabledSides().isEmpty)
        #expect(mgr.syncBackupKeep() == nil)

        // Unticking ReadyTwo disables only ReadyTwo, leaving MissingYet out of syncDisabled.
        model.setEnabled("ReadyTwo", false)
        #expect(mgr.syncDisabledSides() == ["ReadyTwo"])
        #expect(mgr.syncBackupKeep() == nil)

        // Once MissingYet gets a sidebar folder later, reload automatically marks it enabled.
        let dirNow = home
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/uuid-missing/org-main")
        try fm.createDirectory(at: dirNow, withIntermediateDirectories: true)
        await model.reload().value
        let missingRow = try #require(model.rows.first { $0.name == "MissingYet" })
        #expect(missingRow.enabled == true)

        // Pre-populate 6 old backups; because backupKeep is still nil, a real sync must NOT prune them.
        let bkRoot = SyncEngine.backupRoot(for: mgr)
        for idx in 1...6 {
            _ = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: String(format: "20260101_0000%02d", idx))
        }
        try writeCard(in: dirReady, sid: "s1", title: "Hello", lastActivityAt: 5000)
        _ = dirReady2
        let unprunedRun = SyncEngine.run(manager: mgr)
        #expect(unprunedRun.ok)
        let countBeforeConfirm = try fm.contentsOfDirectory(atPath: bkRoot.path)
            .filter { $0.hasPrefix("列表同步_") }.count
        #expect(countBeforeConfirm == 7)

        // Explicitly changing keep activates backupKeep and prunes on the next non-empty sync.
        model.set(\.keep, "backupKeep", 5)
        #expect(mgr.syncBackupKeep() == 5)
        try writeCard(in: dirReady, sid: "s2", title: "World", lastActivityAt: 6000)
        let prunedRun = SyncEngine.run(manager: mgr)
        #expect(prunedRun.ok)
        let countAfterConfirm = try fm.contentsOfDirectory(atPath: bkRoot.path)
            .filter { $0.hasPrefix("列表同步_") }.count
        #expect(countAfterConfirm == 5)
    }

    @Test @MainActor func missingFolderAccountCanBeExplicitlyUntickedToUnblockSync() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let mgr = makeManager(home: home)

        _ = try #require(try setupProfileWithSidebar(in: home, name: "Ready", uuid: "uuid-r1", createSidebar: true))
        _ = try #require(try setupProfileWithSidebar(in: home, name: "ReadyTwo", uuid: "uuid-r2", createSidebar: true))
        _ = try setupProfileWithSidebar(in: home, name: "MissingYet", uuid: "uuid-missing", createSidebar: false)

        // Missing folder, not unticked: shown as taking part, and it blocks sync.
        let model = SyncSettingsModel(manager: mgr, onSyncNow: {}, onRestore: {})
        await model.reload().value
        let before = try #require(model.rows.first { $0.name == "MissingYet" })
        #expect(before.dir == nil)
        #expect(before.enabled == true)
        #expect(before.userDisabled == false)
        let blocked = SyncEngine.run(manager: mgr, dryRun: true)
        #expect(blocked.ok == false)
        #expect(blocked.output.contains("MissingYet"))
        #expect(blocked.output.contains("取消勾选"))

        // The explicit untick the error message points to is written to syncDisabled.
        model.setEnabled("MissingYet", false)
        #expect(mgr.syncDisabledSides() == ["MissingYet"])
        let after = try #require(model.rows.first { $0.name == "MissingYet" })
        #expect(after.enabled == false)
        #expect(after.userDisabled == true)
        let unblocked = SyncEngine.run(manager: mgr, dryRun: true)
        #expect(unblocked.ok == true)

        // A reopened window keeps the two states apart.
        let reopened = SyncSettingsModel(manager: mgr, onSyncNow: {}, onRestore: {})
        await reopened.reload().value
        let reloaded = try #require(reopened.rows.first { $0.name == "MissingYet" })
        #expect(reloaded.enabled == false)
        #expect(reloaded.userDisabled == true)
        let ready = try #require(reopened.rows.first { $0.name == "Ready" })
        #expect(ready.enabled == true)
        #expect(ready.userDisabled == false)

        // Unrelated settings still never write syncDisabled on their own.
        reopened.set(\.notify, "syncNotify", true)
        #expect(mgr.syncDisabledSides() == ["MissingYet"])

        // A missing Claude-3p folder never blocks sync and stays unticked, not "user unticked".
        let thirdParty = try #require(reopened.rows.first { $0.isThirdParty })
        #expect(thirdParty.dir == nil)
        #expect(thirdParty.enabled == false)
        #expect(thirdParty.userDisabled == false)
    }

    @Test @MainActor func syncAndSwitchShareBusyStateWithoutQueueingOrPrematureCleanup() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default

        let enteredOp = DispatchSemaphore(value: 0)
        let releaseOp = DispatchSemaphore(value: 0)
        defer { releaseOp.signal() }
        let launchCount = SyncTestBox(0)

        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in
                enteredOp.signal()
                _ = releaseOp.wait(timeout: .now() + 5)
                return true
            },
            launch: {
                launchCount.withValue { $0 += 1 }
            }
        )
        let mgr = makeManager(home: home, claudeApp: hooks)
        try mgr.setStateValue("syncOnSwitch", false)

        // Prepare live dir, config.json UUIDs, and sidebar folders for two profiles so syncNow truly succeeds.
        let liveDir = home.appendingPathComponent("Library/Application Support/Claude")
        try fm.createDirectory(at: liveDir, withIntermediateDirectories: true)

        try "a".write(to: liveDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "uuid-alpha"])
            .write(to: liveDir.appendingPathComponent("config.json"))
        try mgr.saveCurrent(as: "Alpha")

        try "b".write(to: liveDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": "uuid-beta"])
            .write(to: liveDir.appendingPathComponent("config.json"))
        try mgr.saveCurrent(as: "Beta")

        let alphaSidebar = home
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/uuid-alpha/org-main")
        let betaSidebar = home
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/uuid-beta/org-main")
        try fm.createDirectory(at: alphaSidebar, withIntermediateDirectories: true)
        try fm.createDirectory(at: betaSidebar, withIntermediateDirectories: true)
        try writeCard(in: alphaSidebar, sid: "sync-1", title: "Card One", lastActivityAt: 1000)

        let coordinator = SwitchCoordinator(manager: mgr)
        let statusButton = NSButton(title: "", target: nil, action: nil)
        let progressIcon = NSImage(size: NSSize(width: 16, height: 16))
        let idleIcon = NSImage(size: NSSize(width: 18, height: 18))

        // 1. Start immediate sync; while busy, performSwitch must be rejected (not queued),
        // and ordinary UI refreshes must NOT overwrite the progress icon or tooltip.
        var syncOutcome: Result<SyncEngine.Result, Error>?
        var syncProgressLog: [String] = []
        var rejectedSwitchBusy = 0
        var switchPreflightCalled = false
        var switchStarted = false
        var rejectedSwitchProgress = 0

        coordinator.performSync(
            preflight: { true },
            onBusy: {},
            onStart: {
                #expect(Thread.isMainThread)
                statusButton.image = progressIcon
                statusButton.toolTip = "正在切换到 同步…"
            },
            onProgress: { status in
                #expect(Thread.isMainThread)
                #expect(coordinator.isBusy)
                #expect(syncOutcome == nil)
                syncProgressLog.append(status)
                statusButton.toolTip = status
            },
            onCompletion: { outcome in
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                syncOutcome = outcome
            }
        )
        #expect(coordinator.isBusy)
        let wait1 = await awaitSemaphore(enteredOp)
        #expect(wait1 == .success)

        // While busy, an ordinary status-bar refresh preserves progress image & tooltip.
        let syncTooltip = statusButton.toolTip
        AppDelegate.applyIdleStatusBarState(
            to: statusButton,
            state: mgr.menuState(),
            coordinator: coordinator,
            icon: idleIcon
        )
        #expect(statusButton.image === progressIcon)
        #expect(statusButton.toolTip == syncTooltip)

        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { switchPreflightCalled = true; return true },
            onBusy: {
                #expect(Thread.isMainThread)
                rejectedSwitchBusy += 1
            },
            onStart: { switchStarted = true },
            onProgress: { _ in rejectedSwitchProgress += 1 },
            onSuccess: {},
            onFailure: { _ in }
        )
        #expect(rejectedSwitchBusy == 1)
        #expect(switchPreflightCalled == false)
        #expect(switchStarted == false)
        #expect(rejectedSwitchProgress == 0)

        releaseOp.signal()
        try await waitUntilIdle(coordinator)
        #expect(coordinator.isBusy == false)

        let resolvedSync = try #require(syncOutcome)
        let syncResult = try resolvedSync.get()
        #expect(syncResult.ok == true)
        #expect(syncResult.changed == 1)
        #expect(syncProgressLog.contains("正在退出 Claude…"))
        #expect(syncProgressLog.contains("正在同步对话列表…"))
        #expect(launchCount.value == 0)

        // Once idle, applyIdleStatusBarState restores normal icon and tooltip.
        AppDelegate.applyIdleStatusBarState(
            to: statusButton,
            state: mgr.menuState(),
            coordinator: coordinator,
            icon: idleIcon
        )
        #expect(statusButton.image === idleIcon)
        #expect(statusButton.toolTip == "Swivel Sync — 当前：Beta")

        // 2. Start switch; while busy, performSync must be rejected without firing onStart/onProgress/onCompletion.
        var switchCompleted = false
        var switchProgressLog: [String] = []
        var rejectedSyncBusy = 0
        var syncPreflightCalled = false
        var syncStartedDuringSwitch = false
        var syncProgressDuringSwitch = 0
        var syncCompletedDuringSwitch = false

        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { true },
            onBusy: {},
            onStart: {
                #expect(Thread.isMainThread)
                statusButton.image = progressIcon
                statusButton.toolTip = "正在切换到 Alpha…"
            },
            onProgress: {
                #expect(Thread.isMainThread)
                #expect(coordinator.isBusy)
                #expect(!switchCompleted)
                switchProgressLog.append($0)
            },
            onSuccess: {
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                switchCompleted = true
            },
            onFailure: { Issue.record("Unexpected switch failure: \($0)") }
        )
        #expect(coordinator.isBusy)
        let wait2 = await awaitSemaphore(enteredOp)
        #expect(wait2 == .success)

        let switchTooltip = statusButton.toolTip
        AppDelegate.applyIdleStatusBarState(
            to: statusButton,
            state: mgr.menuState(),
            coordinator: coordinator,
            icon: idleIcon
        )
        #expect(statusButton.image === progressIcon)
        #expect(statusButton.toolTip == switchTooltip)

        coordinator.performSync(
            preflight: { syncPreflightCalled = true; return true },
            onBusy: {
                #expect(Thread.isMainThread)
                rejectedSyncBusy += 1
            },
            onStart: { syncStartedDuringSwitch = true },
            onProgress: { _ in syncProgressDuringSwitch += 1 },
            onCompletion: { _ in syncCompletedDuringSwitch = true }
        )
        #expect(rejectedSyncBusy == 1)
        #expect(syncPreflightCalled == false)
        #expect(syncStartedDuringSwitch == false)
        #expect(syncProgressDuringSwitch == 0)
        #expect(syncCompletedDuringSwitch == false)
        #expect(coordinator.isBusy)

        releaseOp.signal()
        try await waitUntilIdle(coordinator)
        #expect(coordinator.isBusy == false)
        #expect(switchCompleted)
        #expect(switchProgressLog.contains("正在退出 Claude…"))
        #expect(switchProgressLog.contains("正在恢复 Alpha…"))
        #expect(launchCount.value == 1)
        #expect(mgr.activeProfile() == "Alpha")
        // No accepted-operation progress/completion was delivered to rejected callbacks.
        #expect(rejectedSwitchProgress == 0)
        #expect(syncProgressDuringSwitch == 0)
        #expect(!syncCompletedDuringSwitch)
        #expect(syncProgressLog.allSatisfy { !$0.contains("正在恢复") })
    }

    @Test @MainActor func syncReturnedFailureClearsBusyAndNextSyncCanSucceedWithoutLaunching() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let launchCount = SyncTestBox(0)
        let manager = makeManager(
            home: home,
            claudeApp: ClaudeAppHooks(
                isRunning: { false },
                quitAndWait: { _ in true },
                launch: { launchCount.withValue { $0 += 1 } }
            )
        )
        let coordinator = SwitchCoordinator(manager: manager)
        _ = try setupProfileWithSidebar(in: home, name: "One", uuid: "one", createSidebar: false)
        _ = try setupProfileWithSidebar(in: home, name: "Two", uuid: "two", createSidebar: false)
        var failureOutcome: Result<SyncEngine.Result, Error>?
        var progress: [String] = []
        coordinator.performSync(
            preflight: { #expect(Thread.isMainThread); return true },
            onBusy: { Issue.record("Unexpected busy rejection") },
            onStart: { #expect(Thread.isMainThread) },
            onProgress: {
                #expect(Thread.isMainThread)
                #expect(coordinator.isBusy)
                progress.append($0)
            },
            onCompletion: {
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                failureOutcome = $0
            }
        )
        try await waitUntilIdle(coordinator)
        let returnedFailure = try #require(failureOutcome).get()
        #expect(!returnedFailure.ok)
        #expect(returnedFailure.output.contains("有账号找不到侧边栏文件夹"))
        #expect(progress == ["正在退出 Claude…", "正在同步对话列表…"])
        #expect(launchCount.value == 0)

        let first = try #require(try setupProfileWithSidebar(in: home, name: "One", uuid: "one", createSidebar: true))
        _ = try setupProfileWithSidebar(in: home, name: "Two", uuid: "two", createSidebar: true)
        try writeCard(in: first, sid: "recovered", title: "Recovered", lastActivityAt: 1000)
        var successfulOutcome: Result<SyncEngine.Result, Error>?
        coordinator.performSync(
            preflight: { true },
            onBusy: { Issue.record("Failed sync left coordinator busy") },
            onStart: {},
            onProgress: { _ in #expect(Thread.isMainThread) },
            onCompletion: { successfulOutcome = $0 }
        )
        try await waitUntilIdle(coordinator)
        let success = try #require(successfulOutcome).get()
        #expect(success.ok)
        #expect(success.changed == 1)
        #expect(launchCount.value == 0)
    }

    @Test @MainActor func coordinatorPreflightCancelAndFailureRecovery() async throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let shouldQuitSucceed = SyncTestBox(false)
        let keyResult = SyncTestBox<Result<String, Error>>(.success("key-ok"))
        let launchCount = SyncTestBox(0)

        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in shouldQuitSucceed.value },
            launch: { launchCount.withValue { $0 += 1 } }
        )
        let mgr = ProfileManager(
            home: home,
            cleanStaging: false,
            keychainReader: { try keyResult.value.get() },
            claudeApp: hooks
        )
        try mgr.setStateValue("syncOnSwitch", false)
        try saveTwoProfiles(in: home, manager: mgr)

        let coordinator = SwitchCoordinator(manager: mgr)

        // 1. Cancelled preflight for performSwitch and performSync leaves coordinator idle.
        var unexpectedCallback = false
        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { #expect(Thread.isMainThread); return false },
            onBusy: { unexpectedCallback = true },
            onStart: { unexpectedCallback = true },
            onProgress: { _ in unexpectedCallback = true },
            onSuccess: { unexpectedCallback = true },
            onFailure: { _ in unexpectedCallback = true }
        )
        #expect(coordinator.isBusy == false)
        #expect(unexpectedCallback == false)

        coordinator.performSync(
            preflight: { #expect(Thread.isMainThread); return false },
            onBusy: { unexpectedCallback = true },
            onStart: { unexpectedCallback = true },
            onProgress: { _ in unexpectedCallback = true },
            onCompletion: { _ in unexpectedCallback = true }
        )
        #expect(coordinator.isBusy == false)
        #expect(unexpectedCallback == false)

        // 2. quitAndWait failure on performSwitch reports error, never relaunches, and clears busy state.
        var switchFailure: Error?
        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { true },
            onBusy: {},
            onStart: {},
            onProgress: { _ in },
            onSuccess: { Issue.record("Switch should not succeed when quitAndWait fails") },
            onFailure: {
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                switchFailure = $0
            }
        )
        try await waitUntilIdle(coordinator)
        #expect(coordinator.isBusy == false)
        #expect(launchCount.value == 0)
        if let err = switchFailure as? ProfileError, case .claudeDidNotQuit = err {
            // expected
        } else {
            Issue.record("Expected .claudeDidNotQuit, got \(String(describing: switchFailure))")
        }

        // 3. quitAndWait failure on performSync reports failure, never launches, and clears busy state.
        var syncFailureOutcome: Result<SyncEngine.Result, Error>?
        coordinator.performSync(
            preflight: { true },
            onBusy: {},
            onStart: {},
            onProgress: { _ in },
            onCompletion: {
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                syncFailureOutcome = $0
            }
        )
        try await waitUntilIdle(coordinator)
        #expect(coordinator.isBusy == false)
        #expect(launchCount.value == 0)
        let unwrappedSyncFailure = try #require(syncFailureOutcome)
        switch unwrappedSyncFailure {
        case .success(let res):
            Issue.record("Expected sync failure, got \(res)")
        case .failure(let err as ProfileError):
            if case .claudeDidNotQuit = err {
                // expected
            } else {
                Issue.record("Expected .claudeDidNotQuit, got \(err)")
            }
        case .failure(let err):
            Issue.record("Expected ProfileError.claudeDidNotQuit, got \(err)")
        }

        // 4. Keychain mismatch error inside switchTo also clears busy state and allows subsequent operations.
        shouldQuitSucceed.value = true
        keyResult.value = .success("wrong-key")
        var keyMismatchError: Error?
        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { true },
            onBusy: {},
            onStart: {},
            onProgress: { _ in },
            onSuccess: { Issue.record("Switch should not succeed on key mismatch") },
            onFailure: {
                #expect(Thread.isMainThread)
                #expect(!coordinator.isBusy)
                keyMismatchError = $0
            }
        )
        try await waitUntilIdle(coordinator)
        #expect(coordinator.isBusy == false)
        #expect(keyMismatchError != nil)
        #expect(launchCount.value == 0)

        // 5. After errors, normal switch succeeds cleanly.
        keyResult.value = .success("key-ok")
        var recoveredSwitchSucceeded = false
        coordinator.performSwitch(
            to: .profile("Alpha"),
            preflight: { true },
            onBusy: {},
            onStart: {},
            onProgress: { _ in },
            onSuccess: { recoveredSwitchSucceeded = true },
            onFailure: { Issue.record("Unexpected switch failure: \($0)") }
        )
        try await waitUntilIdle(coordinator)
        #expect(recoveredSwitchSucceeded)
        #expect(mgr.activeProfile() == "Alpha")
        #expect(launchCount.value == 1)
    }

    // MARK: - Restore

    private func writeDeletedMarker(in dir: URL, sid: String, time: Int64) throws {
        try String(time).write(to: dir.appendingPathComponent("deleted_\(sid)"), atomically: true, encoding: .utf8)
    }

    @Test func restoreRevivesCardsDeletedEverywhereAndLeavesNewerCardsAlone() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let mgr = makeManager(home: home)

        let dirOne = try #require(try setupProfileWithSidebar(in: home, name: "One", uuid: "uuid-1", createSidebar: true))
        let dirTwo = try #require(try setupProfileWithSidebar(in: home, name: "Two", uuid: "uuid-2", createSidebar: true))

        // A backup folder holding card A as it looked before it was deleted.
        let bkRoot = SyncEngine.backupRoot(for: mgr)
        let backup = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: "20260101_000000")
        let backupOne = backup.appendingPathComponent("One")
        try fm.createDirectory(at: backupOne, withIntermediateDirectories: true)
        try writeCard(in: backupOne, sid: "A", title: "Card A", lastActivityAt: 1000)

        // Both accounts today: A was deleted (marker, no local_A.json); B is a
        // brand-new card created after the backup, on both sides.
        try writeDeletedMarker(in: dirOne, sid: "A", time: 2000)
        try writeDeletedMarker(in: dirTwo, sid: "A", time: 2000)
        try writeCard(in: dirOne, sid: "B", title: "Card B", lastActivityAt: 3000)
        try writeCard(in: dirTwo, sid: "B", title: "Card B", lastActivityAt: 3000)

        let result = SyncEngine.restore(manager: mgr, from: backup)
        #expect(result.ok)
        #expect(result.changed == 1)

        for dir in [dirOne, dirTwo] {
            let restored = dir.appendingPathComponent("local_A.json")
            #expect(fm.fileExists(atPath: restored.path))
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: restored)) as? [String: Any])
            #expect(obj["title"] as? String == "Card A")
            #expect(!fm.fileExists(atPath: dir.appendingPathComponent("deleted_A").path))

            // B was never in the backup, so it is left exactly as it was.
            let keptB = dir.appendingPathComponent("local_B.json")
            #expect(fm.fileExists(atPath: keptB.path))
            let bObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: keptB)) as? [String: Any])
            #expect(bObj["title"] as? String == "Card B")
        }
    }

    @Test func restoreTakesItsOwnBackupOfTheLiveStateBeforeWriting() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let mgr = makeManager(home: home)

        let dirOne = try #require(try setupProfileWithSidebar(in: home, name: "One", uuid: "uuid-1", createSidebar: true))
        _ = try #require(try setupProfileWithSidebar(in: home, name: "Two", uuid: "uuid-2", createSidebar: true))

        let bkRoot = SyncEngine.backupRoot(for: mgr)
        let backup = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: "20260101_000000")
        let backupOne = backup.appendingPathComponent("One")
        try fm.createDirectory(at: backupOne, withIntermediateDirectories: true)
        try writeCard(in: backupOne, sid: "A", title: "Card A", lastActivityAt: 1000)

        // Live state right before the restore: a card C that only exists now.
        try writeCard(in: dirOne, sid: "C", title: "Current Card", lastActivityAt: 5000)

        let before = Set(try fm.contentsOfDirectory(atPath: bkRoot.path).filter { $0.hasPrefix("列表同步_") })
        let result = SyncEngine.restore(manager: mgr, from: backup)
        #expect(result.ok)

        let after = Set(try fm.contentsOfDirectory(atPath: bkRoot.path).filter { $0.hasPrefix("列表同步_") })
        let newBackups = after.subtracting(before)
        #expect(newBackups.count == 1)
        let newBackup = bkRoot.appendingPathComponent(try #require(newBackups.first))

        // The new backup folder holds the pre-restore state (card C, from One).
        let savedCard = newBackup.appendingPathComponent("One").appendingPathComponent("local_C.json")
        #expect(fm.fileExists(atPath: savedCard.path))
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: savedCard)) as? [String: Any])
        #expect(obj["title"] as? String == "Current Card")
    }

    @Test func restoreRefusesWhileClaudeIsRunning() throws {
        let home = makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        let runningMgr = makeManager(
            home: home,
            claudeApp: ClaudeAppHooks(isRunning: { true }, quitAndWait: { _ in true }, launch: {})
        )

        _ = try #require(try setupProfileWithSidebar(in: home, name: "One", uuid: "uuid-1", createSidebar: true))
        _ = try #require(try setupProfileWithSidebar(in: home, name: "Two", uuid: "uuid-2", createSidebar: true))

        let bkRoot = SyncEngine.backupRoot(for: runningMgr)
        let backup = try SyncEngine.createBackupDirectory(in: bkRoot, stamp: "20260101_000000")
        let backupOne = backup.appendingPathComponent("One")
        try fm.createDirectory(at: backupOne, withIntermediateDirectories: true)
        try writeCard(in: backupOne, sid: "A", title: "Card A", lastActivityAt: 1000)

        let result = SyncEngine.restore(manager: runningMgr, from: backup)
        #expect(result.ok == false)
        #expect(result.output == "恢复要先退出 Claude App")
    }
}
