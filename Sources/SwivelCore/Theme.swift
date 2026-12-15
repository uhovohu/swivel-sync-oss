import AppKit
import SwiftUI

extension NSColor {
    /// Parse "#RRGGBB" or "RRGGBB" back into an sRGB color.
    convenience init?(hexString: String) {
        var hex = hexString
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

/// One named color choice offered in the "Profile Color" menu. `hex` is
/// what we persist (stable across OS appearance changes — system colors
/// would resolve differently under macOS accent/appearance overrides).
struct ColorPreset {
    let name: String
    let hex: String
}

/// Palette, swatches and status colors for the popover.
enum MenuStyle {
    static let colorPresets: [ColorPreset] = [
        ColorPreset(name: "红",     hex: "#BE3A3A"),   // warm brick red
        ColorPreset(name: "橙",  hex: "#D97757"),   // Claude brand coral
        ColorPreset(name: "琥珀",   hex: "#C68A2B"),   // warm gold
        ColorPreset(name: "绿",   hex: "#4A8659"),   // forest / sage
        ColorPreset(name: "青",    hex: "#2D8B89"),   // deep teal
        ColorPreset(name: "蓝",    hex: "#3559A1"),   // confident cobalt
        ColorPreset(name: "靛蓝",  hex: "#5050A8"),   // indigo
        ColorPreset(name: "紫",  hex: "#7246B0"),   // rich plum
        ColorPreset(name: "粉",    hex: "#B84381"),   // rose (not neon)
        ColorPreset(name: "灰",   hex: "#5F6773")    // cool neutral gray
    ]

    static func colorSwatch(hex: String) -> NSImage? {
        guard let color = NSColor(hexString: hex) else { return nil }
        let size = NSSize(width: 12, height: 12)
        return NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
            NSColor.separatorColor.setStroke()
            let border = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.25, dy: 0.25),
                xRadius: 3, yRadius: 3
            )
            border.lineWidth = 0.5
            border.stroke()
            return true
        }
    }

    /// Status colors for the popover banner and footer dot.
    /// Unknown/loading maps to gray inside the translucent surface.
    static func statusColor(for level: ClaudeStatusLevel?) -> Color {
        guard let level else { return Color(.systemGray) }
        let hex: String
        switch level {
        case .none:        hex = "#22C55E"   // emerald — operational
        case .minor:       hex = "#F59E0B"   // amber — warning
        case .major, .critical: hex = "#EF4444"
        case .maintenance: hex = "#3B82F6"   // cobalt — info
        case .unknown:     return Color(.systemGray)
        }
        return Color(nsColor: NSColor(hexString: hex) ?? .white)
    }
}

extension Color {
    /// Parse "#RRGGBB" via the existing NSColor bridge so SwiftUI views
    /// share one hex parser with the AppKit icon code.
    init?(hexString: String) {
        guard let ns = NSColor(hexString: hexString) else { return nil }
        self.init(nsColor: ns)
    }
}

/// Muted text needs a stronger backing over bright wallpaper in light mode.
private struct GlassLegibilityScrim: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(Color(nsColor: .windowBackgroundColor)
            .opacity(colorScheme == .dark ? 0.3 : 0.6))
    }
}

extension View {
    @ViewBuilder
    func glassLegibilityScrim() -> some View {
        if #available(macOS 26, *) {
            self
        } else {
            modifier(GlassLegibilityScrim())
        }
    }
}
