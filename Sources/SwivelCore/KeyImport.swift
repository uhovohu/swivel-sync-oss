import Foundation
import notify

/// Swivel Sync: `Swivel --set-key …` stores a CPA, Quick or API key without the
/// settings window. The key comes in on standard input (a pipe), never as an
/// argument, so it is not shown, not kept in shell history and not put on the
/// clipboard; everything that is not secret is given as arguments.
///
///     … | Swivel --set-key api <ollama|deepseek|openai|claude|opencode> <名称> [--day N] [--amount X] [--cpa-upstream <上游名>]
///     Swivel --set-key api gemini <名称> [--balance X] [--expires YYYY-MM-DD] [--cpa-upstream <上游名>]
///     … | Swivel --set-key cpa <名称> [https://地址]
///     … | Swivel --set-key quick <名称> <https://查询地址>
///
/// An existing entry (same kind and name, or same CPA name) keeps its key when
/// standard input is empty. Gemini accepts settings directly without a key.
/// The CLI queues non-secret settings for the main app to save.
@MainActor
enum KeyImport {
    static let reloadNotification = "com.uhovohu.swivel-sync.reload-config"

    enum Target: Codable, Equatable {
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
      … | Swivel --set-key api <ollama|deepseek|openai|claude|opencode> <名称> [--day 每月发放日] [--amount 每期金额] [--cpa-upstream 上游名]
      Swivel --set-key api gemini <名称> [--balance 美元余额] [--expires YYYY-MM-DD] [--cpa-upstream 上游名]
      … | Swivel --set-key cpa <名称> [https://地址]
      … | Swivel --set-key quick <名称> <https://查询地址>
    Gemini 新建时必填 --balance，更新时提供 --balance 会重置计费起点。其他类型新建时须从标准输入提供密钥，更新配置时可用 < /dev/null 保留密钥。
    --cpa-upstream 为当前每台 CPA 选择此上游名下的全部凭证。省略时保留已选的 CPA 上游。
    """

    /// Parse everything after `--set-key`.
    nonisolated static func parse(_ args: [String]) throws -> Target {
        var positional: [String] = []
        var options: [String: String] = [:]
        var index = 0
        while index < args.count {
            let arg = args[index]
            if ["--day", "--amount", "--cpa-upstream", "--balance", "--expires"].contains(arg) {
                guard index + 1 < args.count, !args[index + 1].hasPrefix("--") else { throw UsageError(usage) }
                options[arg] = args[index + 1]
                index += 2
            } else if arg.hasPrefix("--") {
                throw UsageError(usage)
            } else {
                positional.append(arg)
                index += 1
            }
        }
        guard let first = positional.first else { throw UsageError(usage) }
        switch first {
        case "api":
            guard positional.count == 3 else { throw UsageError(usage) }
            let kinds: [String: APIKind] = ["ollama": .ollama, "deepseek": .deepseek,
                                            "openai": .openAI, "claude": .claudeGrant, "gemini": .gemini,
                                            "opencode": .opencode]
            guard let kind = kinds[positional[1].lowercased()] else { throw UsageError(usage) }
            let cpaUpstream = options["--cpa-upstream"]
            if kind == .gemini {
                guard options["--day"] == nil, options["--amount"] == nil else { throw UsageError(usage) }
                var balance: Double?
                var expiresAt: Date?
                if let raw = options["--balance"] {
                    guard let value = Double(raw), value.isFinite else { throw UsageError("请填写有效的美元余额。") }
                    balance = value
                }
                if let raw = options["--expires"] {
                    guard let date = APISource.parseExpiryDate(raw) else { throw UsageError("到期日格式须为 YYYY-MM-DD。") }
                    expiresAt = date
                }
                return .api(kind: kind, name: positional[2], day: nil, amount: nil, cpaUpstream: cpaUpstream,
                            balance: balance, expiresAt: expiresAt)
            }
            guard options["--balance"] == nil, options["--expires"] == nil else { throw UsageError(usage) }
            var day: Int?
            var amount: Double?
            if let raw = options["--day"] {
                guard let value = Int(raw) else { throw UsageError("发放日须为 1–28 的整数。") }
                day = value
            }
            if let raw = options["--amount"] {
                guard let value = Double(raw) else { throw UsageError("每期金额须为数字。") }
                amount = value
            }
            return .api(kind: kind, name: positional[2], day: day, amount: amount, cpaUpstream: cpaUpstream)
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
