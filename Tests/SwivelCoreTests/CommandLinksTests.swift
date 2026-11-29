import Foundation
import Testing
@testable import SwivelCore

@Suite("CommandLinks")
struct CommandLinksTests {
    @Test func linksMissingAndOwnButLeavesOthersAlone() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cmdlinks-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Swivel Sync.app")
        let bin = app.appendingPathComponent("Contents/Resources/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in CommandLinks.commands {
            let f = bin.appendingPathComponent(name)
            fm.createFile(atPath: f.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        let bundle = try #require(Bundle(path: app.path) ?? Bundle(url: app))
        let out = root.appendingPathComponent("bin")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        // claude-usage: an old link into the repo; api-usage: the user's own file.
        try fm.createSymbolicLink(atPath: out.appendingPathComponent("claude-usage").path,
                                  withDestinationPath: "/Users/x/git/swivel-sync/scripts/claude-usage")
        fm.createFile(atPath: out.appendingPathComponent("api-usage").path, contents: Data("mine".utf8))

        CommandLinks.install(bundle: bundle, binDir: out)

        let resources = try #require(bundle.resourceURL).appendingPathComponent("bin")
        for name in ["claude-usage", "cpa-usage"] {
            let dest = try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent(name).path)
            #expect(dest == resources.appendingPathComponent(name).path)
        }
        let mine = try String(contentsOf: out.appendingPathComponent("api-usage"), encoding: .utf8)
        #expect(mine == "mine")
    }
}
