import AppKit
import SwiftUI

/// Login item and menu bar icon style controls for the General settings page.
@MainActor
final class GeneralSettingsModel: ObservableObject {
    @Published var loginItemEnabled: Bool
    @Published var iconStyle: MenuBarIconStyle
    /// Tell the caller the icon changed, so the menu bar updates immediately.
    private let onIconChange: () -> Void

    init(loginItemEnabled: Bool = LoginItemManager.isEnabled, iconStyle: MenuBarIconStyle = .current,
         onIconChange: @escaping () -> Void) {
        self.loginItemEnabled = loginItemEnabled
        self.iconStyle = iconStyle
        self.onIconChange = onIconChange
    }

    func reload() {
        loginItemEnabled = LoginItemManager.isEnabled
        iconStyle = MenuBarIconStyle.current
    }

    func toggleLoginItem() {
        let (enabled, err) = LoginItemManager.toggle()
        loginItemEnabled = enabled
        if let err {
            Dialogs.alert(
                "登录时启动设置失败",
                style: .warning,
                detail: "\(err.localizedDescription)\n\n如果 Swivel Sync 不是从「应用程序」文件夹运行的，会设置失败。"
            )
        }
    }

    func setIconStyle(_ style: MenuBarIconStyle) {
        guard style != iconStyle else { return }
        iconStyle = style
        MenuBarIconStyle.current = style
        onIconChange()
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var model: GeneralSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayout.rowSpacing) {
            Form {
                LabeledContent("") {
                    Toggle("登录时启动", isOn: Binding(
                        get: { model.loginItemEnabled },
                        set: { _ in model.toggleLoginItem() }
                    ))
                    .toggleStyle(.checkbox)
                }
                LabeledContent("菜单栏图标：") {
                    MenuBarIconPicker(selection: Binding(
                        get: { model.iconStyle },
                        set: model.setIconStyle
                    ))
                    .fixedSize()
                }
            }
            .formStyle(.columns)
            .fixedSize()
            .frame(maxWidth: .infinity)
            HStack {
                Spacer()
                SettingsPageHelpButton()
            }
            .padding(.top, 8)
        }
    }
}

/// Native popup button showing each menu-bar icon alongside its display name
/// both when collapsed and in the open menu (matching Mail's General settings).
private struct MenuBarIconPicker: NSViewRepresentable {
    @Binding var selection: MenuBarIconStyle

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.changed(_:))
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        for style in MenuBarIconStyle.allCases {
            let item = NSMenuItem(title: style.displayName, action: nil, keyEquivalent: "")
            item.image = StatusIconRenderer.makeMenuIcon(style: style)
            button.menu?.addItem(item)
        }
        select(selection, in: button)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        select(selection, in: button)
    }

    private func select(_ style: MenuBarIconStyle, in button: NSPopUpButton) {
        guard let index = MenuBarIconStyle.allCases.firstIndex(of: style),
              button.indexOfSelectedItem != index else { return }
        button.selectItem(at: index)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<MenuBarIconStyle>

        init(selection: Binding<MenuBarIconStyle>) {
            self.selection = selection
        }

        @objc func changed(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard MenuBarIconStyle.allCases.indices.contains(index) else { return }
            selection.wrappedValue = MenuBarIconStyle.allCases[index]
        }
    }
}
