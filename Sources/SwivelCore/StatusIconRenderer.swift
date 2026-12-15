import AppKit

/// The user's choice of menu-bar icon. Stored in UserDefaults under
/// `menuBarIconStyle`; `.sync` is the default.
enum MenuBarIconStyle: String, CaseIterable {
    case sync, anthropic

    var displayName: String {
        switch self {
        case .sync: return "循环箭头"
        case .anthropic: return "Anthropic"
        }
    }

    private static let defaultsKey = "menuBarIconStyle"

    static var current: MenuBarIconStyle {
        get {
            UserDefaults.standard.string(forKey: defaultsKey).flatMap(MenuBarIconStyle.init(rawValue:)) ?? .sync
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }
}

/// Renders the menu-bar template icon for the user's chosen style.
enum StatusIconRenderer {
    static func makeTemplate(style: MenuBarIconStyle = .current) -> NSImage? {
        switch style {
        case .sync: return bundledImage("MenuBarSync", height: 16)
        case .anthropic: return bundledImage("MenuBarIcon", height: 11.5)
        }
    }

    /// Template icon centered in a uniform 16×16 pt box so popup menu items align cleanly.
    static func makeMenuIcon(style: MenuBarIconStyle) -> NSImage? {
        guard let icon = makeTemplate(style: style) else { return nil }
        let canvas = NSSize(width: 16, height: 16)
        let framed = NSImage(size: canvas, flipped: false) { _ in
            let origin = NSPoint(
                x: ((canvas.width - icon.size.width) / 2).rounded(),
                y: ((canvas.height - icon.size.height) / 2).rounded()
            )
            icon.draw(in: NSRect(origin: origin, size: icon.size))
            return true
        }
        framed.isTemplate = true
        framed.accessibilityDescription = style.displayName
        return framed
    }

    private static func bundledImage(_ resource: String, height: CGFloat) -> NSImage? {
        guard let url = Bundle.resourceURL(resource, ext: "png"),
              let src = NSImage(contentsOf: url) else { return nil }
        let width = (height * src.size.width / max(src.size.height, 1)).rounded()
        let img = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            src.draw(in: rect)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Swivel Sync"
        return img
    }
}

extension Bundle {
    static func resourceURL(_ name: String, ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }
        #if DEBUG
        // Preview builds run as a bare SPM executable outside a .app bundle.
        let fallback = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/\(name).\(ext)")
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        #endif
        return nil
    }
}
