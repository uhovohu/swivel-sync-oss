import AppKit

public func launchSwivel() {
    // Swivel Sync: `Swivel --sync-preview` prints what a sync would change
    // (no files touched) and exits; `--sync-sides` lists the detected folders.
    let args = CommandLine.arguments
#if DEBUG
    if args.dropFirst().first == "--render-previews" {
        exit(MainActor.assumeIsolated { PreviewRenderer.run(Array(args.dropFirst(2))) })
    }
#endif
    if args.contains("--sync-preview") || args.contains("--sync-sides") {
        let manager = ProfileManager(cleanStaging: false)
        if args.contains("--sync-sides") {
            for s in SyncEngine.discoverSides(manager: manager) {
                print("\(SyncEngine.displayName(s.name))\t\(s.dir?.path ?? "未找到：" + s.note)")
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
    withExtendedLifetime(delegate) { app.run() }
}
