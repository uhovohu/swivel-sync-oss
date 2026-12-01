import SwiftUI

/// Formatting and colors shared by quota rows.
enum UsageFormatting {
    static func shortResetDelta(to reset: Date) -> String {
        let delta = reset.timeIntervalSinceNow
        if delta <= 0 { return "due" }
        if delta < 60 { return "<1m" }
        if delta < 3600 { return "\(Int(delta / 60))m" }
        if delta < 86400 {
            let h = Int(delta / 3600)
            let m = Int(delta / 60) % 60
            return m > 0 ? "\(h)h \(m)m" : "\(h)h"
        }
        let d = Int(delta / 86400)
        let h = Int(delta / 3600) % 24
        return h > 0 ? "\(d)d \(h)h" : "\(d)d"
    }

    static let warningAt: Double = 0.75
    static let criticalAt: Double = 0.9

    static func usageColor(_ util: Double) -> Color {
        if util >= criticalAt { return Color(.systemRed) }
        if util >= warningAt { return Color(.systemOrange) }
        return Color(.secondaryLabelColor)
    }
}

/// Collapsed row IDs are stored in order, separated by newlines.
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

func labelWithCheck(_ title: String, checked: Bool) -> Text {
    checked ? Text("\(title) ✓") : Text(title)
}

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
