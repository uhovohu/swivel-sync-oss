import Foundation

/// One Claude Desktop reply, from Claude Code's local transcripts.
struct UsageRecord: Equatable, Sendable {
    let id: String
    let time: Date
    let model: String
    let tokens: Int
}

/// One model's tokens on one gateway.
struct GatewayModelUsage: Equatable, Sendable {
    let model: String
    var day: Int
    var week: Int
}

/// Token use per gateway, read only from local transcript files
/// (`~/.claude/projects`). No network, no estimates.
final class GatewayUsageScanner: @unchecked Sendable {
    private struct Cached {
        let modified: Date
        let size: Int
        let records: [String: UsageRecord]
    }
    private var cache: [String: Cached] = [:]
    private let lock = NSLock()
    private let projects: URL

    init(projects: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")) {
        self.projects = projects
    }

    /// Desktop replies in files changed during the last 7 days, one per
    /// message id. Unchanged files come from the cache.
    func records(now: Date = Date()) -> [UsageRecord] {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-7 * 86400)
        var fresh: [String: Cached] = [:]
        var merged: [String: UsageRecord] = [:]
        for file in transcriptFiles() {
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = values.contentModificationDate, modified >= cutoff else { continue }
            let size = values.fileSize ?? 0
            let entry: Cached
            if let old = cache[file.path], old.modified == modified, old.size == size {
                entry = old
            } else {
                entry = Cached(modified: modified, size: size,
                               records: (try? Data(contentsOf: file)).map(Self.parse) ?? [:])
            }
            fresh[file.path] = entry
            merged.merge(entry.records) { $0.time >= $1.time ? $0 : $1 }
        }
        cache = fresh
        return Array(merged.values)
    }

    private func transcriptFiles() -> [URL] {
        let fm = FileManager.default
        func children(_ dir: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        }
        var files: [URL] = []
        for project in children(projects) {
            for item in children(project) {
                if item.pathExtension == "jsonl" {
                    files.append(item)
                } else {
                    files += children(item.appendingPathComponent("subagents")).filter { $0.pathExtension == "jsonl" }
                }
            }
        }
        return files
    }

    /// Desktop lines with usage; a reply written several times keeps its last line.
    static func parse(_ data: Data) -> [String: UsageRecord] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        let marker = Data("claude-desktop".utf8)
        var result: [String: UsageRecord] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) where line.range(of: marker) != nil {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["entrypoint"] as? String == "claude-desktop",
                  let message = obj["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let id = message["id"] as? String,
                  let stamp = obj["timestamp"] as? String,
                  let time = iso.date(from: stamp) ?? isoPlain.date(from: stamp) else { continue }
            let tokens = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
            if tokens == 0 { result[id] = nil; continue }
            result[id] = UsageRecord(id: id, time: time, model: message["model"] as? String ?? "?", tokens: tokens)
        }
        return result
    }

    /// Credit each record to the gateway in use at its time. Official periods,
    /// time before any record, and time since `untrustedSince` count for no one.
    /// Each gateway's models are sorted by 7-day tokens, largest first.
    static func attribute(_ records: [UsageRecord], history: [GatewayPeriod], untrustedSince: Date?,
                          now: Date, dayStart: Date) -> [String: [GatewayModelUsage]] {
        let periods = history.sorted { $0.at < $1.at }
        let weekStart = now.addingTimeInterval(-7 * 86400)
        var totals: [String: [String: GatewayModelUsage]] = [:]
        for record in records where record.time >= weekStart && record.time <= now {
            if let untrustedSince, record.time >= untrustedSince { continue }
            guard let gateway = periods.last(where: { $0.at <= record.time })?.gateway else { continue }
            var usage = totals[gateway, default: [:]][record.model] ?? GatewayModelUsage(model: record.model, day: 0, week: 0)
            usage.week += record.tokens
            if record.time >= dayStart { usage.day += record.tokens }
            totals[gateway, default: [:]][record.model] = usage
        }
        return totals.mapValues { $0.values.sorted { ($0.week, $1.model) > ($1.week, $0.model) } }
    }

    /// Local midnight today (system time zone).
    static func beijingDayStart(_ now: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.startOfDay(for: now)
    }

    /// `claude-opus-5-5` → `Opus 5.5`, `claude-haiku-4-5-20251001` → `Haiku 4.5`;
    /// anything else as is (minus a `[1m]`-style suffix).
    static func modelName(_ raw: String) -> String {
        var name = raw
        if let bracket = name.firstIndex(of: "[") { name = String(name[..<bracket]) }
        let parts = name.split(separator: "-").map(String.init)
        guard parts.count >= 3, parts[0] == "claude",
              let family = parts[1].first.map({ $0.uppercased() + parts[1].dropFirst() }),
              parts[1].allSatisfy(\.isLetter), Int(parts[2]) != nil else { return name }
        var version = parts[2]
        var rest = parts.dropFirst(3)
        if let minor = rest.first, minor.count <= 2, Int(minor) != nil {
            version += "." + minor
            rest = rest.dropFirst()
        }
        guard rest.allSatisfy({ $0.count == 8 && Int($0) != nil }), rest.count <= 1 else { return name }
        return "\(family) \(version)"
    }

    /// At most 5 characters: `950`, `820K`, `48.2M`, `312M`, `1.4B`.
    static func tokenCount(_ n: Int) -> String {
        guard n >= 1000 else { return "\(n)" }
        let units: [(Double, String)] = [(1e3, "K"), (1e6, "M"), (1e9, "B"), (1e12, "T")]
        for (scale, unit) in units {
            let v = Double(n) / scale
            if v < 99.95 { return String(format: "%.1f", v) + unit }
            if v < 999.5 { return String(format: "%.0f", v) + unit }
        }
        return String(format: "%.0fT", Double(n) / 1e12)
    }
}
