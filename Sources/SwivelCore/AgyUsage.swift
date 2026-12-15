import Foundation

struct AgyUsageError: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { "agy usage 查询失败：\(reason)" }
}

/// A single invocation. Serialize launch, cancellation, timeout and completion.
final class AgyUsage: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Swivel.agy.usage", qos: .utility)
    private let process = Process()
    private var pending: CheckedContinuation<Data, Error>?
    private var cancelled = false

    func run(home: URL) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.pending = continuation
                    if self.cancelled { self.finish(.failure(CancellationError())) }
                    else { self.start(home: home) }
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.stop(CancellationError())
            }
        }
    }

    private func start(home: URL) {
        process.executableURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy")
        process.arguments = ["usage", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // stdout goes to a file, not a pipe: agy's language server inherits
        // it and may linger after agy exits, which would hold a pipe open
        // and keep a read-to-EOF waiting until the timeout.
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("swivel-agy-usage-\(UUID().uuidString).json")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil),
              let output = try? FileHandle(forWritingTo: outputURL) else {
            finish(.failure(AgyUsageError("无法创建输出文件")))
            return
        }
        process.standardOutput = output
        process.terminationHandler = { finished in
            try? output.close()
            let data = (try? Data(contentsOf: outputURL)) ?? Data()
            try? FileManager.default.removeItem(at: outputURL)
            let code = finished.terminationStatus
            self.queue.async {
                self.finish(code == 0 ? .success(data) : .failure(AgyUsageError("退出码 \(code)")))
            }
        }
        do { try process.run() } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: outputURL)
            finish(.failure(AgyUsageError("无法启动：\(error.localizedDescription)")))
            return
        }
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.stop(AgyUsageError("查询超时（30 秒）"))
        }
    }

    private func stop(_ error: Error) {
        if process.isRunning { process.terminate() }
        finish(.failure(error))
    }

    private func finish(_ result: Result<Data, Error>) {
        pending?.resume(with: result)
        pending = nil
    }
}
