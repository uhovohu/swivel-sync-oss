import AppKit
import SwiftUI

/// Hosts one native window and brings it to the front on subsequent shows.
final class ManagedWindow {
    private var window: NSWindow?

    var isOpen: Bool { window?.isVisible == true }

    func show<Content: View>(title: String, contentSize: NSSize, minContentSize: NSSize,
                             @ViewBuilder content: () -> Content) {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: content()))
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(contentSize)
            window.contentMinSize = minContentSize
            window.center()
            self.window = window
        }
        window?.title = title
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }
}
