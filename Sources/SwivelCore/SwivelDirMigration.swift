import Foundation

/// One-time, whole-directory moves into ~/.swivel. Account discovery keeps
/// using the old agy root until its migration has actually completed.
struct SwivelDirMigration {
    let home: URL
    let agyScriptURL: URL?

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         agyScriptURL: URL? = Bundle.main.resourceURL?.appendingPathComponent("bin/agy-account")) {
        self.home = home
        self.agyScriptURL = agyScriptURL
    }

    static func start() {
        DispatchQueue.global(qos: .utility).async {
            SwivelDirMigration().run()
        }
    }

    static var agyRootName: String { ".swivel/agy-homes" }

    static func agyHomesRoot(in home: URL) -> URL {
        let fm = FileManager.default
        let new = home.appendingPathComponent(agyRootName)
        let old = home.appendingPathComponent(".agy-homes")
        return fm.fileExists(atPath: new.path) || !fm.fileExists(atPath: old.path) ? new : old
    }

    func run() {
        do { try migrateListSyncBackups() }
        catch { NSLog("Swivel backup migration failed: %@", error.localizedDescription) }
        migrateAgyHomes()
    }

    func migrateListSyncBackups() throws {
        let fm = FileManager.default
        let old = home.appendingPathComponent("Claude/claude-list-sync-bak")
        let new = home.appendingPathComponent(".swivel/list-sync-backups")
        guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { return }
        try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.moveItem(at: old, to: new)
    }

    private func migrateAgyHomes() {
        guard let agyScriptURL else { return }
        let process = Process()
        process.executableURL = agyScriptURL
        process.arguments = ["migrate"]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus != 0 {
                NSLog("Swivel agy migration failed: %@", text)
            } else if !text.isEmpty {
                NSLog("Swivel agy migration: %@", text)
            }
        } catch {
            NSLog("Swivel agy migration failed: %@", error.localizedDescription)
        }
    }
}
