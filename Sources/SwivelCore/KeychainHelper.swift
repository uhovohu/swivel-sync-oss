import Foundation

enum KeychainError: LocalizedError {
    case runFailed(Int32, String)
    var errorDescription: String? {
        switch self {
        case .runFailed(let code, let msg): return "security exited \(code): \(msg)"
        }
    }
}

/// Read Claude's cookie encryption key. Writing it would change its Keychain access permissions.
enum KeychainHelper {
    static func readSafeStorageKey() throws -> String {
        let result: Subprocess.Result
        do {
            result = try Subprocess.run(URL(fileURLWithPath: "/usr/bin/security"),
                ["find-generic-password", "-s", "Claude Safe Storage", "-a", "Claude Key", "-w"], stderr: .capture)
        } catch {
            throw KeychainError.runFailed(-1, "failed to launch: \(error.localizedDescription)")
        }
        guard result.status == 0 else {
            throw KeychainError.runFailed(result.status, String(data: result.error, encoding: .utf8) ?? "")
        }
        return (String(data: result.output, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
