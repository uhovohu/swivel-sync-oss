import Foundation
import os.log

enum ProfileError: LocalizedError {
    case claudeDirMissing
    case profileNotFound(String)
    case invalidName(String)
    case keychainReadFailed(String)
    case claudeDidNotQuit
    case ioFailure(String)
    case manifestMismatch(String)
    case busy
    case activeAccount(String)
    case listSyncFailed(String)
    case accountIdentityMismatch(String)
    case incompleteSwitch(String)
    case gatewayActive

    var errorDescription: String? {
        switch self {
        case .claudeDirMissing: return "找不到 Claude 桌面版的数据目录，请先打开一次 Claude。"
        case .profileNotFound(let n): return "找不到账号「\(n)」。"
        case .invalidName(let n): return "账号名不可用：\(n)"
        case .keychainReadFailed(let m): return "读取钥匙串失败：\(m)"
        case .claudeDidNotQuit: return "Claude 没能及时退出，请手动关掉后再试。"
        case .ioFailure(let m): return "文件操作失败：\(m)"
        case .manifestMismatch(let m): return "账号快照完整性检查失败：\(m)。请重新登录后再保存这个账号。"
        case .busy: return "另一个账号操作正在进行，请稍后再试。"
        case .activeAccount(let name):
            return "\(name) 是当前登录的账号。先切换到别的账号，再做这个操作。"
        case .listSyncFailed(let output):
            return "侧边栏列表同步失败，已取消这次切换。登录状态没有改动，Claude 没有重新打开，需要时请自己打开。\n\n\(output)"
        case .accountIdentityMismatch(let name):
            return "Claude 当前登录的账号与记录的当前账号「\(name)」不一致，已取消操作以免覆盖旧快照。请先用「添加账号…」把当前登录存成一个账号。"
        case .incompleteSwitch(let target):
            return "上一次切换到「\(target)」未完成，当前实时目录状态不确定，已拒绝自动回存或切换到别的账号。可以再切换到「\(target)」重试；或者先打开 Claude 确认登录状态，再用「添加账号…」重新保存当前账号。"
        case .gatewayActive:
            return "网关模式下不能保存账号快照，先切回官方账号。"
        }
    }
}

/// One saved backup of a profile's Claude snapshot, kept under the profile
/// directory as `Claude.backup.<timestamp>`. Listed in deletion confirmations.
struct BackupInfo {
    let directoryName: String   // e.g. "Claude.backup.20260417-142205"
    let date: Date
}

struct ClaudeAppHooks: Sendable {
    var isRunning: @Sendable () -> Bool
    var quitAndWait: @Sendable (TimeInterval) -> Bool
    var launch: @Sendable () -> Void

    static let live = ClaudeAppHooks(
        isRunning: { ClaudeAppController.isRunning() },
        quitAndWait: { timeout in
            ClaudeAppController.quit()
            return ClaudeAppController.waitUntilQuit(timeout: timeout)
        },
        launch: { ClaudeAppController.launch() }
    )
}

final class ProfileManager: @unchecked Sendable {
    private let fm = FileManager.default
    let home: URL
    private let keychainReader: @Sendable () throws -> String
    private let claudeApp: ClaudeAppHooks
    private static let log = Logger(subsystem: "com.swivel.app", category: "ProfileManager")

    // Paths owned by Claude Desktop.
    /// The live Claude Desktop Application Support directory. Contains
    /// whatever session is currently loaded (usually the active
    /// profile's state, unless a switch is in flight).
    let claudeDir: URL
    // Our own state.
    private let rootDir: URL
    private let profilesDir: URL
    private let stateFile: URL
    private let gatewayHistoryFile: URL
    /// ~/Library/Application Support, where Claude Desktop keeps its folders.
    var support: URL { claudeDir.deletingLastPathComponent() }

    // How many historical snapshots to keep per profile (in addition to
    // the current `Claude/` dir). Set low since each snapshot can be 100+MB.
    private let backupRingSize = 3

    // Serializes every operation that mutates the live Claude directory
    // (switch / save / update / restoreClaudeFolder) so they can never interleave
    // and corrupt the live session: switches run on a background queue while
    // the save/update/restore actions fire on the main thread. Background
    // work blocks to take the gate; main-thread actions acquire without
    // blocking and throw `.busy` rather than freeze the UI.
    private let mutationGate = DispatchSemaphore(value: 1)

    // Guards state.json. Every read and every read-modify-write goes through
    // `readState` / `updateState`, so a background switch and a main-thread
    // settings change can't overwrite each other's keys. Recursive, so code
    // already inside `updateState` may still call the readers.
    private let stateLock = NSRecursiveLock()

    private static let backupDirPrefix = "Claude.backup."
    private static let backupDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    // Reserved filename for the per-snapshot integrity manifest. Lives
    // INSIDE each `Claude/` snapshot so it atomically moves with the
    // snapshot directory. Skipped during restore so the live Claude
    // install never sees it.
    private static let manifestFileName = ".swivel-manifest.json"
    private static let manifestVersion = 1

    // Items inside the Claude folder we explicitly do NOT copy during
    // snapshot, and do NOT wipe or overwrite during restore. Falls into four groups:
    //
    // 1. **Claude Code state** — belongs to the CLI, not the GUI. Users
    //    don't want terminal sessions swapped with GUI accounts.
    //
    // 2. **Huge device-level data** — VM bundles and the Chromium HTTP
    //    cache add up to ~11 GB+ on a typical install. None of it is
    //    session-critical (the web cache rebuilds; VM images are
    //    per-device, not per-account). Copying + hashing it made
    //    switches take many seconds; excluding it drops snapshot size
    //    by ~1200× to a few MB of actual session data.
    //
    // 3. **Ephemeral caches** — GPU shader caches, Dawn caches,
    //    compressed-dictionary caches. All rebuild on demand. No
    //    reason to carry them across a profile switch.
    //
    // 4. **Shared Desktop config** — claude_desktop_config.json (MCP
    //    servers and app preferences) stays one copy for every account.
    //
    // What IS still snapshotted (the important set): Cookies,
    // IndexedDB, Local Storage, Session Storage, Partitions,
    // WebStorage, config.json, plist, network/trust metadata.
    private let excludedItems: Set<String> = [
        // Group 1 — Claude Code CLI state
        "claude-code",
        "claude-code-sessions",
        "claude-code-vm",
        "claude-cli-nodejs",

        // Group 2 — huge, not session
        "vm_bundles",
        "Cache",
        "Code Cache",
        "local-agent-mode-sessions",

        // Group 3 — ephemeral caches
        "GPUCache",
        "DawnWebGPUCache",
        "DawnGraphiteCache",
        "Shared Dictionary",

        // Error telemetry / crash state — not session
        "Crashpad",
        "sentry",

        // Group 4 — shared Desktop config
        "claude_desktop_config.json"
    ]

