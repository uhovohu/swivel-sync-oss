import AppKit

/// Hosts one native window and brings it to the front on subsequent shows.
@MainActor
final class ManagedWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var topLeft: NSPoint?
    var onClose: (() -> Void)?

    var isOpen: Bool { window?.isVisible == true }

    func show(title: String, makeController: () -> NSViewController) {
        if window == nil {
            let window = QuickResizeWindow(contentViewController: makeController())
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            if let topLeft { window.setFrameTopLeftPoint(topLeft) }
            else { window.center() }
            self.window = window
        }
        window?.title = title
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let window else { return }
        topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        self.window = nil
        let callback = onClose
        onClose = nil
        callback?()
    }
}

/// Resizes in a fixed short time instead of AppKit's distance-based default,
/// so page switches feel equally quick whatever the height change.
private final class QuickResizeWindow: NSWindow {
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0.2 }
}
