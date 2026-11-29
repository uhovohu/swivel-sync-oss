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
    /// Profile color palette. "Identity" colors — sophisticated and
    /// curated, ~60% saturation. Deliberately muted so the bright
    /// status rays drawn on top have clear visual hierarchy. Each hue
    /// is well-separated from its neighbors on the color wheel, so 10
    /// profiles remain distinguishable at 22-point menu bar size.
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

    /// Small 12×12 rounded colored square for use as a menu item leading
    /// icon. Outline uses the dynamic `separatorColor` so the edge
    /// reads correctly in both light and dark menu appearances — a
    /// fixed black outline (the previous behaviour) disappeared in
    /// dark mode.
    static func colorSwatch(hex: String) -> NSImage? {
        guard let color = NSColor(hexString: hex) else { return nil }
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size)
        img.lockFocus()
        color.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 3, yRadius: 3).fill()
        NSColor.separatorColor.setStroke()
        let border = NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: size).insetBy(dx: 0.25, dy: 0.25),
            xRadius: 3, yRadius: 3
        )
        border.lineWidth = 0.5
        border.stroke()
        img.unlockFocus()
        return img
    }

    /// Status colors for the popover banner and footer dot.
    /// Unknown/loading maps to gray inside the translucent surface.
    static func statusColor(for level: ClaudeStatusLevel?) -> Color {
        guard let level = level, level != .unknown else { return Color(.systemGray) }
        let hex: String
        switch level {
        case .none:        hex = "#22C55E"   // emerald — operational
        case .minor:       hex = "#F59E0B"   // amber — warning
        case .major:       hex = "#EF4444"   // red — alert
        case .critical:    hex = "#EF4444"   // red — same visual weight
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

/// Legibility backing for SwiftUI content placed over a behind-window
/// `NSVisualEffectView` (the popover uses one).
///
/// The macOS semantic label colors (`.secondary` / `.tertiary` /
/// `.quaternary`), which the rows lean on heavily, are calibrated to read
/// against an opaque window background. Over translucent glass there is no
/// such background, so on a bright wallpaper the wallpaper blurs straight
/// through and the muted text washes out — pronounced in light mode (dark
/// glass already darkens bright content enough to keep its text readable).
/// This lays the assumed backing back in: `windowBackgroundColor` is a
/// dynamic color (light in light mode, dark in dark mode), at a partial
/// opacity so the blur still reads through. Heavier in light mode where the
/// problem is; a light touch in dark mode where the glass was already fine.
///
/// Tuning knob: raise the opacities for more contrast / less glass, lower
/// them for more glass / less contrast.
private struct GlassLegibilityScrim: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 0, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor)
                    .opacity(colorScheme == .dark ? 0.3 : 0.6))
        )
    }
}

extension View {
    /// See `GlassLegibilityScrim`.
    func glassLegibilityScrim() -> some View {
        modifier(GlassLegibilityScrim())
    }
}