    convenience init(cleanStaging: Bool = true) {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser, cleanStaging: cleanStaging)
    }

    /// Designated init with an injectable home root — production passes the
    /// real home; tests pass a temp directory so a round-trip never touches
    /// the user's real Claude/Swivel data. All paths derive from `home`
    /// exactly as the default does.
    init(
        home: URL,
        cleanStaging: Bool = true,
        keychainReader: @escaping @Sendable () throws -> String = { try KeychainHelper.readSafeStorageKey() },
        claudeApp: ClaudeAppHooks = .live
    ) {
        self.home = home
        self.keychainReader = keychainReader
        self.claudeApp = claudeApp
        self.claudeDir = home.appendingPathComponent("Library/Application Support/Claude")
        self.rootDir = home.appendingPathComponent("Library/Application Support/Swivel")

        self.profilesDir = rootDir.appendingPathComponent("profiles")
        self.stateFile = rootDir.appendingPathComponent("state.json")
        self.gatewayHistoryFile = rootDir.appendingPathComponent("gateway-history.json")
        do {
            try fm.createDirectory(at: profilesDir, withIntermediateDirectories: true)
        } catch {
            Self.log.error("profilesDir create failed: \(error.localizedDescription, privacy: .public)")
        }

        // Sweep any leftover staging / trash directories from a prior
        // crash-mid-snapshot on main app launch. Read-only / config CLI
        // entry points pass `cleanStaging: false` so they never delete a
        // staging directory the running app is actively populating.
        if cleanStaging {
            cleanOrphanedStagingDirs()
        }
    }

    func isClaudeRunning() -> Bool {
        claudeApp.isRunning()
    }

    // Run `body` while holding the mutation gate, blocking until it's free.
    // For background work (the switch flow) where a brief wait is fine.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        mutationGate.wait()
        defer { mutationGate.signal() }
        return try body()
    }

    // Run `body` only if the mutation gate is free right now; otherwise throw
    // `.busy`. For main-thread actions, so a switch in flight can't hang the UI.
    private func tryLocked<T>(_ body: () throws -> T) throws -> T {
        guard mutationGate.wait(timeout: .now()) == .success else { throw ProfileError.busy }
        defer { mutationGate.signal() }
        return try body()
    }

    // MARK: - Public API

    /// Return an existing account's exact directory name.
    func existingProfileName(matching name: String) -> String? {
        listProfiles().contains(name) ? name : nil
    }

    /// Non-nil when a previous switch began modifying the live Claude directory
    /// and did not finish updating `activeProfile`.
    func incompleteSwitchTarget() -> String? {
        readState()["incompleteSwitch"] as? String
    }

    /// Snapshot of `Claude/` inside the given profile, or `nil` if the
    /// profile doesn't exist / hasn't been saved yet.
    func snapshotClaudeDir(for profile: String) -> URL? {
        guard let resolved = existingProfileName(matching: profile) else { return nil }
        let dir = profilesDir.appendingPathComponent(resolved).appendingPathComponent("Claude")
        return fm.fileExists(atPath: dir.path) ? dir : nil
    }

    func listProfiles() -> [String] {
        guard let entries = try? fm.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let names = entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map { $0.lastPathComponent }
        // Swivel Sync: user-defined order from state.json "order"; accounts
        // not listed (e.g. newly added) go after, alphabetically.
        let order = readState()["order"] as? [String] ?? []
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return names.sorted { a, b in
            let ra = rank[a] ?? Int.max, rb = rank[b] ?? Int.max
            return ra != rb ? ra < rb : a < b
        }
    }

    /// Swivel Sync: accounts whose usage is not queried.
    func usageDisabled() -> [String] {
        readState()["usageDisabled"] as? [String] ?? []
    }

    func toggleUsage(for profile: String) throws {
        try updateState { state in
            var disabled = state["usageDisabled"] as? [String] ?? []
            if disabled.contains(profile) {
                disabled.removeAll { $0 == profile }
            } else {
                disabled.append(profile)
            }
            state["usageDisabled"] = disabled
        }
    }

    /// Swivel Sync: sides (account names or "Claude-3p") the user unticked
    /// in sync settings.
    func syncDisabledSides() -> [String] {
        readState()["syncDisabled"] as? [String] ?? []
    }

    /// How many sync backups to keep; nil = never prune (until confirmed).
    func syncBackupKeep() -> Int? {
        readState()["backupKeep"] as? Int
    }

    // Swivel Sync: sync settings, stored in state.json.
    func syncBool(_ key: String, default def: Bool) -> Bool {
        readState()[key] as? Bool ?? def
    }
    var syncOnSwitch: Bool { syncBool("syncOnSwitch", default: true) }
    var syncFailAbort: Bool { syncBool("syncFailAbort", default: true) }
    var syncDeletes: Bool { syncBool("syncDeletes", default: true) }
    var syncNotify: Bool { syncBool("syncNotify", default: false) }
    func syncDirOverrides() -> [String: String] {
        readState()["syncDirOverrides"] as? [String: String] ?? [:]
    }

    func cpaSources() -> [CPASource] {
        Self.sources([CPASource].self, from: readState()["cpaSources"]) ?? []
    }

    func quickSources() -> [QuickSource] {
        Self.sources([QuickSource].self, from: readState()["quickSources"]) ?? []
    }

    func apiSources() -> [APISource] {
        Self.apiSources(in: readState()) ?? []
    }

    private static func apiSources(in state: [String: Any]) -> [APISource]? {
        let cpas = sources([CPASource].self, from: state["cpaSources"]) ?? []
        return sources([APISource].self, from: state["apiSources"],
                       decoder: APISource.configurationDecoder(cpaIDs: cpas.map(\.id)))
    }

    private static func sources<T: Decodable>(_ type: T.Type, from object: Any?,
                                               decoder: JSONDecoder = JSONDecoder()) -> T? {
        guard let object, let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    // MARK: - Gateways

    func gateways() -> [Gateway] {
        Self.sources([Gateway].self, from: readState()["gateways"]) ?? []
    }

    func saveGateways(_ gateways: [Gateway]) throws {
        try setStateValue("gateways", JSONSerialization.jsonObject(with: JSONEncoder().encode(gateways)))
    }

    /// The gateway Claude Desktop was last pointed at by Swivel; nil = official.
    func activeGateway() -> String? {
        readState()["activeGateway"] as? String
    }

    func isCurrent(_ target: SwitchTarget) -> Bool {
        switch target {
        case .profile(let name): return activeGateway() == nil && activeProfile() == name
        case .gateway(let gateway, _): return activeGateway() == gateway.id
        }
    }

    /// Which gateway was in use when, oldest first.
    func gatewayHistory() -> [GatewayPeriod] {
        guard let data = try? Data(contentsOf: gatewayHistoryFile) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([GatewayPeriod].self, from: data)) ?? []
    }

    /// Record a successful switch. Usage only looks back 7 days, so older
    /// periods go, except the one still running at the cutoff.
    private func appendGatewayHistory(_ gateway: String?, at now: Date = Date()) throws {
        var history = gatewayHistory() + [GatewayPeriod(at: now, gateway: gateway)]
        let cutoff = now.addingTimeInterval(-8 * 86400)
        if let last = history.lastIndex(where: { $0.at < cutoff }) { history.removeFirst(last) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(history).write(to: gatewayHistoryFile, options: .atomic)
    }

    func localLogins() -> [LocalLoginSelection] {
        guard let object = readState()["localLogins"] as? [[String: String]],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let selections = try? JSONDecoder().decode([LocalLoginSelection].self, from: data) else { return [] }
        return selections
    }

    func saveLocalLogins(_ selections: [LocalLoginSelection]) throws {
        let data = try JSONEncoder().encode(selections)
        try setStateValue("localLogins", JSONSerialization.jsonObject(with: data))
    }

    /// Set (or, with nil, remove) one top-level key in state.json.
    func setStateValue(_ key: String, _ value: Any?) throws {
        try updateState { state in
            if key == "cpaSources",
               let apis = state["apiSources"] as? [[String: Any]],
               apis.contains(where: { $0["cpaUpstream"] != nil }),
               let migrated = Self.apiSources(in: state) {
                // Pin legacy refs to the CPA IDs in state before changing the CPA list.
                state["apiSources"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated))
            }
            state[key] = value
        }
    }

    /// Result of the sync run during the last switch (nil = sync was off).
    private(set) var lastSyncResult: SyncEngine.Result?

    /// Quit Claude and run a full sync. Claude is never reopened, whether
    /// the sync succeeded or not: this is for bringing Claude-3p's list up
    /// to date, after which the user carries on there. Blocking; off main.
    func syncNow(progress: @escaping (String) -> Void) throws -> SyncEngine.Result {
        try tryLocked {
            progress("正在退出 Claude…")
            guard claudeApp.quitAndWait(10) else { throw ProfileError.claudeDidNotQuit }
            progress("正在同步对话列表…")
            let result = SyncEngine.run(manager: self)
            return result
        }
    }

    /// Quit Claude and restore every syncing account's sidebar to the state
    /// captured in `backup`, then reopen Claude if it succeeded (on failure
    /// Claude stays closed). Blocking; off main.
    func restoreBackup(_ backup: URL, progress: @escaping (String) -> Void) throws -> SyncEngine.Result {
        try tryLocked {
            progress("正在退出 Claude…")
            guard claudeApp.quitAndWait(10) else { throw ProfileError.claudeDidNotQuit }
            progress("正在恢复对话列表…")
            let result = SyncEngine.restore(manager: self, from: backup)
            if result.ok {
                progress("正在打开 Claude…")
                claudeApp.launch()
            }
            return result
        }
    }

    /// Move an account up (-1) or down (+1) in the popover list.
    func moveProfile(_ name: String, by offset: Int) throws {
        try updateState { state in
            var list = listProfiles()
            guard let i = list.firstIndex(of: name) else {
                throw ProfileError.profileNotFound(name)
            }
            let j = i + offset
            guard list.indices.contains(j) else { return }
            list.swapAt(i, j)
            state["order"] = list
        }
    }

    func activeProfile() -> String? {
        readState()["activeProfile"] as? String
    }

    private func readState() -> [String: Any] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let data = try? Data(contentsOf: stateFile),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    /// The one way state.json is written: read it, apply `change`, write it
    /// back, all under `stateLock`.
    private func updateState(_ change: (inout [String: Any]) throws -> Void) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        var state = readState()
        try change(&state)
        let data = try JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted])
        try data.write(to: stateFile, options: .atomic)
    }

    @discardableResult
    func saveCurrent(as name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateProfileName(trimmed)
        guard fm.fileExists(atPath: claudeDir.path) else { throw ProfileError.claudeDirMissing }

        return try tryLocked {
            if activeGateway() != nil { throw ProfileError.gatewayActive }
            if listProfiles().contains(where: { $0 != trimmed && $0.lowercased() == trimmed.lowercased() }) {
                throw ProfileError.invalidName("已经有名为「\(trimmed)」的账号。")
            }
            let target = profilesDir.appendingPathComponent(trimmed)
            try saveSnapshot(into: target, includeKeychainKey: true)
            try setActiveProfile(trimmed)
            pruneBackups(in: target)
            return trimmed
        }
    }

    /// Delete an account. Refused with `.busy` while a switch (or any other
    /// operation on the live Claude directory) is in flight. Clear the
    /// account's saved settings so a later account with the same name starts clean.
    func delete(profile name: String) throws {
        try tryLocked {
            guard let canonical = existingProfileName(matching: name) else {
                throw ProfileError.profileNotFound(name)
            }
            // The account in use can't be deleted; switch away first. In
            // gateway mode activeProfile is just the parked official login,
            // not in use, so it may be deleted.
            if activeGateway() == nil && activeProfile() == canonical {
                throw ProfileError.activeAccount(canonical)
            }
            let dir = profilesDir.appendingPathComponent(canonical)
            try fm.removeItem(at: dir)
            try updateState { state in
                for key in ["activeProfile", "incompleteSwitch"] {
                    if let current = state[key] as? String, current == canonical {
                        state.removeValue(forKey: key)
                    }
                }
                for key in ["usageDisabled", "order", "syncDisabled"] {
                    if let list = state[key] as? [String] {
                        state[key] = list.filter { $0 != canonical }
                    }
                }
                for key in ["colors", "syncDirOverrides"] {
                    if var map = state[key] as? [String: String] {
                        map.removeValue(forKey: canonical)
                        state[key] = map
                    }
                }
            }
        }
    }

    /// Refresh the snapshot of the currently-active account from Claude's
    /// live state. Same rotation/prune semantics as `saveCurrent(as:)` but
    /// no dialog — used for one-click "Update <Account>".
    func updateCurrent() throws {
        try tryLocked {
            if activeGateway() != nil { throw ProfileError.gatewayActive }
            if let incomplete = incompleteSwitchTarget() {
                throw ProfileError.incompleteSwitch(incomplete)
            }
            guard let active = activeProfile() else {
                throw ProfileError.ioFailure("没有当前账号可更新。")
            }
            guard fm.fileExists(atPath: claudeDir.path) else { throw ProfileError.claudeDirMissing }
            try verifyLiveAccountMatches(profileName: active)
            let target = profilesDir.appendingPathComponent(active)
            try saveSnapshot(into: target, includeKeychainKey: true)
            pruneBackups(in: target)
        }
    }

    /// Rename an account. Moves the on-disk profile directory and updates
    /// all references in state (active/previous pointers, colors, ordering,
    /// usage/sync flags, and sync directory overrides) under `mutationGate`.
    /// Backups travel with the profile automatically since they live inside
    /// its directory.
    func rename(profile oldName: String, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateProfileName(trimmed)

        try tryLocked {
            guard let actualOldName = existingProfileName(matching: oldName) else {
                throw ProfileError.profileNotFound(oldName)
            }
            guard actualOldName != trimmed else { return }

            if listProfiles().contains(where: { $0.lowercased() == trimmed.lowercased() }) {
                throw ProfileError.invalidName("已经有名为「\(trimmed)」的账号。")
            }

            let oldDir = profilesDir.appendingPathComponent(actualOldName)
            let newDir = profilesDir.appendingPathComponent(trimmed)
            try fm.moveItem(at: oldDir, to: newDir)

            do {
                try updateState { state in
                    if let active = state["activeProfile"] as? String, active == actualOldName {
                        state["activeProfile"] = trimmed
                    }
                    if let inc = state["incompleteSwitch"] as? String, inc == actualOldName {
                        state["incompleteSwitch"] = trimmed
                    }
                    if var colors = state["colors"] as? [String: String],
                       let hex = colors.removeValue(forKey: actualOldName) {
                        colors[trimmed] = hex
                        state["colors"] = colors
                    }
                    for key in ["usageDisabled", "order", "syncDisabled"] {
                        if var list = state[key] as? [String] {
                            var changed = false
                            for i in list.indices where list[i] == actualOldName {
                                list[i] = trimmed
                                changed = true
                            }
                            if changed {
                                state[key] = list
                            }
                        }
                    }
                    if var overrides = state["syncDirOverrides"] as? [String: String],
                       let path = overrides.removeValue(forKey: actualOldName) {
                        overrides[trimmed] = relocatedOverridePath(path, from: oldDir, to: newDir)
                        state["syncDirOverrides"] = overrides
                    }
                }
            } catch {
                try? fm.moveItem(at: newDir, to: oldDir)
                throw error
            }
        }
    }

    private func relocatedOverridePath(_ path: String, from oldDir: URL, to newDir: URL) -> String {
        for (oldBase, newBase) in [
            (oldDir.path, newDir.path),
            (oldDir.resolvingSymlinksInPath().path, newDir.resolvingSymlinksInPath().path)
        ] {
            if path == oldBase {
                return newBase
            }
            if path.hasPrefix(oldBase + "/") {
                return newBase + String(path.dropFirst(oldBase.count))
            }
        }
        return path
    }

    /// Set of hex strings (uppercased) currently assigned to any account.
    /// Used to auto-pick a fresh color when a new account is saved.
    func assignedColorHexes() -> Set<String> {
        let colors = readState()["colors"] as? [String: String] ?? [:]
        return Set(colors.values.map { $0.uppercased() })
    }

    // MARK: - Per-profile color

    /// Hex color string (e.g. "#34C759") chosen by the user for this profile,
    /// or nil if unset. Used for the menu bar icon background so the active
    /// account is visually distinct at a glance.
    func profileColorHex(for profile: String) -> String? {
        (readState()["colors"] as? [String: String])?[profile]
    }

    func setProfileColorHex(_ hex: String?, for profile: String) throws {
        try updateState { state in
            var colors = (state["colors"] as? [String: String]) ?? [:]
            colors[profile] = hex
            state["colors"] = colors
        }
    }

    /// Orchestrates the swap: save-current → quit Claude → restore target → relaunch.
    func switchTo(
        profile name: String,
        progress: @escaping (String) -> Void
    ) throws {
        try locked {
            // After an unfinished switch only a retry to that same target is
            // allowed. The live folder is in an unknown state, so a retry never
            // saves it back into any account.
            let incomplete = incompleteSwitchTarget()
            let resolvedTarget = existingProfileName(matching: name)
            if let incomplete = incomplete {
                guard let resolvedTarget = resolvedTarget, resolvedTarget == incomplete else {
                    throw ProfileError.incompleteSwitch(incomplete)
                }
            }
            let retryingIncomplete = incomplete != nil
            let gatewayActive = activeGateway() != nil
            guard let targetName = resolvedTarget else {
                throw ProfileError.profileNotFound(name)
            }
            let target = profilesDir.appendingPathComponent(targetName)

            progress("正在退出 Claude…")
            try withClaudeQuit {
                // Check after Claude quits, including any config.json flushed at shutdown.
                if !retryingIncomplete, let current = activeProfile() {
                    try verifyLiveAccountMatches(profileName: current)
                }

                // Verify the target's saved keychain key matches the current Claude
                // install BEFORE touching the live folder. If they diverge (e.g. the
                // user reinstalled Claude), the restored cookies wouldn't decrypt —
                // surface that now, while the live session is still intact, rather
                // than after we've wiped it.
                //
                // NOTE: we deliberately do NOT rewrite the keychain key on switch.
                // Electron's safeStorage key is a device-local secret generated once
                // per install and never rotated, so both profiles' saved keys already
                // match the current value. More importantly, ANY `security` CLI write
                // (`-U`, `-A`, or delete+add) strips the app's `teamid:` entry from
                // the item's partition list (rebuilt from the caller's code signature
                // on every write), so the next Claude launch would prompt.
                try verifyKeychainKeyMatches(profile: target)

                try runSwitchSync(progress)

                // Leaving a gateway: back to the official service. If the
                // target is the account still in Claude's folder, that's all.
                if gatewayActive {
                    progress("正在切回官方模式…")
                    try DesktopGatewayConfig.restoreOfficial(support: support)
                    try updateState { $0.removeValue(forKey: "activeGateway") }
                    try appendGatewayHistory(nil)
                    if !retryingIncomplete && activeProfile() == targetName { return }
                }

                if !retryingIncomplete, !gatewayActive, let current = activeProfile(), current != targetName {
                    try saveOutgoing(current, progress: progress)
                }

                progress("正在恢复 \(targetName)…")
                try restoreClaudeFolder(from: target) {
                    try markSwitchIncomplete(to: targetName)
                }
                try setActiveProfile(targetName)
            }

            progress("正在打开 Claude…")
            claudeApp.launch()
        }
    }

    /// Point Claude Desktop at a gateway. From an account, its session is
    /// saved first as in an account switch; the live Claude folder is
    /// otherwise left alone, so switching back to that account is cheap.
    func switchTo(gateway: Gateway, apiKey: String, progress: @escaping (String) -> Void) throws {
        try locked {
            if let incomplete = incompleteSwitchTarget() { throw ProfileError.incompleteSwitch(incomplete) }
            let outgoing = activeGateway() == nil ? activeProfile() : nil
            progress("正在退出 Claude…")
            try withClaudeQuit {
                if let outgoing { try verifyLiveAccountMatches(profileName: outgoing) }
                try runSwitchSync(progress)
                if let outgoing { try saveOutgoing(outgoing, progress: progress) }
                progress("正在写入 Gateway 配置…")
                try DesktopGatewayConfig.apply(gateway, apiKey: apiKey, support: support)
                try updateState { $0["activeGateway"] = gateway.id }
                try appendGatewayHistory(gateway.id)
            }
            progress("正在打开 Claude…")
            claudeApp.launch()
        }
    }

    func switchTo(_ target: SwitchTarget, progress: @escaping (String) -> Void) throws {
        switch target {
        case .profile(let name): try switchTo(profile: name, progress: progress)
        case .gateway(let gateway, let apiKey): try switchTo(gateway: gateway, apiKey: apiKey, progress: progress)
        }
    }

    /// Swivel Sync: with Claude fully quit and nothing touched yet, run the
    /// built-in sidebar list sync. On failure, abandon the switch: the live
    /// folder still holds the original state. Claude stays closed, as after
    /// any failed step.
    private func runSwitchSync(_ progress: (String) -> Void) throws {
        lastSyncResult = nil
        guard syncOnSwitch else { return }
        progress("正在同步对话列表…")
        let sync = SyncEngine.run(manager: self)
        lastSyncResult = sync
        if !sync.ok && syncFailAbort {
            throw ProfileError.listSyncFailed(sync.output)
        }
    }

    /// Snapshot the live state back into the outgoing account so its session
    /// isn't lost. Stage first, then rotate backup + commit, so the account
    /// keeps its previous snapshot in the backup ring. We do NOT re-snapshot
    /// the keychain key here — see `switchTo(profile:)`.
    private func saveOutgoing(_ current: String, progress: (String) -> Void) throws {
        progress("正在保存当前登录到 \(current)…")
        let currentProfile = profilesDir.appendingPathComponent(current)
        try saveSnapshot(into: currentProfile, includeKeychainKey: false)
        pruneBackups(in: currentProfile)
    }

    /// Quit Claude, then run `body`, which works on the live Claude directory.
    /// If any step fails — a failed list sync included — Claude is left
    /// closed and the error is reported as is; the user decides what to do
    /// next. The caller reopens Claude itself after a success.
    private func withClaudeQuit(_ body: () throws -> Void) throws {
        guard claudeApp.quitAndWait(10) else { throw ProfileError.claudeDidNotQuit }
        try body()
    }

    // MARK: - Snapshot / restore (atomic via staging + rename)

    /// Stage the snapshot, preferences and optional key before rotating the old
    /// snapshot into the backup ring. If promotion fails, move that backup back.
    private func saveSnapshot(
        into profileDir: URL,
        includeKeychainKey: Bool
    ) throws {
        guard fm.fileExists(atPath: claudeDir.path) else { throw ProfileError.claudeDirMissing }

        let profileDirExisted = fm.fileExists(atPath: profileDir.path)
        let stagingID = UUID().uuidString
        let staging = profileDir.appendingPathComponent(".staging-\(stagingID)")

        var committed = false
        defer {
            if fm.fileExists(atPath: staging.path) {
                do {
                    try fm.removeItem(at: staging)
                } catch {
                    Self.log.error("staging cleanup failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            if !committed, !profileDirExisted, fm.fileExists(atPath: profileDir.path) {
                do {
                    try fm.removeItem(at: profileDir)
                } catch {
                    Self.log.error("empty profileDir cleanup failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        // Stage the keychain key first when requested, so a keychain failure
        // aborts before copying session files or touching the existing snapshot.
        let stagedKey: URL?
        if includeKeychainKey {
            let key: String
            do {
                key = try keychainReader()
            } catch {
                throw ProfileError.keychainReadFailed(error.localizedDescription)
            }
            let keyURL = staging.appendingPathComponent("safe_storage.key")
            guard let keyData = key.data(using: .utf8) else {
                throw ProfileError.ioFailure("encoding safe_storage.key failed")
            }
            try keyData.write(to: keyURL, options: .atomic)
            do {
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            } catch {
                Self.log.error("chmod 600 on safe_storage.key failed: \(error.localizedDescription, privacy: .public)")
            }
            stagedKey = keyURL
        } else {
            stagedKey = nil
        }

        let stagedClaude = staging.appendingPathComponent("Claude")
        try fm.createDirectory(at: stagedClaude, withIntermediateDirectories: true)

        // Copy live Claude entries into the staging dir, skipping excluded
        // items (Claude Code CLI state doesn't belong in account swaps).
        let entries = try fm.contentsOfDirectory(
            at: claudeDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for entry in entries {
            let name = entry.lastPathComponent
            if excludedItems.contains(name) { continue }
            let dest = stagedClaude.appendingPathComponent(name)
            do {
                try fm.copyItem(at: entry, to: dest)
            } catch {
                throw ProfileError.ioFailure("copying \(name): \(error.localizedDescription)")
            }
        }

        // Stage the preferences plist alongside so it's included in the
        // commit; when absent, commit removes any stale saved plist.
        let plist = home.appendingPathComponent("Library/Preferences/com.anthropic.claudefordesktop.plist")
        let plistStaged: URL?
        if fm.fileExists(atPath: plist.path) {
            let dest = staging.appendingPathComponent("com.anthropic.claudefordesktop.plist")
            do {
                try fm.copyItem(at: plist, to: dest)
            } catch {
                throw ProfileError.ioFailure("copying preferences plist: \(error.localizedDescription)")
            }
            plistStaged = dest
        } else {
            plistStaged = nil
        }

        // Build + write the manifest LAST. Its presence inside the staged
        // Claude/ is the "stage complete" marker; if a crash truncates any
        // earlier step, there's no manifest, and the stage is discarded.
        let manifest = try buildManifest(forSnapshotAt: stagedClaude, plistAt: plistStaged)
        let manifestData = try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        )
        let manifestURL = stagedClaude.appendingPathComponent(Self.manifestFileName)
        try manifestData.write(to: manifestURL, options: .atomic)

        // Rotate only after staging has completed.
        let liveClaude = profileDir.appendingPathComponent("Claude")
        let rotatedBackup = try rotateBackupIfPresent(in: profileDir)
        do {
            try fm.moveItem(at: stagedClaude, to: liveClaude)
        } catch {
            if let backup = rotatedBackup {
                try fm.moveItem(at: backup, to: liveClaude)
            }
            throw error
        }
        committed = true

        let liveProfilePlist = profileDir.appendingPathComponent("com.anthropic.claudefordesktop.plist")
        if let plistStaged = plistStaged {
            try atomicPromote(staged: plistStaged, to: liveProfilePlist)
        } else if fm.fileExists(atPath: liveProfilePlist.path) {
            try fm.removeItem(at: liveProfilePlist)
        }
        if let stagedKey = stagedKey {
            try atomicPromote(staged: stagedKey, to: profileDir.appendingPathComponent("safe_storage.key"))
        }
    }

    /// Restore a profile's saved session over the live Claude install.
    /// Verifies the profile's manifest before touching the live folder —
    /// if a snapshot is corrupt or partial (e.g. from a pre-manifest save
    /// that crashed mid-copy), we refuse to propagate the damage.
    private func restoreClaudeFolder(
        from profileDir: URL,
        onBeforeCommitLiveChanges: () throws -> Void = {}
    ) throws {
        let snapshotDir = profileDir.appendingPathComponent("Claude")
        guard fm.fileExists(atPath: snapshotDir.path) else {
            throw ProfileError.ioFailure("snapshot missing for profile at \(profileDir.path)")
        }
        let plistSnapshot = profileDir.appendingPathComponent("com.anthropic.claudefordesktop.plist")
        let plistSnapshotExists = fm.fileExists(atPath: plistSnapshot.path)

        let shouldRestorePlist = try verifyManifest(
            forSnapshotAt: snapshotDir,
            plistAt: plistSnapshotExists ? plistSnapshot : nil
        )

        // ── Phase 1: stage, WITHOUT touching the live install ───────────
        // Copy the snapshot's entries into a staging dir first. The copy is
        // the slow, failure-prone step (disk-full, I/O error, a bad entry);
        // doing it before any destruction means a failure here leaves the
        // live Claude session completely intact. (The previous wipe-then-copy
        // could leave it half-destroyed if a copy failed mid-restore.)
        // Staging lives under our rootDir — same volume as claudeDir, so the
        // promotion below is a rename, not a copy — and is swept on init if a
        // crash orphans it.
        let staging = rootDir.appendingPathComponent(".restore-staging-\(UUID().uuidString)")
        defer {
            if fm.fileExists(atPath: staging.path) {
                try? fm.removeItem(at: staging)
            }
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        var stagedNames: Set<String> = []
        let snapEntries = try fm.contentsOfDirectory(at: snapshotDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for entry in snapEntries {
            // The manifest is our own bookkeeping, never propagated into
            // Claude's live directory. Older snapshots may still hold
            // now-excluded items: leave the live copies alone.
            let name = entry.lastPathComponent
            if name == Self.manifestFileName || excludedItems.contains(name) { continue }
            do {
                try fm.copyItem(at: entry, to: staging.appendingPathComponent(name))
            } catch {
                throw ProfileError.ioFailure("staging \(name): \(error.localizedDescription)")
            }
            stagedNames.insert(name)
        }

        // ── Phase 2: commit, via fast same-volume renames ───────────────
        // Mark the switch incomplete BEFORE mutating `claudeDir`, so an error
        // or crash mid-restore (or during the final state update) never leaves
        // `activeProfile` pointing at the outgoing account while the live
        // directory already holds the incoming account's files.
        try onBeforeCommitLiveChanges()

        if !fm.fileExists(atPath: claudeDir.path) {
            try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        }
        for name in stagedNames {
            try atomicPromote(staged: staging.appendingPathComponent(name),
                              to: claudeDir.appendingPathComponent(name))
        }
        let liveEntries = try fm.contentsOfDirectory(at: claudeDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for entry in liveEntries {
            let name = entry.lastPathComponent
            if excludedItems.contains(name) || name == Self.manifestFileName { continue }
            if stagedNames.contains(name) { continue }
            try fm.removeItem(at: entry)
        }

        let livePlist = home.appendingPathComponent("Library/Preferences/com.anthropic.claudefordesktop.plist")
        if shouldRestorePlist {
            // Copy to a sibling temp file then rename, so a crash mid-copy
            // leaves the current plist untouched.
            let tmpPlist = livePlist.appendingPathExtension("swivel-tmp-\(UUID().uuidString)")
            do {
                try fm.createDirectory(at: livePlist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: plistSnapshot, to: tmpPlist)
                try atomicPromote(staged: tmpPlist, to: livePlist)
            } catch {
                if fm.fileExists(atPath: tmpPlist.path) {
                    do {
                        try fm.removeItem(at: tmpPlist)
                    } catch {
                        Self.log.error("plist tmp cleanup failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
                throw ProfileError.ioFailure("restoring preferences plist: \(error.localizedDescription)")
            }
        } else if fm.fileExists(atPath: livePlist.path) {
            // Preferences plist is non-session UI state; log rather than aborting
            // an otherwise completed restore if removing the stale file fails.
            do {
                try fm.removeItem(at: livePlist)
            } catch {
                Self.log.error("removing stale preferences plist failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Promote `staged` into `final` as atomically as the platform allows.
    /// When `final` exists we use `replaceItemAt`, which performs the swap
    /// and manages its own backup/rollback temp; on APFS this is typically a
    /// fast metadata operation. The guarantee we rely on is that a crash
    /// leaves either the old or the new item in place — never a half-merged
    /// one. When `final` doesn't exist yet we fall back to `moveItem`.
    private func atomicPromote(staged: URL, to final: URL) throws {
        if fm.fileExists(atPath: final.path) {
            // replaceItemAt swaps `final` and `staged` atomically, then
            // deletes the displaced item. Return URL is the final
            // location — we already know it, so discard.
            _ = try fm.replaceItemAt(final, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: final)
        }
    }

    /// Clean up any `.staging-*` orphans left by a prior crash. These
    /// are always pre-commit (never linked from anywhere), so deleting
    /// them is safe. Snapshot backups are left untouched.
    private func cleanOrphanedStagingDirs() {
        // Restore-staging dirs (from an interrupted restore) live directly
        // under rootDir.
        if let rootChildren = try? fm.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil) {
            for child in rootChildren where child.lastPathComponent.hasPrefix(".restore-staging-") {
                do {
                    try fm.removeItem(at: child)
                    Self.log.info("swept orphan restore-staging \(child.lastPathComponent, privacy: .public)")
                } catch {
                    Self.log.error("orphan sweep failed for \(child.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        // Snapshot-staging dirs live inside each profile.
        guard let profiles = try? fm.contentsOfDirectory(at: profilesDir, includingPropertiesForKeys: nil) else { return }
        for profile in profiles {
            guard let children = try? fm.contentsOfDirectory(at: profile, includingPropertiesForKeys: nil) else { continue }
            for child in children {
                let name = child.lastPathComponent
                guard name.hasPrefix(".staging-") else { continue }
                do {
                    try fm.removeItem(at: child)
                    Self.log.info("swept orphan staging \(name, privacy: .public)")
                } catch {
                    Self.log.error("orphan sweep failed for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// If both the live `Claude/config.json` and `profileName`'s saved
    /// `Claude/config.json` contain a non-empty `lastKnownAccountUuid` and they
    /// differ, refuse automatic save-back / `updateCurrent` so a manual re-login
    /// never overwrites another account's snapshot.
    private func verifyLiveAccountMatches(profileName: String) throws {
        let liveConfig = claudeDir.appendingPathComponent("config.json")
        let savedConfig = profilesDir
            .appendingPathComponent(profileName)
            .appendingPathComponent("Claude/config.json")
        guard let liveUUID = SyncEngine.accountUUID(configAt: liveConfig),
              let savedUUID = SyncEngine.accountUUID(configAt: savedConfig)
        else {
            return
        }
        if liveUUID != savedUUID {
            throw ProfileError.accountIdentityMismatch(profileName)
        }
    }

    /// Verify the saved key matches the current keychain key before switching.
    /// If they differ, cookie decryption would fail — surface the problem
    /// instead of silently installing cookies the user can't decrypt.
    private func verifyKeychainKeyMatches(profile profileDir: URL) throws {
        let file = profileDir.appendingPathComponent("safe_storage.key")
        guard let savedData = try? Data(contentsOf: file),
              let savedKey = String(data: savedData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !savedKey.isEmpty
        else {
            // Profile has no saved key (older format, or save failed). Don't
            // block the switch — most installs use a stable key, and the
            // file-level snapshot is what actually matters.
            return
        }
        let currentKey: String
        do {
            currentKey = try keychainReader()
        } catch {
            // If we can't read the current key, don't block — the switch can
            // still succeed if the key matches what's on disk.
            return
        }
        if savedKey != currentKey {
            throw ProfileError.keychainReadFailed(
                "这个账号保存的加密密钥和当前装的 Claude 不一致，登录信息解不开。" +
                "请在 Claude 里登录这个账号后重新保存。"
            )
        }
    }

    // MARK: - Manifest / integrity
    //
    // Earlier versions hashed every file with SHA-256 as a corruption
    // check. That turned a fast switch into a ~1-2 second one on large
    // Claude installs, and the coverage it added was almost entirely
    // redundant: atomic promotion via `renamex_np` guarantees the
    // snapshot is either fully there or fully not, and every storage
    // layer underneath us (APFS checksums, LevelDB CRC32, SQLite
    // integrity) catches content corruption at the FS/DB level.
    //
    // So the manifest is now just a completion marker + directory
    // listing. Its presence means "Swivel finished staging this
    // snapshot"; its entries let `verifyManifest` catch the narrow
    // case of top-level items disappearing between save and restore
    // (e.g. user manually deleted something inside the profile dir).

    /// Build a minimal manifest describing what was staged. No content
    /// hashing — see module comment above.
    private func buildManifest(forSnapshotAt snapshotDir: URL, plistAt plistStaged: URL?) throws -> [String: Any] {
        var entries: [String] = []

        let children = try fm.contentsOfDirectory(
            at: snapshotDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for child in children {
            let name = child.lastPathComponent
            if name == Self.manifestFileName { continue }
            entries.append("Claude/\(name)")
        }

        if plistStaged != nil {
            entries.append("preferences.plist")
        }

        return [
            "version": Self.manifestVersion,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "entries": entries.sorted()
        ]
    }

    /// Verify the snapshot matches its manifest. Checks that every
    /// listed entry exists on disk; does NOT re-read content. If the
    /// manifest is missing (older profile, pre-manifest save) we skip
    /// verification and log — the restore still proceeds.
    ///
    /// Accepts both v1 manifests (entries: `[String: String]`, name →
    /// sha256) and the current schema (entries: `[String]`, names
    /// only). Forward-compatible, so users with older saved profiles
    /// don't have to re-save.
    ///
    /// Returns `true` if the snapshot includes a preferences plist.
    private func verifyManifest(forSnapshotAt snapshotDir: URL, plistAt plistSnapshot: URL?) throws -> Bool {
        let manifestURL = snapshotDir.appendingPathComponent(Self.manifestFileName)
        guard fm.fileExists(atPath: manifestURL.path) else {
            Self.log.info("profile at \(snapshotDir.path, privacy: .public) has no manifest; skipping integrity check")
            return plistSnapshot != nil
        }

        let data: Data
        do {
            data = try Data(contentsOf: manifestURL)
        } catch {
            throw ProfileError.manifestMismatch("manifest unreadable: \(error.localizedDescription)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProfileError.manifestMismatch("manifest malformed")
        }

        let entryNames: [String]
        if let list = obj["entries"] as? [String] {
            entryNames = list
        } else if let dict = obj["entries"] as? [String: String] {
            // v1 manifest — keys are the names, values are now-ignored hashes.
            entryNames = Array(dict.keys)
        } else {
            throw ProfileError.manifestMismatch("manifest malformed")
        }

        // Check that every entry the manifest promised is still present.
        for entry in entryNames {
            let path: URL
            if entry == "preferences.plist" {
                guard let plist = plistSnapshot else {
                    throw ProfileError.manifestMismatch("missing plist snapshot")
                }
                path = plist
            } else if entry.hasPrefix("Claude/") {
                let rel = String(entry.dropFirst("Claude/".count))
                path = snapshotDir.appendingPathComponent(rel)
            } else {
                continue   // unknown shape; a future manifest version may add new prefixes
            }
            guard fm.fileExists(atPath: path.path) else {
                throw ProfileError.manifestMismatch("missing: \(entry)")
            }
        }
        return entryNames.contains("preferences.plist")
    }

    // MARK: - Backups

    /// List historical snapshots available for a profile, newest first.
    func listBackups(for profile: String) -> [BackupInfo] {
        guard let resolved = existingProfileName(matching: profile) else { return [] }
        let profileDir = profilesDir.appendingPathComponent(resolved)
        guard fm.fileExists(atPath: profileDir.path),
              let entries = try? fm.contentsOfDirectory(at: profileDir, includingPropertiesForKeys: nil)
        else { return [] }

        return entries.compactMap { url -> (BackupInfo, Int)? in
            let name = url.lastPathComponent
            guard name.hasPrefix(Self.backupDirPrefix) else { return nil }
            let stamp = String(name.dropFirst(Self.backupDirPrefix.count))
            // Stamp is "yyyyMMdd-HHmmss" (15 chars), optionally followed by
            // "-N" when a same-second collision rotated to a suffixed name.
            guard stamp.count >= 15 else { return nil }
            let datePart = String(stamp.prefix(15))
            guard let date = Self.backupDateFormatter.date(from: datePart) else { return nil }
            let rest = stamp.dropFirst(15)
            var suffix = 0
            if !rest.isEmpty {
                guard rest.hasPrefix("-"), let n = Int(rest.dropFirst()) else { return nil }
                suffix = n
            }
            return (BackupInfo(directoryName: name, date: date), suffix)
        }
        .sorted { ($0.0.date, $0.1) > ($1.0.date, $1.1) }
        .map(\.0)
    }

    /// If `profileDir/Claude` exists, rename it to a timestamped backup
    /// directory and return its URL; returns `nil` if there's nothing to back up.
    @discardableResult
    private func rotateBackupIfPresent(in profileDir: URL) throws -> URL? {
        let current = profileDir.appendingPathComponent("Claude")
        guard fm.fileExists(atPath: current.path) else { return nil }
        // Use file mdate if possible, else now. Mdate is more accurate to
        // when the snapshot was actually captured.
        let date = (try? current.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let stamp = Self.backupDateFormatter.string(from: date)
        var name = "\(Self.backupDirPrefix)\(stamp)"
        var candidate = profileDir.appendingPathComponent(name)
        // Collision-proof: if two backups would land on the same timestamp,
        // append a suffix.
        var suffix = 1
        while fm.fileExists(atPath: candidate.path) {
            name = "\(Self.backupDirPrefix)\(stamp)-\(suffix)"
            candidate = profileDir.appendingPathComponent(name)
            suffix += 1
        }
        do {
            try fm.moveItem(at: current, to: candidate)
            return candidate
        } catch {
            // Propagate — the caller is about to write a fresh Claude/ over
            // the top, so a silent rotation failure would destroy the only
            // copy of the pre-save state. Abort the operation instead.
            Self.log.error("backup rotation failed for \(profileDir.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw ProfileError.ioFailure("could not preserve the previous snapshot as a backup: \(error.localizedDescription)")
        }
    }

    /// Keep the newest `backupRingSize` backups; delete older ones.
    private func pruneBackups(in profileDir: URL) {
        let profile = profileDir.lastPathComponent
        let backups = listBackups(for: profile)   // newest first
        guard backups.count > backupRingSize else { return }
        for b in backups.suffix(from: backupRingSize) {
            let path = profileDir.appendingPathComponent(b.directoryName)
            do {
                try fm.removeItem(at: path)
            } catch {
                Self.log.error("pruning backup \(b.directoryName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - State

    /// Record that live-directory restoration to `targetName` has begun, clearing
    /// `activeProfile` until restoration completes so an interrupted or failed
    /// restore cannot leave `activeProfile` pointing at the previous account.
    private func markSwitchIncomplete(to targetName: String) throws {
        try updateState { obj in
            obj.removeValue(forKey: "activeProfile")
            obj["incompleteSwitch"] = targetName
        }
    }

    private func setActiveProfile(_ name: String) throws {
        try updateState { obj in
            obj["activeProfile"] = name
            obj.removeValue(forKey: "incompleteSwitch")
        }
    }

    func validateProfileName(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw ProfileError.invalidName("名字不能为空。")
        }
        // Disallow path / null / leading dot (hidden files).
        let illegalChars: Set<Character> = ["/", "\\", "\0", ":"]
        if trimmed.first == "." || trimmed.contains(where: { illegalChars.contains($0) }) {
            throw ProfileError.invalidName("名字里有不允许的字符。")
        }
        if trimmed.count > 40 {
            throw ProfileError.invalidName("名字太长（最多 40 个字符）。")
        }
        if trimmed.lowercased() == SyncEngine.thirdPartyName.lowercased() {
            throw ProfileError.invalidName("「\(SyncEngine.thirdPartyName)」是同步保留名，请换一个名字。")
        }
    }
}
