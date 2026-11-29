import AppKit

/// The user's choice of menu-bar icon. Stored in UserDefaults under
/// `menuBarIconStyle`; `.sync` is the default.
enum MenuBarIconStyle: String, CaseIterable {
    case sync, anthropic

    var displayName: String {
        switch self {
        case .sync: return "循环箭头"
        case .anthropic: return "A\\"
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

    /// Builds the template image (`isTemplate = true`) for `style`. macOS
    /// tints template images to match the light/dark menu bar.
    static func makeTemplate(style: MenuBarIconStyle = .current) -> NSImage? {
        switch style {
        case .sync: return bundledImage("MenuBarSync", height: 16)
        case .anthropic: return bundledImage("MenuBarIcon", height: 11.5)
        }
    }

    private static func bundledImage(_ resource: String, height: CGFloat) -> NSImage? {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "png"),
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
