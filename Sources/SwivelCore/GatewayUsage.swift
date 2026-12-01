import Foundation

/// One model's tokens on one gateway.
struct GatewayModelUsage: Equatable, Sendable {
    let model: String
    var day: Int
    var week: Int
}

enum GatewayUsageScanner {
    private struct LedgerEntry: Decodable {
        let ts: Double
        let models: [String: Tokens]

        struct Tokens: Decodable {
            let inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens: Int
            var total: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
        }
    }

    static func usage(sessions: URL, history: [GatewayPeriod], untrustedSince: Date? = nil,
                      now: Date = Date()) -> [String: [GatewayModelUsage]] {
        let weekStart = now.addingTimeInterval(-7 * 86400)
        let dayStart = Calendar.current.startOfDay(for: now)
        let periods = history.sorted { $0.at < $1.at }
        let decoder = JSONDecoder()
        var totals: [String: [String: GatewayModelUsage]] = [:]
        for file in ledgerFiles(in: sessions, modifiedSince: weekStart.addingTimeInterval(-86400)) {
            guard let data = try? Data(contentsOf: file) else { continue }
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard let entry = try? decoder.decode(LedgerEntry.self, from: line) else { continue }
                let time = Date(timeIntervalSince1970: entry.ts / 1000)
                guard time >= weekStart, time <= now else { continue }
                if let untrustedSince, time >= untrustedSince { continue }
                guard let gateway = periods.last(where: { $0.at <= time })?.gateway else { continue }
                for (model, tokens) in entry.models where tokens.total > 0 {
                    var usage = totals[gateway]?[model] ?? GatewayModelUsage(model: model, day: 0, week: 0)
                    usage.week += tokens.total
                    if time >= dayStart { usage.day += tokens.total }
                    totals[gateway, default: [:]][model] = usage
                }
            }
        }
        return totals.mapValues { $0.values.sorted { ($0.week, $1.model) > ($1.week, $0.model) } }
    }

    private static func ledgerFiles(in sessions: URL, modifiedSince cutoff: Date) -> [URL] {
        func children(_ dir: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        }
        return children(sessions).flatMap(children).flatMap { session in
            children(session.appendingPathComponent("usage-ledger")).filter { file in
                guard file.pathExtension == "ndjson",
                      let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                else { return false }
                return modified >= cutoff
            }
        }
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
