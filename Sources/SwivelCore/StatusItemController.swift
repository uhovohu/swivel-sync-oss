import AppKit
import SwiftUI

/// Left-click toggles the popover.
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()

    // Accessory apps do not always deactivate when another app receives a click.
    private var clickOutsideMonitor: Any?

    /// Behind-window blur for systems without native popover glass.
    private lazy var glassView: NSVisualEffectView = {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }()

    var onWillShow: (() -> Void)?

    init(statusItem: NSStatusItem, rootView: PopoverRootView) {
        super.init()

        // Opening and closing use the system animation. Once shown, turn
        // animation off: with .preferredContentSize sizing, a resize after
        // a row-count change would otherwise animate from the stale size
        // and flash a visible empty band. Closing paths turn it back on.
        popover.behavior = .transient
        popover.animates = false
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonClicked(_:))
            button.sendAction(on: .leftMouseUp)
        }
    }

    func closePopover() {
        popover.animates = true
        popover.performClose(nil)
    }

    @objc private func statusButtonClicked(_ sender: NSStatusBarButton) {
        if popover.isShown {
            closePopover()
        } else {
            onWillShow?()
            popover.animates = true
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            // Key status lets the popover receive hover + menu clicks
            // immediately, without an extra activating click.
            let window = popover.contentViewController?.view.window
            window?.makeKey()
            // Clear initial keyboard focus so the first control (the header
            // save button) doesn't open ringed/"selected". SwiftUI assigns
            // first responder on the next runloop tick, so clear it after.
            DispatchQueue.main.async { window?.makeFirstResponder(nil) }
            // Belt-and-suspenders: popoverWillShow already tried, but if
            // it fired before the window existed this attempt catches it.
            installGlassBackground()
            installClickOutsideMonitor()
        }
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        installGlassBackground()
    }

    func popoverDidShow(_ notification: Notification) {
        popover.animates = false
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        popover.animates = true
        return true
    }

    func popoverWillClose(_ notification: Notification) {
        popover.animates = true
    }

    func popoverDidClose(_ notification: Notification) {
        popover.animates = false
        // Single teardown point — covers click-outside, performClose
        // from UIActions, the toggle path, and escape.
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }

    /// On older systems, insert the blur between the frame and SwiftUI content.
    private func installGlassBackground() {
        if #available(macOS 26, *) { return }
        guard let contentView = popover.contentViewController?.view,
              let frameView = contentView.window?.contentView?.superview,
              glassView.superview !== frameView
        else { return }
        glassView.frame = frameView.bounds
        glassView.autoresizingMask = [.width, .height]
        frameView.addSubview(glassView, positioned: .below, relativeTo: contentView)
    }

    private func installClickOutsideMonitor() {
        guard clickOutsideMonitor == nil else { return }
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            self?.closePopover()
        }
    }
}
