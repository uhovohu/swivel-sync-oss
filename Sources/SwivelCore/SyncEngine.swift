import Foundation
import os.log

/// Swivel Sync: built-in sidebar list sync (Swift port of `claude-list-sync`,
/// full mode). Claude Desktop keeps one copy of each Code session's sidebar
/// card per account (and one for Claude-3p); the conversations themselves are
/// shared. Every account's card folder is brought to the same state:
/// new/updated cards are copied from the side that chatted last, and deletions
/// propagate when they happened after the last chat.
///
/// Claude must be fully quit while this runs.
enum SyncEngine {
    private static let log = Logger(subsystem: "com.swivel.app", category: "SyncEngine")
    private static let fm = FileManager.default

    static let thirdPartyName = "Claude-3p"
    static func backupRoot(for manager: ProfileManager) -> URL {
        manager.home.appendingPathComponent("Claude/claude-list-sync-bak")
    }

    struct Result: Sendable {
        let ok: Bool
        let changed: Int
        let output: String
    }

    struct Side {
        let name: String
        let dir: URL?          // nil = not found
        let note: String       // why it wasn't found
    }

    // MARK: - Side discovery

    /// Every Swivel account plus Claude-3p, with its card folder if found.
    static func discoverSides(manager: ProfileManager) -> [Side] {
        let support = manager.home.appendingPathComponent("Library/Application Support")
        let active = manager.activeProfile()
        let overrides = manager.syncDirOverrides()
        let profiles = manager.listProfiles()
        func override(_ name: String) -> URL? {
            guard let p = overrides[name], FileManager.default.fileExists(atPath: p) else { return nil }
            return URL(fileURLWithPath: p)
        }
        var sides: [Side] = profiles.map { name in
            if let o = override(name) { return Side(name: name, dir: o, note: "") }
            let isActive = (name == active)
            let configDir = isActive ? manager.claudeDir : manager.snapshotClaudeDir(for: name)
            guard let cfgDir = configDir,
                  let uuid = accountUUID(configAt: cfgDir.appendingPathComponent("config.json")) else {
                return Side(name: name, dir: nil, note: "快照里找不到账号 ID")
            }
            let accountDir = support.appendingPathComponent("Claude/claude-code-sessions/\(uuid)")
            guard let dir = bestCardDir(in: accountDir) else {
                return Side(name: name, dir: nil, note: "没有侧边栏文件夹：登录这个号后打开一次 Code 页面")
            }
            return Side(name: name, dir: dir, note: "")
        }
        let thirdRoot = support.appendingPathComponent("Claude-3p/claude-code-sessions")
        let thirdDirs = (try? fm.contentsOfDirectory(at: thirdRoot, includingPropertiesForKeys: nil)) ?? []
        let third = override(thirdPartyName) ?? thirdDirs.compactMap { bestCardDir(in: $0) }
            .max { cardCount($0) < cardCount($1) }
        sides.append(Side(name: thirdPartyName, dir: third,
                          note: third == nil ? "没找到 3p 的侧边栏：需要打开并使用过 3p 模式" : ""))
        return sides
    }

    static func accountUUID(configAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uuid = obj["lastKnownAccountUuid"] as? String, !uuid.isEmpty else { return nil }
        return uuid
    }

