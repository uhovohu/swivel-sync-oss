import AppKit
import SwiftUI

/// Hosts a single native window: shows it if already open (bringing it to front),
/// otherwise creates it. Callers own any model/reload logic; this only owns the
/// NSWindow lifecycle shared by the app's settings windows.
final class ManagedWindow {
    private var window: NSWindow?

    var isOpen: Bool { window?.isVisible == true }

    /// Shows the window if already created (updating its title and bringing it
    /// to front), otherwise builds one hosting `content` and shows it.
    func show<Content: View>(title: String, @ViewBuilder content: () -> Content) {
        if let window {
            window.title = title
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: content())
        let window = NSWindow(contentViewController: host)
        window.title = title
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }
}
