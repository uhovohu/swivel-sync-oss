import Foundation
import Testing
@testable import SwivelCore

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { self.storage = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}

/// Round-trips the on-disk profile/state logic against a temp home, so it
/// never touches the user's real Claude/Swivel data. Keychain and Claude app
/// operations use injected fakes. Run the blocking filesystem/fault tests in
/// sequence; the state-lock and mutation-gate tests exercise their own concurrency.
@Suite("ProfileManager", .serialized)
struct ProfileManagerTests {
    let home: URL
    let manager: ProfileManager
    /// Every call the default manager makes into its Claude app hooks.
    private let defaultHookCalls = LockedBox<[String]>([])

    /// Fake keychain + Claude app hooks: no test may reach the real keychain
    /// or quit/launch the user's Claude.
    private static func fakeHooks(recording calls: LockedBox<[String]>? = nil) -> ClaudeAppHooks {
        ClaudeAppHooks(
            isRunning: { calls?.value.append("isRunning"); return false },
            quitAndWait: { _ in calls?.value.append("quit"); return true },
            launch: { calls?.value.append("launch") }
        )
    }

    private static func makeFakeManager(home: URL, cleanStaging: Bool = true,
                                recording calls: LockedBox<[String]>? = nil) -> ProfileManager {
        ProfileManager(
            home: home,
            cleanStaging: cleanStaging,
            keychainReader: { "suite-fake-key" },
            claudeApp: fakeHooks(recording: calls)
        )
    }

    init() {
        home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("swivel-test-\(UUID().uuidString)")
        manager = Self.makeFakeManager(home: home, recording: defaultHookCalls)
    }