    /// An account folder holds one subfolder per organization; the one with
    /// the most cards is the account's real sidebar.
    private static func bestCardDir(in accountDir: URL) -> URL? {
        let subs = ((try? fm.contentsOfDirectory(at: accountDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return subs.max { a, b in
            let ca = cardCount(a), cb = cardCount(b)
            if ca != cb { return ca < cb }
            return mtime(a) < mtime(b)
        }
    }

    private static func cardCount(_ dir: URL) -> Int {
        ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("local_") }.count
    }

    private static func mtime(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    // MARK: - Cards and deletion markers

    private struct Card { let path: URL; let title: String; let last: Int64 }
    private struct Marker { let path: URL; let time: Int64 }

    private static func cards(_ dir: URL) -> [String: Card] {
        var out: [String: Card] = [:]
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where f.hasPrefix("local_") && f.hasSuffix(".json") {
            let url = dir.appendingPathComponent(f)
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let sid = String(f.dropFirst("local_".count).dropLast(".json".count))
            let title = (obj["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(无标题)"
            let last = (obj["lastActivityAt"] as? NSNumber)?.int64Value
                ?? Int64(mtime(url).timeIntervalSince1970 * 1000)
            out[sid] = Card(path: url, title: title, last: last)
        }
        return out
    }

    private static func markers(_ dir: URL) -> [String: Marker] {
        var out: [String: Marker] = [:]
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasPrefix("deleted_") {
            let url = dir.appendingPathComponent(f)
            let text = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let t = text.flatMap { Int64($0) } ?? Int64(mtime(url).timeIntervalSince1970 * 1000)
            out[String(f.dropFirst("deleted_".count))] = Marker(path: url, time: t)
        }
        return out
    }

    // MARK: - Plan

    enum Kind: String { case add = "新增", update = "更新", delete = "删除", restore = "恢复" }
    struct Change { let kind: Kind; let from: String; let to: String; let sid: String; let title: String }

    private static func planOne(_ sid: String, order: [String],
                                c: [String: [String: Card]], m: [String: [String: Marker]],
                                syncDeletes: Bool) -> [Change] {
        var have: [String: Card] = [:]
        var dels: [String: Marker] = [:]
        for k in order {
            if let card = c[k]?[sid] { have[k] = card }
            else if let mk = m[k]?[sid] { dels[k] = mk }
        }
        if have.isEmpty { return [] }

        // Source = side that chatted last; ties go to the most recently written file.
        let src = order.filter { have[$0] != nil }.max { a, b in
            let ca = have[a]!, cb = have[b]!
            if ca.last != cb.last { return ca.last < cb.last }
            return mtime(ca.path) < mtime(cb.path)
        }!
        let s = have[src]!

        // A deletion at or after the last chat wins everywhere.
        // With deletion sync off, a deleted side is simply left alone.
        if let dk = dels.keys.max(by: { dels[$0]!.time < dels[$1]!.time }), dels[dk]!.time >= s.last {
            if !syncDeletes {
                for k in dels.keys { dels[k] = Marker(path: dels[k]!.path, time: .max) }
            } else {
            return order.filter { have[$0] != nil }.map { Change(kind: .delete, from: dk, to: $0, sid: sid, title: have[$0]!.title) }
            }
        }

        var out: [Change] = []
        for k in order where k != src {
            if let d = dels[k] {
                if d.time == .max { continue }
                out.append(Change(kind: .restore, from: src, to: k, sid: sid, title: s.title))
                continue
            }
            if let t = have[k] {
                if (try? Data(contentsOf: s.path)) == (try? Data(contentsOf: t.path)) { continue }
                out.append(Change(kind: .update, from: src, to: k, sid: sid, title: s.title))
            } else {
                out.append(Change(kind: .add, from: src, to: k, sid: sid, title: s.title))
            }
        }
        return out
    }

    // MARK: - Run

    /// Blocking; call off the main thread. `dryRun` reports the plan only.
    static func run(manager: ProfileManager, dryRun: Bool = false) -> Result {
        let all = discoverSides(manager: manager)
        let disabled = manager.syncDisabledSides()
        let sides = all.filter { $0.dir != nil && !disabled.contains($0.name) }
        let missing = all.filter { $0.dir == nil && !disabled.contains($0.name) && $0.name != thirdPartyName }

        if !missing.isEmpty {
            let lines = missing.map { "\($0.name)：\($0.note)" }.joined(separator: "\n")
            return Result(ok: false, changed: 0, output: "有账号找不到侧边栏文件夹：\n\(lines)\n\n可以在同步设置里取消勾选它。")
        }
        if sides.count < 2 {
            return Result(ok: true, changed: 0, output: "参与同步的不到两边，不用同步")
        }
        if !dryRun && manager.isClaudeRunning() {
            return Result(ok: false, changed: 0, output: "全量同步要先退出 Claude App")
        }

        let order = sides.map(\.name)
        let dirs = Dictionary(uniqueKeysWithValues: sides.map { ($0.name, $0.dir!) })
        let c = dirs.mapValues { cards($0) }
        let m = dirs.mapValues { markers($0) }
        let ids = Set(c.values.flatMap(\.keys)).union(m.values.flatMap(\.keys))

        let plan = ids.sorted().flatMap { planOne($0, order: order, c: c, m: m, syncDeletes: manager.syncDeletes) }
        var lines = plan.map { "\($0.kind.rawValue) \($0.from) -> \($0.to)：\($0.title)" }
        let folders = folderOrderPlan(manager: manager, sides: sides.map(\.name))
        if let folders {
            lines += folders.targets.map { "文件夹顺序 \(folders.source) -> \($0)" }
        }
        let total = plan.count + (folders?.targets.count ?? 0)

        if total == 0 {
            return Result(ok: true, changed: 0, output: "各边列表已经一致，不用同步")
        }
        if dryRun {
            lines.append("（预览，共 \(total) 处，没有改动文件）")
            return Result(ok: true, changed: total, output: lines.joined(separator: "\n"))
        }

        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f.string(from: Date())
        }()
        let root = backupRoot(for: manager)
        let bk: URL
        do {
            bk = try createBackupDirectory(in: root, stamp: stamp)
        } catch {
            log.error("sync backup dir create failed: \(error.localizedDescription, privacy: .public)")
            lines.append("同步出错：\(error.localizedDescription)")
            return Result(ok: false, changed: 0, output: lines.joined(separator: "\n"))
        }
        do {
            for (name, dir) in dirs {
                try fm.copyItem(at: dir, to: bk.appendingPathComponent(name))
            }
            for (url, data) in folders?.writes ?? [:] {
                let owner = url.deletingLastPathComponent().lastPathComponent
                try fm.copyItem(at: url, to: bk.appendingPathComponent("\(owner)-\(url.lastPathComponent)"))
                try data.write(to: url, options: .atomic)
            }
            for ch in plan {
                let target = dirs[ch.to]!
                let card = target.appendingPathComponent("local_\(ch.sid).json")
                switch ch.kind {
                case .delete:
                    if fm.fileExists(atPath: card.path) { try fm.removeItem(at: card) }
                    try replace(m[ch.from]![ch.sid]!.path, to: target.appendingPathComponent("deleted_\(ch.sid)"))
                case .restore:
                    try replace(c[ch.from]![ch.sid]!.path, to: card)
                    let marker = target.appendingPathComponent("deleted_\(ch.sid)")
                    if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
                case .add, .update:
                    try replace(c[ch.from]![ch.sid]!.path, to: card)
                }
            }
        } catch {
            log.error("sync failed: \(error.localizedDescription, privacy: .public)")
            lines.append("同步出错：\(error.localizedDescription)\n改动前的备份在 \(bk.path)")
            return Result(ok: false, changed: 0, output: lines.joined(separator: "\n"))
        }
        // Pruning old backups only starts once the user confirms it (state
        // "backupKeep"), since the first prune would remove many old folders.
        if let keep = manager.syncBackupKeep() { pruneBackups(in: root, keep: keep) }
        lines.append("完成 \(total) 处；备份在 \(bk.path)")
        return Result(ok: true, changed: total, output: lines.joined(separator: "\n"))
    }

    // MARK: - Folder order

    private struct FolderOrderPlan { let source: String; let targets: [String]; let writes: [URL: Data] }

    /// The Code sidebar's folder order lives in `claude_desktop_config.json`,
    /// one `code-projects-order.<account>` entry per account: the Swivel
    /// accounts share Claude's copy, Claude-3p has its own. The active
    /// account's order is copied to every other syncing side, so a folder
    /// moved on one account stays moved on all.
    private static func folderOrderPlan(manager: ProfileManager, sides: [String]) -> FolderOrderPlan? {
        let key = "code-projects-order."
        let file = "claude_desktop_config.json"
        let thirdDir = manager.home.appendingPathComponent("Library/Application Support/\(thirdPartyName)")

        // In gateway mode the folder order lives with Claude-3p, not the
        // official account parked in activeProfile — but only sync it when
        // Claude-3p is actually among the syncing sides.
        let sourceName: String?
        let sourceConfigDir: URL?
        let sourceLiveDir: URL
        if manager.activeGateway() != nil {
            guard sides.contains(thirdPartyName) else { return nil }
            sourceName = thirdPartyName
            sourceConfigDir = thirdDir
            sourceLiveDir = thirdDir
        } else {
            sourceName = manager.activeProfile()
            sourceConfigDir = manager.claudeDir
            sourceLiveDir = manager.claudeDir
        }
        guard let source = sourceName, sides.contains(source), let sourceConfigDir,
              let sourceUUID = accountUUID(configAt: sourceConfigDir.appendingPathComponent("config.json")),
              let order = epitaxyPrefs(sourceLiveDir.appendingPathComponent(file))?[key + sourceUUID] as? [Any]
        else { return nil }

        var targets: [String] = []
        var edited: [URL: [String: Any]] = [:]
        for name in sides where name != source {
            let configDir = name == thirdPartyName ? thirdDir : manager.snapshotClaudeDir(for: name)
            let liveDir = name == thirdPartyName ? thirdDir : manager.claudeDir
            guard let configDir, let uuid = accountUUID(configAt: configDir.appendingPathComponent("config.json")),
                  uuid != sourceUUID else { continue }
            let url = liveDir.appendingPathComponent(file)
            guard var prefs = edited[url] ?? epitaxyPrefs(url) else { continue }
            if NSArray(array: order).isEqual(to: prefs[key + uuid] as? [Any] ?? []) { continue }
            prefs[key + uuid] = order
            edited[url] = prefs
            targets.append(name)
        }
        var writes: [URL: Data] = [:]
        for (url, prefs) in edited {
            guard let data = try? Data(contentsOf: url),
                  var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            var preferences = root["preferences"] as? [String: Any] ?? [:]
            preferences["epitaxyPrefs"] = prefs
            root["preferences"] = preferences
            writes[url] = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        }
        guard !targets.isEmpty, writes.count == edited.count else { return nil }
        return FolderOrderPlan(source: source, targets: targets, writes: writes)
    }

    private static func epitaxyPrefs(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (root["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any] ?? [:]
    }

    // MARK: - Restore to backup

    /// All `列表同步_*` backup folders under `backupRoot`, newest first.
    static func listBackups(manager: ProfileManager) -> [URL] {
        let root = backupRoot(for: manager)
        let names = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("列表同步_") }
            .sorted(by: >)
        return names.map { root.appendingPathComponent($0) }
    }

    /// Bring every syncing account's sidebar back to the state captured in
    /// `backup`: cards that existed in the backup (newest file per id, across
    /// the backup's account subfolders) are written into every currently
    /// syncing account, replacing same-name files and clearing any matching
    /// `deleted_<id>` marker. Conversations created since the backup (no card
    /// for that id anywhere in the backup) are left untouched.
    ///
    /// Claude must be fully quit while this runs. Takes its own backup of the
    /// live folders first, in the same format as `run`, so the restore itself
    /// can be undone.
    static func restore(manager: ProfileManager, from backup: URL) -> Result {
        let all = discoverSides(manager: manager)
        let disabled = manager.syncDisabledSides()
        let sides = all.filter { $0.dir != nil && !disabled.contains($0.name) }
        if sides.isEmpty {
            return Result(ok: true, changed: 0, output: "没有参与同步的账号，不用恢复")
        }
        if manager.isClaudeRunning() {
            return Result(ok: false, changed: 0, output: "恢复要先退出 Claude App")
        }

        // Union of cards across the backup's account subfolders; newest file
        // wins when the same id appears more than once.
        let backupAccountDirs = ((try? fm.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)) ?? [])
        var winners: [String: URL] = [:]
        for dir in backupAccountDirs {
            for (sid, card) in cards(dir) {
                if let existing = winners[sid], mtime(existing) >= mtime(card.path) { continue }
                winners[sid] = card.path
            }
        }
        if winners.isEmpty {
            return Result(ok: true, changed: 0, output: "所选备份里没有卡片，不用恢复")
        }

        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f.string(from: Date())
        }()
        let root = backupRoot(for: manager)
        let bk: URL
        do {
            bk = try createBackupDirectory(in: root, stamp: stamp)
        } catch {
            log.error("restore backup dir create failed: \(error.localizedDescription, privacy: .public)")
            return Result(ok: false, changed: 0, output: "恢复出错：\(error.localizedDescription)")
        }

        do {
            for side in sides {
                try fm.copyItem(at: side.dir!, to: bk.appendingPathComponent(side.name))
            }
            for side in sides {
                let dir = side.dir!
                for (sid, src) in winners {
                    try replace(src, to: dir.appendingPathComponent("local_\(sid).json"))
                    let marker = dir.appendingPathComponent("deleted_\(sid)")
                    if fm.fileExists(atPath: marker.path) { try fm.removeItem(at: marker) }
                }
            }
        } catch {
            log.error("restore failed: \(error.localizedDescription, privacy: .public)")
            return Result(ok: false, changed: 0,
                           output: "恢复出错：\(error.localizedDescription)\n改动前的备份在 \(bk.path)")
        }
        return Result(ok: true, changed: winners.count,
                       output: "已恢复到备份时间点（备份里共 \(winners.count) 条对话）；恢复前的备份在 \(bk.path)")
    }

    static func createBackupDirectory(in root: URL, stamp: String) throws -> URL {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var name = "列表同步_\(stamp)"
        var suffix = 1
        while fm.fileExists(atPath: root.appendingPathComponent(name).path) {
            name = "列表同步_\(stamp)-\(suffix)"
            suffix += 1
        }
        let directory = root.appendingPathComponent(name)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    /// Copy preserving the source's dates (like Python's shutil.copy2).
    private static func replace(_ src: URL, to dst: URL) throws {
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.copyItem(at: src, to: dst)
    }

    private static func pruneBackups(in backupRoot: URL, keep: Int) {
        let all = ((try? fm.contentsOfDirectory(atPath: backupRoot.path)) ?? [])
            .filter { $0.hasPrefix("列表同步_") }
            .sorted()
        for name in all.dropLast(max(keep, 1)) {
            try? fm.removeItem(at: backupRoot.appendingPathComponent(name))
        }
    }
}
