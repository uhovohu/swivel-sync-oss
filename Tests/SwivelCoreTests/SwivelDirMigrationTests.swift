import Foundation
import Testing
@testable import SwivelCore

@Suite("Swivel directory migration")
struct SwivelDirMigrationTests {
    private let fm = FileManager.default

    @Test func movesListSyncBackupsWithoutTouchingClaudeFolder() throws {
        let home = temporaryHome()
        defer { try? fm.removeItem(at: home) }
        let old = home.appendingPathComponent("Claude/claude-list-sync-bak")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("backup".utf8).write(to: old.appendingPathComponent("marker"))

        try SwivelDirMigration(home: home, agyScriptURL: nil).migrateListSyncBackups()

        let new = home.appendingPathComponent(".swivel/list-sync-backups")
        #expect(try Data(contentsOf: new.appendingPathComponent("marker")) == Data("backup".utf8))
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: home.appendingPathComponent("Claude").path))
        let attributes = try fm.attributesOfItem(atPath: home.appendingPathComponent(".swivel").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test func leavesBothBackupDirectoriesAloneWhenNewOneExists() throws {
        let home = temporaryHome()
        defer { try? fm.removeItem(at: home) }
        let old = home.appendingPathComponent("Claude/claude-list-sync-bak")
        let new = home.appendingPathComponent(".swivel/list-sync-backups")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: old.appendingPathComponent("marker"))
        try Data("new".utf8).write(to: new.appendingPathComponent("marker"))

        try SwivelDirMigration(home: home, agyScriptURL: nil).migrateListSyncBackups()

        #expect(try Data(contentsOf: old.appendingPathComponent("marker")) == Data("old".utf8))
        #expect(try Data(contentsOf: new.appendingPathComponent("marker")) == Data("new".utf8))
    }

    @Test func missingBackupDirectoriesAreNotAnError() throws {
        let home = temporaryHome()
        defer { try? fm.removeItem(at: home) }
        try fm.createDirectory(at: home, withIntermediateDirectories: true)

        try SwivelDirMigration(home: home, agyScriptURL: nil).migrateListSyncBackups()

        #expect(!fm.fileExists(atPath: home.appendingPathComponent(".swivel").path))
    }

    @Test func agyRootFallsBackToOldDirectoryUntilNewOneExists() throws {
        let home = temporaryHome()
        defer { try? fm.removeItem(at: home) }
        let old = home.appendingPathComponent(".agy-homes")
        let new = home.appendingPathComponent(".swivel/agy-homes")
        #expect(SwivelDirMigration.agyHomesRoot(in: home).path == new.path)

        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        #expect(SwivelDirMigration.agyHomesRoot(in: home).path == old.path)

        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        #expect(SwivelDirMigration.agyHomesRoot(in: home).path == new.path)
    }

    private func temporaryHome() -> URL {
        fm.temporaryDirectory.appendingPathComponent("swivel-migration-\(UUID().uuidString)")
    }
}
