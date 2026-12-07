import AppKit
import SwiftUI

/// Login item and menu bar icon style controls for the General settings page.
@MainActor
final class GeneralSettingsModel: ObservableObject {
    @Published var loginItemEnabled = LoginItemManager.isEnabled
    @Published var iconStyle = MenuBarIconStyle.current
    /// Tell the caller the icon changed, so the menu bar updates immediately.
    private let onIconChange: () -> Void

    init(onIconChange: @escaping () -> Void) {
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
                "开机启动设置失败",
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
        SettingsGroup {
            HStack {
                Text("开机启动")
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.loginItemEnabled },
                    set: { _ in model.toggleLoginItem() }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
            .settingsRow()
            Divider()
            HStack {
                Text("菜单栏图标")
                Spacer()
                Picker("", selection: Binding(
                    get: { model.iconStyle },
                    set: model.setIconStyle
                )) {
                    ForEach(MenuBarIconStyle.allCases, id: \.self) { style in
                        iconLabel(style).tag(style)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            .settingsRow()
        }
        .font(.system(size: 13))
        .settingsPageContent()
    }

    private func iconLabel(_ style: MenuBarIconStyle) -> some View {
        let name = style == .sync ? "\(style.displayName)（默认）" : style.displayName
        return HStack(spacing: 6) {
            if let image = StatusIconRenderer.makeTemplate(style: style) {
                Image(nsImage: image)
            }
            Text(name)
        }
    }
}
