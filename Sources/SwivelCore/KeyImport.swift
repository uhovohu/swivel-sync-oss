import Foundation
import notify

/// Reads the key from stdin and queues non-secret settings for the resident app.
@MainActor
enum KeyImport {
    static let reloadNotification = "com.uhovohu.swivel-sync.reload-config"

    enum Target: Equatable {
        case api(kind: APIKind, name: String, day: Int?, amount: Double?, cpaUpstream: String? = nil,
                 balance: Double? = nil, expiresAt: Date? = nil)
        case cpa(name: String, url: String?)
        case quick(name: String, url: String)

        var requiresSecret: Bool {
            if case .api(let kind, _, _, _, _, _, _) = self { return kind.requiresSecret }
            return true
        }
    }

    struct UsageError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    nonisolated static let usage = """
    用法：
      … | Swivel --set-key api <ollama|deepseek|openai|claude|opencode|deeprelay> <名称> [--day 每月发放日] [--amount 每期金额] [--cpa-upstream 上游名]
      Swivel --set-key api gemini <名称> [--balance 美元余额] [--expires YYYY-MM-DD] [--cpa-upstream 上游名]
      Swivel --set-key api exa <名称> [--balance 永久额度] [--amount 每月赠额]
      Swivel --set-key api parallel <名称> [--expires YYYY-MM-DD]
      … | Swivel --set-key cpa <名称> [https://地址]
      … | Swivel --set-key quick <名称> <https://查询地址>
    Exa 新建时必填 --balance 和 --amount；Gemini 新建时必填 --balance。两者更新时提供 --balance 都会重置计费起点。Parallel 无需余额或密钥。其他类型新建时须从标准输入提供密钥，更新配置时可用 < /dev/null 保留密钥。
    --cpa-upstream 为当前每台 CPA 选择此上游名下的全部凭证。省略时保留已选的 CPA 上游。
    """

    /// Parse everything after `--set-key`.
    nonisolated static func parse(_ args: [String]) throws -> Target {
        var positional: [String] = []
        var options: [String: String] = [:]
        var arguments = args.makeIterator()
        while let arg = arguments.next() {
            if arg.hasPrefix("--") {
                guard let value = arguments.next(), !value.hasPrefix("--") else { throw UsageError(usage) }
                options[arg] = value
            } else {
                positional.append(arg)
            }
        }
        switch positional.first {
        case "api":
            guard positional.count == 3 else { throw UsageError(usage) }
            let kinds: [String: APIKind] = ["ollama": .ollama, "deepseek": .deepseek,
                                            "openai": .openAI, "claude": .claudeGrant, "gemini": .gemini,
                                            "exa": .exa, "parallel": .parallel, "opencode": .opencode,
                                            "deeprelay": .deeprelay]
            guard let kind = kinds[positional[1].lowercased()] else { throw UsageError(usage) }
            let allowed: Set<String>
            switch kind {
            case .exa: allowed = ["--balance", "--amount"]
            case .gemini: allowed = ["--balance", "--expires", "--cpa-upstream"]
            case .parallel: allowed = ["--expires"]
            default: allowed = ["--day", "--amount", "--cpa-upstream"]
            }
            guard allowed.isSuperset(of: options.keys) else { throw UsageError(usage) }
            var balance: Double?
            if let raw = options["--balance"] {
                guard let value = Double(raw), value.isFinite else { throw UsageError("请填写有效的美元余额。") }
                balance = value
            }
            var expiresAt: Date?
            if let raw = options["--expires"] {
                guard let date = APISource.parseExpiryDate(raw) else { throw UsageError("到期日格式须为 YYYY-MM-DD。") }
                expiresAt = date
            }
            var day: Int?
            var amount: Double?
            if let raw = options["--day"] {
                guard let value = Int(raw) else { throw UsageError("发放日须为 1–28 的整数。") }
                day = value
            }
            if let raw = options["--amount"] {
                guard let value = Double(raw), kind != .exa || (value.isFinite && value > 0) else {
                    throw UsageError(kind == .exa ? "每月赠额须为大于 0 的美元金额。" : "每期金额须为数字。")
                }
                amount = value
            }
            return .api(kind: kind, name: positional[2], day: day, amount: amount, cpaUpstream: options["--cpa-upstream"],
                        balance: balance, expiresAt: expiresAt)
        case "cpa":
            guard (2...3).contains(positional.count), options.isEmpty else { throw UsageError(usage) }
            return .cpa(name: positional[1], url: positional.count == 3 ? positional[2] : nil)
        case "quick":
            guard positional.count == 3, options.isEmpty else { throw UsageError(usage) }
            return .quick(name: positional[1], url: positional[2])
        default:
            throw UsageError(usage)
        }
    }

    /// Run the command; returns the process exit code.
    static func run(_ args: [String]) -> Int32 {
        do {
            let target = try parse(args)
            var secret = ""
            if target.requiresSecret {
                guard isatty(STDIN_FILENO) == 0 else {
                    throw UsageError("密钥要从管道送进来，不能手打。\n" + usage)
                }
                guard let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else {
                    throw UsageError("密钥须为 UTF-8 文本。")
                }
                secret = input
            }
            let secrets = SecretStore()
            let request = try KeyImportQueue(root: ConfigurationFileLock.root).submit(target, secret: secret,
                readSecret: { try secrets.secret(for: $0) },
                writeSecret: { try secrets.set($1, for: $0) })
            let status = request.preserveKey == true ? "已保留原密钥，" : "密钥已保存，"
            print("\(target.requiresSecret ? status : "")配置交由主程序处理：\(request.name)")
            notify_post(reloadNotification)
            return 0
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    /// Called only by the resident app, both at launch and on notification.
    static func applyPending(to store: CPAStore, root: URL = ConfigurationFileLock.root) throws {
        store.reloadFromDisk()
        try KeyImportQueue(root: root).drain(cpaIDs: store.sources.map(\.id)) { request in
            let secret = request.preserveKey == true ? nil : try store.secret(for: request.sourceID, fresh: true)
            switch request.configuration {
            case .cpa(let source): try store.save(source: source, secret: secret)
            case .quick(let source): try store.save(quick: source, secret: secret)
            case .api(let source):
                // Older Gemini requests could omit the upstream when updating a balance.
                let preserve = request.preserveCPABilling ?? (source.kind == .gemini && source.cpaBilling.isEmpty)
                try store.save(api: source, secret: secret, imported: true, preserveCPABilling: preserve)
            }
            store.reloadFromDisk(changedSourceIDs: request.keyChanged ? [request.sourceID] : [])
        }
    }
}
