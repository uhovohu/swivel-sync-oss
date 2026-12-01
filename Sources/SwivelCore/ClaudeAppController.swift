import AppKit
import os.log

enum ClaudeAppController {
    static let bundleID = "com.anthropic.claudefordesktop"
    private static let log = Logger(subsystem: "com.swivel.app", category: "ClaudeAppController")

    private static var runningApps: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    }

    static func isRunning() -> Bool {
        !runningApps.isEmpty
    }

    static func quit() {
        for app in runningApps {
            app.terminate()
        }
    }

    /// Block until Claude is no longer running, or timeout expires.
    /// Escalates to forceTerminate halfway through.
    static func waitUntilQuit(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let escalateAt = Date().addingTimeInterval(timeout / 2)
        var escalated = false
        while Date() < deadline {
            if !isRunning() { return true }
            if !escalated, Date() > escalateAt {
                for app in runningApps { app.forceTerminate() }
                escalated = true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !isRunning()
    }

    static func launch() {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            log.error("Claude Desktop not found; cannot relaunch after switch")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error {
                log.error("relaunch failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
