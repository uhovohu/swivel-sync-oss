import AppKit

/// Entry point the thin `Swivel` executable calls. Lives in the library so
/// the executable target is just `main.swift` → `launchSwivel()`, which keeps
/// all logic in `SwivelCore` where the test target can reach it via
/// `@testable import`.
public func launchSwivel() {
    // Swivel Sync: `Swivel --sync-preview` prints what a sync would change
    // (no files touched) and exits; `--sync-sides` lists the detected folders.
    let args = CommandLine.arguments
    if args.contains("--sync-preview") || args.contains("--sync-sides") {
        let manager = ProfileManager(home: FileManager.default.homeDirectoryForCurrentUser, cleanStaging: false)
        if args.contains("--sync-sides") {
            for s in SyncEngine.discoverSides(manager: manager) {
                print("\(s.name)\t\(s.dir?.path ?? "未找到：" + s.note)")
            }
        } else {
            print(SyncEngine.run(manager: manager, dryRun: true).output)
        }
        exit(0)
    }
    // `Swivel --set-key …` queues settings and stores a key for sources
    // that require one, then exits (see KeyImport).
    if let index = args.firstIndex(of: "--set-key") {
        let rest = Array(args[(index + 1)...])
        exit(MainActor.assumeIsolated { KeyImport.run(rest) })
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()   // blocks until quit; `delegate` stays retained for the run
}
