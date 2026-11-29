import AppKit

/// Tracks whether the user is actively in Claude right now, so a switch can
/// warn before it quits Claude and discards an in-progress message.
///
/// `likelyInUse()` checks live whether Claude is frontmost. The only thing
/// this monitor adds is `lastFrontmostAt`, used for the short grace window
/// right after Claude loses focus (`didDeactivateApplicationNotification`).
final class ClaudeActivityMonitor {
    private let inUseWindow: TimeInterval = 5

    private var lastFrontmostAt: Date?
    private var deactivationObserver: NSObjectProtocol?

    func start() {
        deactivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == ClaudeAppController.bundleID
            else { return }
            self.lastFrontmostAt = Date()
        }
    }

    deinit {
        if let deactivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(deactivationObserver)
        }
    }

    /// Best-effort: is the user likely mid-conversation in Claude right now?
    ///   - Claude is running AND currently frontmost, OR
    ///   - Claude was frontmost within the last `inUseWindow` seconds.
    func likelyInUse() -> Bool {
        guard ClaudeAppController.isRunning() else { return false }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ClaudeAppController.bundleID {
            return true
        }
        if let last = lastFrontmostAt,
           Date().timeIntervalSince(last) < inUseWindow {
            return true
        }
        return false
    }
}