    /// Lay down a profile directory the way a save would, without the
    /// keychain-coupled `saveCurrent`.
    private func makeProfile(_ name: String) throws {
        let dir = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles")
            .appendingPathComponent(name)
            .appendingPathComponent("Claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "x".write(to: dir.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: home)
    }

    @Test func colorRoundTrip() throws {
        defer { cleanup() }
        #expect(manager.profileColorHex(for: "Work") == nil)
        try manager.setProfileColorHex("#BE3A3A", for: "Work")
        #expect(manager.profileColorHex(for: "Work") == "#BE3A3A")
        try manager.setProfileColorHex(nil, for: "Work")
        #expect(manager.profileColorHex(for: "Work") == nil)
    }

    @Test func colorPersistsAcrossInstances() throws {
        defer { cleanup() }
        try manager.setProfileColorHex("#3559A1", for: "Personal")
        let reopened = Self.makeFakeManager(home: home)
        #expect(reopened.profileColorHex(for: "Personal") == "#3559A1")
    }

    @Test func listProfilesIsAlphabetical() throws {
        defer { cleanup() }
        #expect(manager.listProfiles() == [])
        try makeProfile("Work")
        try makeProfile("Personal")
        #expect(manager.listProfiles() == ["Personal", "Work"])
    }

    @Test func snapshotDirResolvesOnlyForExisting() throws {
        defer { cleanup() }
        #expect(manager.snapshotClaudeDir(for: "Ghost") == nil)
        try makeProfile("Real")
        #expect(manager.snapshotClaudeDir(for: "Real") != nil)
    }

    @Test func deleteRemovesProfile() throws {
        defer { cleanup() }
        try makeProfile("Temp")
        #expect(manager.listProfiles().contains("Temp"))
        try manager.delete(profile: "Temp")
        #expect(manager.listProfiles().contains("Temp") == false)
    }

    @Test func concurrentStateChangesPreserveEveryKey() throws {
        defer { cleanup() }
        // Exercise both top-level settings and nested color read/modify/write
        // operations on the same manager used by the UI and background switch.
        DispatchQueue.concurrentPerform(iterations: 80) { index in
            if index.isMultiple(of: 2) {
                try? manager.setStateValue("setting-\(index)", index)
            } else {
                try? manager.setProfileColorHex("#3559A1", for: "account-\(index)")
            }
        }
        let file = home.appendingPathComponent("Library/Application Support/Swivel/state.json")
        let state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let colors = try #require(state["colors"] as? [String: String])
        for index in 0..<80 {
            if index.isMultiple(of: 2) {
                #expect(state["setting-\(index)"] as? Int == index)
            } else {
                #expect(colors["account-\(index)"] == "#3559A1")
            }
        }
    }

    @Test func activeAccountCannotBeDeleted() throws {
        defer { cleanup() }
        try makeProfile("Live")
        try manager.setStateValue("activeProfile", "Live")
        #expect(throws: ProfileError.self) { try manager.delete(profile: "Live") }
        #expect(manager.listProfiles().contains("Live"))
    }

    @Test func deleteClearsEveryAccountReference() throws {
        defer { cleanup() }
        try makeProfile("Temp")
        try makeProfile("Keep")
        try manager.setStateValue("activeProfile", "Keep")
        for key in ["usageDisabled", "order", "syncDisabled"] {
            try manager.setStateValue(key, ["Temp", "Keep"])
        }
        try manager.setStateValue("syncDirOverrides", ["Temp": "/temp", "Keep": "/keep"])
        try manager.setProfileColorHex("#3559A1", for: "Temp")
        try manager.setProfileColorHex("#BE3A3A", for: "Keep")

        try manager.delete(profile: "Temp")

        #expect(manager.activeProfile() == "Keep")
        #expect(manager.usageDisabled() == ["Keep"])
        #expect(manager.syncDisabledSides() == ["Keep"])
        #expect(manager.syncDirOverrides() == ["Keep": "/keep"])
        #expect(manager.profileColorHex(for: "Temp") == nil)
        #expect(manager.profileColorHex(for: "Keep") == "#BE3A3A")
        // A newly created account with that name must not inherit old flags.
        try makeProfile("Temp")
        #expect(!manager.usageDisabled().contains("Temp"))
        #expect(manager.listProfiles() == ["Keep", "Temp"])
    }

    // MARK: - Backup ring + restore (keychain-free file logic)

    @Test func listBackupsNewestFirst() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let profileDir = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/P")
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        for stamp in ["20260101-090000", "20260301-090000", "20260201-090000"] {
            try fm.createDirectory(
                at: profileDir.appendingPathComponent("Claude.backup.\(stamp)"),
                withIntermediateDirectories: true
            )
        }
        let names = manager.listBackups(for: "P").map { $0.directoryName }
        #expect(names == [
            "Claude.backup.20260301-090000",
            "Claude.backup.20260201-090000",
            "Claude.backup.20260101-090000",
        ])
    }

    @Test func listBackupsOrdersSameTimestampSuffixesNewestFirst() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let profileDir = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/P")
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        // Same-second collisions rotate to "-1", "-2", ... suffixes; they must
        // still be recognized (not skipped) and ordered newest-suffix-first
        // within that timestamp, ahead of an older plain timestamp.
        for name in ["Claude.backup.20260301-090000", "Claude.backup.20260301-090000-2",
                     "Claude.backup.20260301-090000-1", "Claude.backup.20260101-090000"] {
            try fm.createDirectory(at: profileDir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let names = manager.listBackups(for: "P").map { $0.directoryName }
        #expect(names == [
            "Claude.backup.20260301-090000-2",
            "Claude.backup.20260301-090000-1",
            "Claude.backup.20260301-090000",
            "Claude.backup.20260101-090000",
        ])
    }

    @Test func sweepsOrphanedRestoreStaging() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let swivelRoot = home.appendingPathComponent("Library/Application Support/Swivel")
        let orphan = swivelRoot.appendingPathComponent(".restore-staging-\(UUID().uuidString)")
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        #expect(fm.fileExists(atPath: orphan.path))
        _ = Self.makeFakeManager(home: home)   // init runs the orphan sweep
        #expect(fm.fileExists(atPath: orphan.path) == false)
    }

    @Test func sweepsOrphanedSnapshotStaging() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let orphan = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/P")
            .appendingPathComponent(".staging-\(UUID().uuidString)")
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        _ = Self.makeFakeManager(home: home)
        #expect(fm.fileExists(atPath: orphan.path) == false)
    }

    @Test func cliModePreservesActiveStagingDirectories() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let restoreOrphan = home
            .appendingPathComponent("Library/Application Support/Swivel")
            .appendingPathComponent(".restore-staging-\(UUID().uuidString)")
        let snapshotOrphan = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/P")
            .appendingPathComponent(".staging-\(UUID().uuidString)")
        try fm.createDirectory(at: restoreOrphan, withIntermediateDirectories: true)
        try fm.createDirectory(at: snapshotOrphan, withIntermediateDirectories: true)

        _ = Self.makeFakeManager(home: home, cleanStaging: false)
        #expect(fm.fileExists(atPath: restoreOrphan.path))
        #expect(fm.fileExists(atPath: snapshotOrphan.path))

        _ = Self.makeFakeManager(home: home, cleanStaging: true)
        #expect(fm.fileExists(atPath: restoreOrphan.path) == false)
        #expect(fm.fileExists(atPath: snapshotOrphan.path) == false)
    }

    // MARK: - Atomic snapshot staging + keychain + plist (Items 1, 2, 26, 39)

    private func makeTestableManager(
        keyResult: LockedBox<Result<String, Error>>,
        claudeApp: ClaudeAppHooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in true },
            launch: {}
        )
    ) -> ProfileManager {
        ProfileManager(
            home: home,
            cleanStaging: false,
            keychainReader: { try keyResult.value.get() },
            claudeApp: claudeApp
        )
    }

    private func writeLiveSession(
        _ token: String,
        plistContent: String? = nil,
        accountUUID: String? = nil
    ) throws {
        let fm = FileManager.default
        let liveDir = home.appendingPathComponent("Library/Application Support/Claude")
        try fm.createDirectory(at: liveDir, withIntermediateDirectories: true)
        try token.write(to: liveDir.appendingPathComponent("Cookies"), atomically: true, encoding: .utf8)

        let configURL = liveDir.appendingPathComponent("config.json")
        if let accountUUID = accountUUID {
            let cfgData = try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": accountUUID])
            try cfgData.write(to: configURL, options: .atomic)
        } else if fm.fileExists(atPath: configURL.path) {
            try fm.removeItem(at: configURL)
        }

        let plistURL = home.appendingPathComponent("Library/Preferences/com.anthropic.claudefordesktop.plist")
        if let plistContent = plistContent {
            try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)
        } else if fm.fileExists(atPath: plistURL.path) {
            try fm.removeItem(at: plistURL)
        }
    }

    @Test func failedNewSaveLeavesNoProfileOrChangedActivePointer() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("key-1"))
        let mgr = makeTestableManager(keyResult: keyBox)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("session-A")
        let savedA = try mgr.saveCurrent(as: "Alpha")
        #expect(savedA == "Alpha")
        #expect(mgr.activeProfile() == "Alpha")

        // Simulate manual re-login followed by a failing keychain read on Add Account.
        try writeLiveSession("session-B")
        keyBox.value = .failure(KeychainError.runFailed(44, "denied"))
        #expect(throws: ProfileError.self) {
            try mgr.saveCurrent(as: "Beta")
        }

        let betaDir = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Beta")
        #expect(fm.fileExists(atPath: betaDir.path) == false)
        #expect(mgr.listProfiles() == ["Alpha"])
        #expect(mgr.activeProfile() == "Alpha")
    }

    @Test func failedOverwriteOrUpdateKeepsCommittedSnapshotAndBackupsIntact() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("key-v1"))
        let mgr = makeTestableManager(keyResult: keyBox)

        try writeLiveSession("session-v1", plistContent: "plist-v1")
        try mgr.saveCurrent(as: "Work")

        // Keychain failure during overwrite and updateCurrent must leave v1 untouched.
        try writeLiveSession("session-v2", plistContent: "plist-v2")
        keyBox.value = .failure(KeychainError.runFailed(1, "keychain locked"))
        #expect(throws: ProfileError.self) {
            try mgr.saveCurrent(as: "Work")
        }
        #expect(throws: ProfileError.self) {
            try mgr.updateCurrent()
        }

        let profileDir = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Work")
        let savedCookies = try String(contentsOf: profileDir.appendingPathComponent("Claude/Cookies"), encoding: .utf8)
        let savedKey = try String(contentsOf: profileDir.appendingPathComponent("safe_storage.key"), encoding: .utf8)
        let savedPlist = try String(contentsOf: profileDir.appendingPathComponent("com.anthropic.claudefordesktop.plist"), encoding: .utf8)
        #expect(savedCookies == "session-v1")
        #expect(savedKey == "key-v1")
        #expect(savedPlist == "plist-v1")
        #expect(mgr.listBackups(for: "Work").isEmpty)

        // Copy failure mid-staging must also leave v1 untouched without rotating away Claude/.
        keyBox.value = .success("key-v2")
        let unreadable = home.appendingPathComponent("Library/Application Support/Claude/Unreadable")
        try "secret".write(to: unreadable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }

        #expect(throws: ProfileError.self) {
            try mgr.updateCurrent()
        }
        let afterFailCookies = try String(contentsOf: profileDir.appendingPathComponent("Claude/Cookies"), encoding: .utf8)
        let afterFailKey = try String(contentsOf: profileDir.appendingPathComponent("safe_storage.key"), encoding: .utf8)
        #expect(afterFailCookies == "session-v1")
        #expect(afterFailKey == "key-v1")
        #expect(mgr.listBackups(for: "Work").isEmpty)
    }

    @Test func missingPreferencesPlistIsCleanedOnSaveAndRestore() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("same-key"))
        let mgr = makeTestableManager(keyResult: keyBox)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("cookies-with-plist", plistContent: "prefs-A")
        try mgr.saveCurrent(as: "WithPlist")

        try writeLiveSession("cookies-no-plist", plistContent: nil)
        try mgr.saveCurrent(as: "NoPlist")

        let livePlist = home.appendingPathComponent("Library/Preferences/com.anthropic.claudefordesktop.plist")
        let withPlistSaved = home.appendingPathComponent("Library/Application Support/Swivel/profiles/WithPlist/com.anthropic.claudefordesktop.plist")
        let noPlistSaved = home.appendingPathComponent("Library/Application Support/Swivel/profiles/NoPlist/com.anthropic.claudefordesktop.plist")
        #expect(fm.fileExists(atPath: withPlistSaved.path))
        #expect(fm.fileExists(atPath: noPlistSaved.path) == false)

        // Switching to WithPlist installs its plist; switching to NoPlist removes the live plist.
        try mgr.switchTo(profile: "WithPlist") { _ in }
        #expect(try String(contentsOf: livePlist, encoding: .utf8) == "prefs-A")

        try mgr.switchTo(profile: "NoPlist") { _ in }
        #expect(fm.fileExists(atPath: livePlist.path) == false)

        // Updating WithPlist after its live plist disappears removes the saved plist too.
        try mgr.switchTo(profile: "WithPlist") { _ in }
        #expect(fm.fileExists(atPath: livePlist.path))
        try fm.removeItem(at: livePlist)
        try mgr.updateCurrent()
        #expect(fm.fileExists(atPath: withPlistSaved.path) == false)
    }

    @Test func desktopConfigIsSharedAcrossAccounts() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("same-key"))
        let mgr = makeTestableManager(keyResult: keyBox)
        try mgr.setStateValue("syncOnSwitch", false)
        let liveConfig = home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        let profiles = home.appendingPathComponent("Library/Application Support/Swivel/profiles")

        try writeLiveSession("cookies-A")
        try "mcp-shared".write(to: liveConfig, atomically: true, encoding: .utf8)
        try mgr.saveCurrent(as: "Alpha")
        try writeLiveSession("cookies-B")
        try mgr.saveCurrent(as: "Beta")
        #expect(fm.fileExists(atPath: profiles.appendingPathComponent("Alpha/Claude/claude_desktop_config.json").path) == false)

        // A snapshot saved before the config was shared still holds its own copy.
        try "mcp-old".write(to: profiles.appendingPathComponent("Alpha/Claude/claude_desktop_config.json"),
                            atomically: true, encoding: .utf8)
        try mgr.switchTo(profile: "Alpha") { _ in }
        #expect(try String(contentsOf: liveConfig, encoding: .utf8) == "mcp-shared")
        try mgr.switchTo(profile: "Beta") { _ in }
        #expect(try String(contentsOf: liveConfig, encoding: .utf8) == "mcp-shared")
    }

    @Test func switchKeychainCheckSkipsUnreadableAndRejectsMismatch() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("key-A"))
        let mgr = makeTestableManager(keyResult: keyBox)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("session-A")
        try mgr.saveCurrent(as: "AccountA")
        try writeLiveSession("session-B")
        try mgr.saveCurrent(as: "AccountB")

        // Readable mismatch aborts before modifying live session.
        keyBox.value = .success("reinstalled-different-key")
        #expect(throws: ProfileError.self) {
            try mgr.switchTo(profile: "AccountA") { _ in }
        }
        let liveCookies = home.appendingPathComponent("Library/Application Support/Claude/Cookies")
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-B")
        #expect(mgr.activeProfile() == "AccountB")

        // Keychain read failure skips verification and allows the switch.
        keyBox.value = .failure(KeychainError.runFailed(1, "unavailable"))
        try mgr.switchTo(profile: "AccountA") { _ in }
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-A")
        #expect(mgr.activeProfile() == "AccountA")

        // Missing safe_storage.key on target also skips verification.
        let keyFileB = home.appendingPathComponent("Library/Application Support/Swivel/profiles/AccountB/safe_storage.key")
        try fm.removeItem(at: keyFileB)
        keyBox.value = .success("another-key")
        try mgr.switchTo(profile: "AccountB") { _ in }
        #expect(mgr.activeProfile() == "AccountB")
    }

    // MARK: - Naming, reserved names, rename lock & migration

    @Test func saveAndRenameRejectCaseInsensitiveNameCollisions() throws {
        defer { cleanup() }
        try writeLiveSession("original")
        try manager.saveCurrent(as: "Work")
        #expect(manager.existingProfileName(matching: "work") == nil)
        try writeLiveSession("replacement")
        #expect(throws: ProfileError.self) { try manager.saveCurrent(as: "work") }
        #expect(throws: ProfileError.self) { try manager.rename(profile: "Work", to: "work") }
        try manager.saveCurrent(as: "Other")
        #expect(throws: ProfileError.self) { try manager.rename(profile: "Other", to: "WORK") }
        #expect(try String(contentsOf: #require(manager.snapshotClaudeDir(for: "Work"))
            .appendingPathComponent("Cookies"), encoding: .utf8) == "original")
        #expect(manager.listBackups(for: "Work").isEmpty)
    }

    @Test func successfulSavesReplaceMetadataAndKeepThreeBackups() throws {
        defer { cleanup() }
        let key = LockedBox<Result<String, Error>>(.success("key-0"))
        let mgr = makeTestableManager(keyResult: key)
        let profile = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Work")
        for i in 0...4 {
            key.value = .success("key-\(i)")
            try writeLiveSession("session-\(i)", plistContent: "plist-\(i)")
            try mgr.saveCurrent(as: "Work")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i) * 60)],
                                                 ofItemAtPath: profile.appendingPathComponent("Claude").path)
        }
        #expect(try String(contentsOf: profile.appendingPathComponent("Claude/Cookies"), encoding: .utf8) == "session-4")
        #expect(try String(contentsOf: profile.appendingPathComponent("safe_storage.key"), encoding: .utf8) == "key-4")
        #expect(try String(contentsOf: profile.appendingPathComponent("com.anthropic.claudefordesktop.plist"), encoding: .utf8) == "plist-4")
        let backups = mgr.listBackups(for: "Work")
        #expect(backups.count == 3)
        let sessions = try backups.map {
            try String(contentsOf: profile.appendingPathComponent($0.directoryName).appendingPathComponent("Cookies"), encoding: .utf8)
        }
        #expect(sessions == ["session-3", "session-2", "session-1"])
    }

    @Test func claude3pIsReservedForAddAndRename() throws {
        defer { cleanup() }
        let keyBox = LockedBox<Result<String, Error>>(.success("key"))
        let mgr = makeTestableManager(keyResult: keyBox)
        try writeLiveSession("v1")
        try mgr.saveCurrent(as: "Personal")

        for reserved in ["Claude-3p", "claude-3p", "CLAUDE-3P"] {
            #expect(throws: ProfileError.self) {
                try mgr.saveCurrent(as: reserved)
            }
            #expect(throws: ProfileError.self) {
                try mgr.rename(profile: "Personal", to: reserved)
            }
        }
    }

    @Test func renameMigratesSyncDisabledAndSyncDirOverrides() throws {
        defer { cleanup() }
        try makeProfile("Old")
        try makeProfile("Other")
        let insideOld = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/Old/Claude/cards")
        try FileManager.default.createDirectory(at: insideOld, withIntermediateDirectories: true)

        try manager.setStateValue("syncDisabled", ["Old", "Other"])
        try manager.setStateValue("syncDirOverrides", [
            "Old": insideOld.path,
            "Other": "/external/other"
        ])

        try manager.rename(profile: "Old", to: "New")

        let expectedInsideNew = home
            .appendingPathComponent("Library/Application Support/Swivel/profiles/New/Claude/cards")
            .path
        #expect(manager.syncDisabledSides() == ["New", "Other"])
        #expect(manager.syncDirOverrides() == [
            "New": expectedInsideNew,
            "Other": "/external/other"
        ])

        // External override paths stay unchanged when renamed again.
        try manager.setStateValue("syncDirOverrides", ["New": "/external/new"])
        try manager.rename(profile: "New", to: "Final")
        #expect(manager.syncDirOverrides() == ["Final": "/external/new"])
    }

    @Test func renameFailsWithBusyWhileSwitchHoldsMutationGate() throws {
        defer { cleanup() }
        let enteredQuit = DispatchSemaphore(value: 0)
        let releaseQuit = DispatchSemaphore(value: 0)
        let keyBox = LockedBox<Result<String, Error>>(.success("key"))
        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in
                enteredQuit.signal()
                _ = releaseQuit.wait(timeout: .now() + 5)
                return true
            },
            launch: {}
        )
        let mgr = makeTestableManager(keyResult: keyBox, claudeApp: hooks)
        try mgr.setStateValue("syncOnSwitch", false)
        try writeLiveSession("a")
        try mgr.saveCurrent(as: "Alpha")
        try writeLiveSession("b")
        try mgr.saveCurrent(as: "Beta")

        let mgrBox = LockedBox(mgr)
        let switchDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? mgrBox.value.switchTo(profile: "Alpha") { _ in }
            switchDone.signal()
        }
        #expect(enteredQuit.wait(timeout: .now() + 5) == .success)

        // While switchTo holds mutationGate, rename must immediately throw .busy.
        do {
            try mgr.rename(profile: "Beta", to: "Gamma")
            Issue.record("Expected rename to throw .busy while switch is in flight")
        } catch let error as ProfileError {
            if case .busy = error {
                // expected
            } else {
                Issue.record("Expected .busy, got \(error)")
            }
        }

        releaseQuit.signal()
        #expect(switchDone.wait(timeout: .now() + 5) == .success)
        #expect(mgr.listProfiles() == ["Alpha", "Beta"])
    }

    // MARK: - Account identity and incomplete-switch protection

    @Test func failedAddThenSwitchOrUpdateRejectsIdentityMismatchAndProtectsSavedSnapshot() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("key-shared"))
        let quitCount = LockedBox(0)
        let launchCount = LockedBox(0)
        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in
                quitCount.value += 1
                return true
            },
            launch: {
                launchCount.value += 1
            }
        )
        let mgr = makeTestableManager(keyResult: keyBox, claudeApp: hooks)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("session-A", accountUUID: "uuid-A")
        try mgr.saveCurrent(as: "Alpha")
        try writeLiveSession("session-C", accountUUID: "uuid-C")
        try mgr.saveCurrent(as: "Gamma")

        try mgr.switchTo(profile: "Alpha") { _ in }
        #expect(mgr.activeProfile() == "Alpha")
        let baselineQuits = quitCount.value
        let baselineLaunches = launchCount.value

        // User manually signs into Beta in Claude; Add Account fails on keychain read.
        try writeLiveSession("session-B", accountUUID: "uuid-B")
        keyBox.value = .failure(KeychainError.runFailed(44, "denied"))
        #expect(throws: ProfileError.self) {
            try mgr.saveCurrent(as: "Beta")
        }
        #expect(mgr.activeProfile() == "Alpha")

        // Keychain recovers, but live is still Beta while activeProfile is Alpha.
        // Switching to Gamma must reject the mismatch after quitting, without saving Beta into Alpha.
        keyBox.value = .success("key-shared")
        do {
            try mgr.switchTo(profile: "Gamma") { _ in }
            Issue.record("Expected switchTo to reject account identity mismatch")
        } catch let error as ProfileError {
            if case .accountIdentityMismatch(let expected) = error {
                #expect(expected == "Alpha")
            } else {
                Issue.record("Expected .accountIdentityMismatch, got \(error)")
            }
        }
        #expect(quitCount.value == baselineQuits + 1)
        #expect(launchCount.value == baselineLaunches)

        // updateCurrent must also reject rather than overwriting Alpha with Beta.
        do {
            try mgr.updateCurrent()
            Issue.record("Expected updateCurrent to reject account identity mismatch")
        } catch let error as ProfileError {
            if case .accountIdentityMismatch(let expected) = error {
                #expect(expected == "Alpha")
            } else {
                Issue.record("Expected .accountIdentityMismatch, got \(error)")
            }
        }

        let alphaCookies = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Alpha/Claude/Cookies")
        let alphaConfig = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Alpha/Claude/config.json")
        #expect(try String(contentsOf: alphaCookies, encoding: .utf8) == "session-A")
        #expect(SyncEngine.accountUUID(configAt: alphaConfig) == "uuid-A")
        #expect(mgr.activeProfile() == "Alpha")

        let liveCookies = home.appendingPathComponent("Library/Application Support/Claude/Cookies")
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-B")

        // Once the user saves Beta via Add Account, switching to Gamma succeeds cleanly.
        try mgr.saveCurrent(as: "Beta")
        #expect(mgr.activeProfile() == "Beta")
        try mgr.switchTo(profile: "Gamma") { _ in }
        #expect(mgr.activeProfile() == "Gamma")
        #expect(try String(contentsOf: alphaCookies, encoding: .utf8) == "session-A")
        let betaCookies = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Beta/Claude/Cookies")
        #expect(try String(contentsOf: betaCookies, encoding: .utf8) == "session-B")
        _ = fm
    }

    @Test func incompleteSwitchBlocksSaveBackUntilResolvedAndStalePlistRemovalFailureDoesNotAbort() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("same-key"))
        let launchCount = LockedBox(0)
        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in true },
            launch: { launchCount.value += 1 }
        )
        let mgr = makeTestableManager(keyResult: keyBox, claudeApp: hooks)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("session-A", plistContent: "plist-A", accountUUID: "uuid-A")
        try mgr.saveCurrent(as: "Alpha")
        try writeLiveSession("session-B", plistContent: "plist-B", accountUUID: "uuid-B")
        try mgr.saveCurrent(as: "Beta")
        try writeLiveSession("session-NP", plistContent: nil, accountUUID: "uuid-NP")
        try mgr.saveCurrent(as: "NoPlist")

        let prefsDir = home.appendingPathComponent("Library/Preferences")
        let livePlist = prefsDir.appendingPathComponent("com.anthropic.claudefordesktop.plist")
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prefsDir.path) }

        // 1. Stale plist removal failure during switch to NoPlist must NOT abort the switch.
        try mgr.switchTo(profile: "Alpha") { _ in }
        #expect(fm.fileExists(atPath: livePlist.path))
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: prefsDir.path)
        try mgr.switchTo(profile: "NoPlist") { _ in }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prefsDir.path)

        #expect(mgr.activeProfile() == "NoPlist")
        #expect(mgr.incompleteSwitchTarget() == nil)
        let liveCookies = home.appendingPathComponent("Library/Application Support/Claude/Cookies")
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-NP")

        // 2. Restore failure mid-Phase-2 (after live Claude/ became Beta, while writing Beta's plist fails)
        // must mark the switch incomplete rather than leaving activeProfile == "Alpha".
        try mgr.switchTo(profile: "Alpha") { _ in }
        #expect(mgr.activeProfile() == "Alpha")
        try fm.removeItem(at: livePlist)
        let launchesBeforeFail = launchCount.value
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: prefsDir.path)

        #expect(throws: ProfileError.self) {
            try mgr.switchTo(profile: "Beta") { _ in }
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prefsDir.path)

        #expect(launchCount.value == launchesBeforeFail)
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-B")
        #expect(mgr.activeProfile() == nil)
        #expect(mgr.incompleteSwitchTarget() == "Beta")

        // Subsequent switchTo and updateCurrent must refuse automatic save-back and report incompleteSwitch.
        do {
            try mgr.switchTo(profile: "NoPlist") { _ in }
            Issue.record("Expected switchTo to throw .incompleteSwitch")
        } catch let error as ProfileError {
            if case .incompleteSwitch(let target) = error {
                #expect(target == "Beta")
            } else {
                Issue.record("Expected .incompleteSwitch, got \(error)")
            }
        }
        do {
            try mgr.updateCurrent()
            Issue.record("Expected updateCurrent to throw .incompleteSwitch")
        } catch let error as ProfileError {
            if case .incompleteSwitch(let target) = error {
                #expect(target == "Beta")
            } else {
                Issue.record("Expected .incompleteSwitch, got \(error)")
            }
        }

        // Alpha's saved snapshot must remain untouched.
        let alphaSavedCookies = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Alpha/Claude/Cookies")
        #expect(try String(contentsOf: alphaSavedCookies, encoding: .utf8) == "session-A")

        // Re-saving via Add Account clears incompleteSwitch and restores normal switching.
        try mgr.saveCurrent(as: "Beta")
        #expect(mgr.activeProfile() == "Beta")
        #expect(mgr.incompleteSwitchTarget() == nil)
        try mgr.switchTo(profile: "NoPlist") { _ in }
        #expect(mgr.activeProfile() == "NoPlist")
    }

    // MARK: - Review batch 1b follow-ups

    @Test func defaultSuiteManagerUsesFakeKeychainAndClaudeHooks() throws {
        defer { cleanup() }
        #expect(manager.isClaudeRunning() == false)
        // Stop before anything else if the default manager is not the fake one.
        try #require(defaultHookCalls.value == ["isRunning"])

        try writeLiveSession("session-default")
        try manager.saveCurrent(as: "Default")
        let keyFile = home.appendingPathComponent("Library/Application Support/Swivel/profiles/Default/safe_storage.key")
        #expect(try String(contentsOf: keyFile, encoding: .utf8) == "suite-fake-key")
        #expect(defaultHookCalls.value == ["isRunning"])
    }

    @Test func incompleteSwitchAllowsRetryToSameTargetWithoutSaveBack() throws {
        defer { cleanup() }
        let fm = FileManager.default
        let keyBox = LockedBox<Result<String, Error>>(.success("same-key"))
        let launchCount = LockedBox(0)
        let hooks = ClaudeAppHooks(
            isRunning: { false },
            quitAndWait: { _ in true },
            launch: { launchCount.value += 1 }
        )
        let mgr = makeTestableManager(keyResult: keyBox, claudeApp: hooks)
        try mgr.setStateValue("syncOnSwitch", false)

        try writeLiveSession("session-A", plistContent: "plist-A", accountUUID: "uuid-A")
        try mgr.saveCurrent(as: "Alpha")
        try writeLiveSession("session-B", plistContent: "plist-B", accountUUID: "uuid-B")
        try mgr.saveCurrent(as: "Beta")
        try writeLiveSession("session-C", plistContent: "plist-C", accountUUID: "uuid-C")
        try mgr.saveCurrent(as: "Gamma")
        try mgr.switchTo(profile: "Alpha") { _ in }

        // Fail the restore to Beta half-way (live Claude/ already Beta, plist write fails).
        let prefsDir = home.appendingPathComponent("Library/Preferences")
        try fm.removeItem(at: prefsDir.appendingPathComponent("com.anthropic.claudefordesktop.plist"))
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prefsDir.path) }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: prefsDir.path)
        #expect(throws: ProfileError.self) {
            try mgr.switchTo(profile: "Beta") { _ in }
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prefsDir.path)
        #expect(mgr.incompleteSwitchTarget() == "Beta")

        // Make the live folder a mix that must never be saved into any account.
        let liveCookies = home.appendingPathComponent("Library/Application Support/Claude/Cookies")
        try "mixed-state".write(to: liveCookies, atomically: true, encoding: .utf8)

        let alphaBackupsBefore = mgr.listBackups(for: "Alpha").count
        let betaBackupsBefore = mgr.listBackups(for: "Beta").count
        let gammaBackupsBefore = mgr.listBackups(for: "Gamma").count
        let launchesBefore = launchCount.value

        // Another target is still refused.
        do {
            try mgr.switchTo(profile: "Gamma") { _ in }
            Issue.record("Expected switchTo(Gamma) to throw .incompleteSwitch")
        } catch let error as ProfileError {
            if case .incompleteSwitch(let target) = error {
                #expect(target == "Beta")
                #expect(error.localizedDescription.contains("再切换到「Beta」重试"))
            } else {
                Issue.record("Expected .incompleteSwitch, got \(error)")
            }
        }
        #expect(launchCount.value == launchesBefore)

        // Retrying the exact same target finishes the switch.
        try mgr.switchTo(profile: "Beta") { _ in }
        #expect(mgr.activeProfile() == "Beta")
        #expect(mgr.incompleteSwitchTarget() == nil)
        #expect(launchCount.value == launchesBefore + 1)
        #expect(try String(contentsOf: liveCookies, encoding: .utf8) == "session-B")

        // Nothing was saved back: every saved snapshot and backup count is unchanged.
        let profiles = home.appendingPathComponent("Library/Application Support/Swivel/profiles")
        #expect(try String(contentsOf: profiles.appendingPathComponent("Alpha/Claude/Cookies"), encoding: .utf8) == "session-A")
        #expect(try String(contentsOf: profiles.appendingPathComponent("Beta/Claude/Cookies"), encoding: .utf8) == "session-B")
        #expect(try String(contentsOf: profiles.appendingPathComponent("Gamma/Claude/Cookies"), encoding: .utf8) == "session-C")
        #expect(mgr.listBackups(for: "Alpha").count == alphaBackupsBefore)
        #expect(mgr.listBackups(for: "Beta").count == betaBackupsBefore)
        #expect(mgr.listBackups(for: "Gamma").count == gammaBackupsBefore)

        // Normal switching works again afterwards.
        try mgr.switchTo(profile: "Gamma") { _ in }
        #expect(mgr.activeProfile() == "Gamma")
    }

    @Test func deletingIncompleteSwitchTargetClearsMarker() throws {
        defer { cleanup() }
        try makeProfile("Beta")
        try makeProfile("Gamma")
        try makeProfile("Delta")

        // Marker pointing at another account survives a delete.
        try manager.setStateValue("incompleteSwitch", "Gamma")
        try manager.delete(profile: "Delta")
        #expect(manager.incompleteSwitchTarget() == "Gamma")

        // Deleting the marker's exact target clears it.
        try manager.setStateValue("incompleteSwitch", "Beta")
        try manager.delete(profile: "Beta")
        #expect(manager.incompleteSwitchTarget() == nil)
        #expect(manager.listProfiles() == ["Gamma"])
    }

}
