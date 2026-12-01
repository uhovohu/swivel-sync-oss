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
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        proc.arguments = ["find-generic-password", "-s", "Claude Safe Storage", "-a", "Claude Key", "-w"]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do { try proc.run() } catch {
            throw KeychainError.runFailed(-1, "failed to launch: \(error.localizedDescription)")
        }
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw KeychainError.runFailed(proc.terminationStatus, message)
        }
        let key = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return key.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
