import Foundation

enum ClaudeStatusLevel: String {
    case none, minor, major, critical, maintenance, unknown

    var pollingInterval: TimeInterval {
        switch self {
        case .none: return 300
        case .unknown: return 60
        default: return 30
        }
    }
}

struct ClaudeStatusSnapshot {
    let level: ClaudeStatusLevel
    let description: String           // e.g. "All Systems Operational"
}

final class ClaudeStatusChecker {
    private let endpoint = URL(string: "https://status.claude.com/api/v2/status.json")!
    private var timer: Timer?
    private var lastCheckStartedAt = Date.distantPast
    private var inFlight = false

    var onUpdate: ((ClaudeStatusSnapshot) -> Void)?

    private(set) var latest: ClaudeStatusSnapshot?

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        check()
    }

    func checkNow() {
        dispatchPrecondition(condition: .onQueue(.main))
        if Date().timeIntervalSince(lastCheckStartedAt) < 10 { return }
        check()
    }

    private func check() {
        guard !inFlight else { return }
        timer?.invalidate()
        inFlight = true
        lastCheckStartedAt = Date()

        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 8
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self else { return }
            let snap = Self.parse(data) ?? ClaudeStatusSnapshot(
                level: .unknown,
                description: "无法连接状态页"
            )
            DispatchQueue.main.async {
                self.inFlight = false
                self.latest = snap
                self.onUpdate?(snap)
                self.timer = Timer.scheduledTimer(withTimeInterval: snap.level.pollingInterval, repeats: false) {
                    [weak self] _ in self?.check()
                }
            }
        }.resume()
    }

    private static func parse(_ data: Data?) -> ClaudeStatusSnapshot? {
        guard
            let data = data,
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let status = obj["status"] as? [String: Any],
            let indicator = status["indicator"] as? String
        else { return nil }

        return ClaudeStatusSnapshot(
            level: ClaudeStatusLevel(rawValue: indicator) ?? .unknown,
            description: (status["description"] as? String) ?? indicator.capitalized
        )
    }
}
