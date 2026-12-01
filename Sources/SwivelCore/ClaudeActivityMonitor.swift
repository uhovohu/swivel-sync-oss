import AppKit

/// Warn while Claude is frontmost and for five seconds after it loses focus.
final class ClaudeActivityMonitor {
    private var lastFrontmostAt = Date.distantPast
    private var deactivationObserver: NSObjectProtocol?

    func start() {
        deactivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == ClaudeAppController.bundleID
            else { return }
            self?.lastFrontmostAt = Date()
        }
    }

    deinit {
        if let deactivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(deactivationObserver)
        }
    }

    func likelyInUse() -> Bool {
        ClaudeAppController.isRunning() &&
            (NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ClaudeAppController.bundleID ||
             Date().timeIntervalSince(lastFrontmostAt) < 5)
    }
}
