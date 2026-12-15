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
            return "Gateway 模式下不能保存账号快照，先切回官方账号。"
        }
    }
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

    // These device-wide files stay in place across account switches.
    private let excludedItems: Set<String> = [
        // Claude Code CLI state
        "claude-code",
        "claude-code-sessions",
        "claude-code-vm",
        "claude-cli-nodejs",

        // huge, not session
        "vm_bundles",
        "Cache",
        "Code Cache",
        "local-agent-mode-sessions",

        // ephemeral caches
        "GPUCache",
        "DawnWebGPUCache",
        "DawnGraphiteCache",
        "Shared Dictionary",

        // Error telemetry / crash state — not session
        "Crashpad",
        "sentry",

        // shared Desktop config
        "claude_desktop_config.json"
    ]

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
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

    func hasProfile(_ name: String) -> Bool {
        listProfiles(order: []).contains(name)
    }

    /// Non-nil when a previous switch began modifying the live Claude directory
    /// and did not finish updating `activeProfile`.
    func incompleteSwitchTarget() -> String? {
        readState()["incompleteSwitch"] as? String
    }

    /// Snapshot of `Claude/` inside the given profile, or `nil` if the
    /// profile doesn't exist / hasn't been saved yet.
    func snapshotClaudeDir(for profile: String) -> URL? {
        guard hasProfile(profile) else { return nil }
        return snapshotDirForListedProfile(profile)
    }

    func snapshotDirForListedProfile(_ resolved: String) -> URL? {
        let dir = profilesDir.appendingPathComponent(resolved).appendingPathComponent("Claude")
        return fm.fileExists(atPath: dir.path) ? dir : nil
    }

    func listProfiles() -> [String] {
        listProfiles(order: readState()["order"] as? [String] ?? [])
    }

    func listProfiles(order: [String]) -> [String] {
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
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return names.sorted { a, b in
            let ra = rank[a] ?? Int.max, rb = rank[b] ?? Int.max
            return ra != rb ? ra < rb : a < b
        }
    }

    struct MenuState {
        let profiles: [String]
        let active: String?
        let incomplete: String?
        let colors: [String: String]
        let disabled: Set<String>
        let hidden: Set<String>
        let gateways: [Gateway]
        let activeGateway: String?
        let syncNotify: Bool

        var toolTip: String {
            if let incomplete { return "Swivel Sync — 切换到 \(incomplete) 未完成" }
            let gateway = gateways.first { $0.id == activeGateway }
            if let name = gateway?.name ?? active { return "Swivel Sync — 当前：\(name)" }
            return "Swivel Sync — 未选账号"
        }
    }

    func menuState() -> MenuState {
        let state = readState()
        return MenuState(profiles: listProfiles(order: state["order"] as? [String] ?? []),
                         active: state["activeProfile"] as? String,
                         incomplete: state["incompleteSwitch"] as? String,
                         colors: state["colors"] as? [String: String] ?? [:],
                         disabled: Set(state["usageDisabled"] as? [String] ?? []),
                         hidden: Set(state["hidden"] as? [String] ?? []),
                         gateways: Self.sources([Gateway].self, from: state["gateways"]) ?? [],
                         activeGateway: state["activeGateway"] as? String,
                         syncNotify: state["syncNotify"] as? Bool ?? false)
    }

    func toggleUsage(for profile: String) throws {
        try toggleMembership(profile, key: "usageDisabled")
    }

    func toggleHidden(for profile: String) throws {
        try toggleMembership(profile, key: "hidden")
    }

    private func toggleMembership(_ profile: String, key: String) throws {
        try updateState { state in
            var names = state[key] as? [String] ?? []
            if names.contains(profile) { names.removeAll { $0 == profile } }
            else { names.append(profile) }
            state[key] = names
        }
    }

    /// Swivel Sync: sides (account names or "Claude-3p") the user unticked
    /// in sync settings.
    func syncDisabledSides() -> [String] {
        readState()["syncDisabled"] as? [String] ?? []
    }

    struct SyncState {
        let order: [String]
        let active: String?
        let gatewayActive: Bool
        let overrides: [String: String]
        let disabled: Set<String>
        let onSwitch: Bool
        let failAbort: Bool
        let deletes: Bool
        let notify: Bool
        let keep: Int?
    }

    func syncState() -> SyncState {
        let state = readState()
        return SyncState(order: state["order"] as? [String] ?? [], active: state["activeProfile"] as? String,
                         gatewayActive: state["activeGateway"] is String,
                         overrides: state["syncDirOverrides"] as? [String: String] ?? [:],
                         disabled: Set(state["syncDisabled"] as? [String] ?? []),
                         onSwitch: state["syncOnSwitch"] as? Bool ?? true,
                         failAbort: state["syncFailAbort"] as? Bool ?? true,
                         deletes: state["syncDeletes"] as? Bool ?? true,
                         notify: state["syncNotify"] as? Bool ?? false, keep: state["backupKeep"] as? Int)
    }

    /// How many sync backups to keep; nil = never prune (until confirmed).
    func syncBackupKeep() -> Int? { syncState().keep }

    var syncDeletes: Bool { syncState().deletes }
    func syncDirOverrides() -> [String: String] { syncState().overrides }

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
        try setEncodedStateValue("gateways", gateways)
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
    private func appendGatewayHistory(_ gateway: String?) throws {
        let now = Date()
        var history = gatewayHistory() + [GatewayPeriod(at: now, gateway: gateway)]
        let cutoff = now.addingTimeInterval(-8 * 86400)
        if let last = history.lastIndex(where: { $0.at < cutoff }) { history.removeFirst(last) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(history).write(to: gatewayHistoryFile, options: .atomic)
    }

    func localLogins() -> [LocalLoginSelection] {
        Self.sources([LocalLoginSelection].self, from: readState()["localLogins"]) ?? []
    }

    func localLoginDetails() -> [String: LocalLoginDetails] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let state = readState()
        var details = Self.sources([String: LocalLoginDetails].self, from: state["localLoginDetails"]) ?? [:]
        guard var rows = state["localLogins"] as? [[String: Any]], rows.contains(where: { $0["plan"] != nil }) else {
            return details
        }
        for index in rows.indices {
            guard let plan = rows[index].removeValue(forKey: "plan") as? String,
                  let id = rows[index]["id"] as? String, id != "agy", details[id]?.plan == nil,
                  !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            details[id, default: LocalLoginDetails()].plan = plan
        }
        try? updateState { state in
            state["localLoginDetails"] = try encodedStateValue(details)
            state["localLogins"] = rows
        }
        return details
    }

    func saveLocalLoginDetails(_ details: [String: LocalLoginDetails]) throws {
        try setEncodedStateValue("localLoginDetails", details)
    }

    func saveLocalLogins(_ selections: [LocalLoginSelection]) throws {
        try setEncodedStateValue("localLogins", selections)
    }

    private func encodedStateValue<Value: Encodable>(_ value: Value) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    func setEncodedStateValue<Value: Encodable>(_ key: String, _ value: Value) throws {
        try setStateValue(key, encodedStateValue(value))
    }

    /// Set (or, with nil, remove) one top-level key in state.json.
    func setStateValue(_ key: String, _ value: Any?) throws {
        try updateState { state in
            if key == "cpaSources",
               let apis = state["apiSources"] as? [[String: Any]],
               apis.contains(where: { $0["cpaUpstream"] != nil }),
               let migrated = Self.apiSources(in: state) {
                // Pin legacy refs to the CPA IDs in state before changing the CPA list.
                state["apiSources"] = try encodedStateValue(migrated)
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
            return SyncEngine.run(manager: self)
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
            guard list.contains(name) else {
                throw ProfileError.profileNotFound(name)
            }
            let hidden = Set(state["hidden"] as? [String] ?? [])
            let current = state["activeGateway"] == nil ? state["activeProfile"] as? String : nil
            SettingsOrdering.moveVisible(name, by: offset, in: &list) { $0 == current || !hidden.contains($0) }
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
            guard hasProfile(name) else {
                throw ProfileError.profileNotFound(name)
            }
            // The account in use can't be deleted; switch away first. In
            // gateway mode activeProfile is just the parked official login,
            // not in use, so it may be deleted.
            if activeGateway() == nil && activeProfile() == name {
                throw ProfileError.activeAccount(name)
            }
            let dir = profilesDir.appendingPathComponent(name)
            try fm.removeItem(at: dir)
            try updateState { state in
                for key in ["activeProfile", "incompleteSwitch"] {
                    if let current = state[key] as? String, current == name {
                        state.removeValue(forKey: key)
                    }
                }
                for key in ["usageDisabled", "hidden", "order", "syncDisabled"] {
                    if let list = state[key] as? [String] {
                        state[key] = list.filter { $0 != name }
                    }
                }
                for key in ["colors", "syncDirOverrides"] {
                    if var map = state[key] as? [String: String] {
                        map.removeValue(forKey: name)
                        state[key] = map
                    }
                }
            }
        }
    }

    /// Refresh the snapshot of the currently-active account from Claude's
    /// live state. Same rotation/prune semantics as `saveCurrent(as:)` but
    /// no dialog — used for one-click "Update <Account>".
    @discardableResult
    func updateCurrent() throws -> String {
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
            return active
        }
    }

    /// Rename an account. Moves the on-disk profile directory and updates
    /// all references in state (active/incomplete switch targets, colors, ordering,
    /// usage/sync flags, and sync directory overrides) under `mutationGate`.
    /// Backups travel with the profile automatically since they live inside
    /// its directory.
    func rename(profile oldName: String, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try validateProfileName(trimmed)

        try tryLocked {
            guard hasProfile(oldName) else {
                throw ProfileError.profileNotFound(oldName)
            }
            guard oldName != trimmed else { return }

            if listProfiles().contains(where: { $0.lowercased() == trimmed.lowercased() }) {
                throw ProfileError.invalidName("已经有名为「\(trimmed)」的账号。")
            }

            let oldDir = profilesDir.appendingPathComponent(oldName)
            let newDir = profilesDir.appendingPathComponent(trimmed)
            try fm.moveItem(at: oldDir, to: newDir)

            do {
                try updateState { state in
                    for key in ["activeProfile", "incompleteSwitch"] where state[key] as? String == oldName {
                        state[key] = trimmed
                    }
                    if var colors = state["colors"] as? [String: String],
                       let hex = colors.removeValue(forKey: oldName) {
                        colors[trimmed] = hex
                        state["colors"] = colors
                    }
                    for key in ["usageDisabled", "hidden", "order", "syncDisabled"] {
                        if let list = state[key] as? [String] {
                            state[key] = list.map { $0 == oldName ? trimmed : $0 }
                        }
                    }
                    if var overrides = state["syncDirOverrides"] as? [String: String],
                       let path = overrides.removeValue(forKey: oldName) {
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

    func profileColors() -> [String: String] {
        readState()["colors"] as? [String: String] ?? [:]
    }

    // MARK: - Per-profile color

    /// Hex color string (e.g. "#34C759") chosen by the user for this profile,
    /// or nil if unset. Used for the menu bar icon background so the active
    /// account is visually distinct at a glance.
    func profileColorHex(for profile: String) -> String? {
        profileColors()[profile]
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
            let exists = hasProfile(name)
            if let incomplete, !exists || name != incomplete {
                throw ProfileError.incompleteSwitch(incomplete)
            }
            let gatewayActive = activeGateway() != nil
            guard exists else {
                throw ProfileError.profileNotFound(name)
            }
            let target = profilesDir.appendingPathComponent(name)

            try withClaudeQuit(progress) {
                // Check after Claude quits, including any config.json flushed at shutdown.
                if incomplete == nil, let current = activeProfile() {
                    try verifyLiveAccountMatches(profileName: current)
                }

                // A different key would make restored cookies unreadable.
                // Never rewrite the key here: any `security` write strips Claude's
                // `teamid:` partition entry, so the next Claude launch would prompt.
                try verifyKeychainKeyMatches(profile: target)

                try runSwitchSync(progress)

                // Leaving a gateway: back to the official service. If the
                // target is the account still in Claude's folder, that's all.
                if gatewayActive {
                    progress("正在切回官方模式…")
                    try DesktopGatewayConfig.restoreOfficial(support: support)
                    try updateState { $0.removeValue(forKey: "activeGateway") }
                    try appendGatewayHistory(nil)
                    if incomplete == nil && activeProfile() == name { return }
                }

                if incomplete == nil, !gatewayActive, let current = activeProfile(), current != name {
                    try saveOutgoing(current, progress: progress)
                }

                progress("正在恢复 \(name)…")
                try restoreClaudeFolder(from: target) {
                    try markSwitchIncomplete(to: name)
                }
                try setActiveProfile(name)
            }
        }
    }

    /// Point Claude Desktop at a gateway. From an account, its session is
    /// saved first as in an account switch; the live Claude folder is
    /// otherwise left alone, so switching back to that account is cheap.
    func switchTo(gateway: Gateway, apiKey: String, progress: @escaping (String) -> Void) throws {
        try locked {
            if let incomplete = incompleteSwitchTarget() { throw ProfileError.incompleteSwitch(incomplete) }
            let outgoing = activeGateway() == nil ? activeProfile() : nil
            try withClaudeQuit(progress) {
                if let outgoing { try verifyLiveAccountMatches(profileName: outgoing) }
                try runSwitchSync(progress)
                if let outgoing { try saveOutgoing(outgoing, progress: progress) }
                progress("正在写入 Gateway 配置…")
                try DesktopGatewayConfig.apply(gateway, apiKey: apiKey, support: support)
                try updateState { $0["activeGateway"] = gateway.id }
                try appendGatewayHistory(gateway.id)
            }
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
        let state = syncState()
        guard state.onSwitch else { return }
        progress("正在同步对话列表…")
        let sync = SyncEngine.run(manager: self, state: state)
        lastSyncResult = sync
        if !sync.ok && state.failAbort {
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

    /// Launch only after a successful switch. Failed switches leave Claude closed.
    private func withClaudeQuit(_ progress: (String) -> Void, _ body: () throws -> Void) throws {
        progress("正在退出 Claude…")
        guard claudeApp.quitAndWait(10) else { throw ProfileError.claudeDidNotQuit }
        try body()
        progress("正在打开 Claude…")
        claudeApp.launch()
    }

    // MARK: - Snapshot / restore (atomic via staging + rename)

    private func sessionEntries(in directory: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { !excludedItems.contains($0.lastPathComponent) }
    }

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
            try Data(key.utf8).write(to: keyURL, options: .atomic)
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
        for entry in try sessionEntries(in: claudeDir) {
            let name = entry.lastPathComponent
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
    /// If a manifest is present, verify it before touching the live folder.
    private func restoreClaudeFolder(
        from profileDir: URL,
        onBeforeCommitLiveChanges: () throws -> Void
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

        // Stage on the same volume before changing the live session.
        let staging = rootDir.appendingPathComponent(".restore-staging-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        var stagedNames: Set<String> = []
        for entry in try sessionEntries(in: snapshotDir) {
            let name = entry.lastPathComponent
            do {
                try fm.copyItem(at: entry, to: staging.appendingPathComponent(name))
            } catch {
                throw ProfileError.ioFailure("staging \(name): \(error.localizedDescription)")
            }
            stagedNames.insert(name)
        }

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
        for entry in try sessionEntries(in: claudeDir) where !stagedNames.contains(entry.lastPathComponent) {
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
        guard let currentKey = try? keychainReader() else { return }
        if savedKey != currentKey {
            throw ProfileError.keychainReadFailed(
                "这个账号保存的加密密钥和当前装的 Claude 不一致，登录信息解不开。" +
                "请在 Claude 里登录这个账号后重新保存。"
            )
        }
    }

    // MARK: - Manifest / integrity

    private func buildManifest(forSnapshotAt snapshotDir: URL, plistAt plistStaged: URL?) throws -> [String: Any] {
        var entries = try fm.contentsOfDirectory(
            at: snapshotDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ).map { "Claude/\($0.lastPathComponent)" }

        if plistStaged != nil {
            entries.append("preferences.plist")
        }

        return [
            "version": Self.manifestVersion,
            "createdAt": Date().ISO8601Format(),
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
    func listBackups(for profile: String) -> [String] {
        guard hasProfile(profile) else { return [] }
        let profileDir = profilesDir.appendingPathComponent(profile)
        guard let entries = try? fm.contentsOfDirectory(at: profileDir, includingPropertiesForKeys: nil)
        else { return [] }

        return entries.compactMap { url -> (String, Date, Int)? in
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
            return (name, date, suffix)
        }
        .sorted { ($0.1, $0.2) > ($1.1, $1.2) }
        .map(\.0)
    }

    /// If `profileDir/Claude` exists, rename it to a timestamped backup
    /// directory and return its URL; returns `nil` if there's nothing to back up.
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
        for backup in listBackups(for: profileDir.lastPathComponent).dropFirst(backupRingSize) {
            let path = profileDir.appendingPathComponent(backup)
            do {
                try fm.removeItem(at: path)
            } catch {
                Self.log.error("pruning backup \(backup, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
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
            throw ProfileError.invalidName("此名称已保留用于 Gateway 同步，请换一个名字。")
        }
    }
}
