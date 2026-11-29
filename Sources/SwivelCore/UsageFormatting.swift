import SwiftUI

/// Formatting and colors shared by quota rows.
enum UsageFormatting {
    /// Short "time-until-reset" used by quota rows.
    ///   >= 24h → "3d 21h" or "4d" when hours are zero (weekly windows)
    ///   >= 1h  → "1h 47m" or "2h" when minutes are zero
    ///   1m–59m → "47m"
    ///   <= 0   → "due"
    static func shortResetDelta(to reset: Date) -> String {
        let delta = reset.timeIntervalSince(Date())
        if delta <= 0 { return "due" }
        if delta < 60 { return "<1m" }
        if delta < 3600 { return "\(Int(delta / 60))m" }
        if delta < 86400 {
            let h = Int(delta / 3600)
            let m = Int((delta - Double(h) * 3600) / 60)
            return m > 0 ? "\(h)h \(m)m" : "\(h)h"
        }
        let d = Int(delta / 86400)
        let h = Int((delta - Double(d) * 86400) / 3600)
        return h > 0 ? "\(d)d \(h)h" : "\(d)d"
    }

    /// Single source of truth for usage→color. Calm by default: a quiet
    /// neutral in the healthy band so a list of low-usage rows doesn't read
    /// as a wall of green; amber and red are reserved for genuine pressure
    /// (signal by exception, matching the menu-bar icon's philosophy).
    static let warningAt: Double = 0.75
    static let criticalAt: Double = 0.9

    static func usageColor(_ util: Double) -> Color {
        if util >= criticalAt { return Color(.systemRed) }
        if util >= warningAt { return Color(.systemOrange) }
        return Color(.secondaryLabelColor)
    }
}

/// Shared newline-joined-ID-set operations for a row's collapsed state,
/// stored under a caller-given `@AppStorage` key. Three row views each kept
/// their own copy of this same split/contains/toggle logic; the `@AppStorage`
/// key itself stays with each call site unchanged, so already-saved
/// collapsed state keeps reading back correctly.
enum CollapsedIDs {
    static func contains(_ raw: String, _ id: String) -> Bool {
        raw.split(separator: "\n").contains(Substring(id))
    }

    static func toggling(_ raw: String, _ id: String) -> String {
        var set = raw.split(separator: "\n").map(String.init)
        if let i = set.firstIndex(of: id) { set.remove(at: i) } else { set.append(id) }
        return set.joined(separator: "\n")
    }

    /// Keeps a saved expansion choice when an entry's own ID changes name (an
    /// account rename), under `defaults`'s `key`.
    static func migrate(key: String, from oldID: String, to newID: String, defaults: UserDefaults = .standard) {
        let ids = (defaults.string(forKey: key) ?? "").split(separator: "\n").map(String.init)
        guard ids.contains(oldID) else { return }
        defaults.set(ids.map { $0 == oldID ? newID : $0 }.joined(separator: "\n"), forKey: key)
    }
}

/// A menu item's label with a literal " ✓" suffix when checked. Four call
/// sites built this text the same way for a borderless Menu (no native
/// Toggle checkmark rendering there).
func labelWithCheck(_ title: String, checked: Bool) -> Text {
    checked ? Text("\(title) ✓") : Text(title)
}

/// The 9×9 rounded-corner color block shown on an account/gateway row.
/// `AccountRowView` and `GatewayRowView` built this identically, differing
/// only in where the hex string comes from.
func rowColorSwatch(_ colorHex: String?) -> some View {
    let color = colorHex.flatMap { Color(hexString: $0) } ?? Color(.systemGray)
    return RoundedRectangle(cornerRadius: 2.5)
        .fill(color)
        .overlay(
            RoundedRectangle(cornerRadius: 2.5)
                .strokeBorder(Color(.separatorColor), lineWidth: 0.5)
        )
        .frame(width: 9, height: 9)
}

/// The row-management menu's "更改颜色" submenu: "无" plus the 10 presets
/// from `MenuStyle.colorPresets`, each checked against `currentHex`.
/// `AccountRowView` and `GatewayRowView` built this identically, differing
/// only in the action that sets the new color.
@ViewBuilder
func rowColorMenu(currentHex: String?, setColor: @escaping (String?) -> Void) -> some View {
    Menu("更改颜色") {
        Button {
            setColor(nil)
        } label: {
            labelWithCheck("无", checked: currentHex == nil)
        }
        Divider()
        ForEach(MenuStyle.colorPresets, id: \.hex) { preset in
            Button {
                setColor(preset.hex)
            } label: {
                Label {
                    labelWithCheck(
                        preset.name,
                        checked: currentHex?.uppercased() == preset.hex.uppercased()
                    )
                } icon: {
                    Image(nsImage: MenuStyle.colorSwatch(hex: preset.hex) ?? NSImage())
                }
            }
        }
    }
}

/// A row's trailing ✓/⇄ marker: a checkmark for the active account/gateway,
/// an explicit switch button for every other row. `AccountRowView` and
/// `GatewayRowView` built this identically, differing only in the help text
/// and the switch action. Switching quits and relaunches Claude, so it's a
/// deliberate target rather than a click anywhere on the row.
@ViewBuilder
func rowStatusActionSlot(isActive: Bool, activeHelp: String, inactiveHelp: String, switchAction: @escaping () -> Void) -> some View {
    if isActive {
        Image(systemName: "checkmark")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 20)
            .help(activeHelp)
    } else {
        Button(action: switchAction) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightButtonStyle())
        .help(inactiveHelp)
    }
}
