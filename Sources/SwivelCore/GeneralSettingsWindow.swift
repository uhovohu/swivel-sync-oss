import AppKit
import SwiftUI

/// Swivel Sync: the "通用设置" window — login item and menu bar icon style.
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

    /// Flip the login item state; restores the toggle to the real state and
    /// alerts on failure, same message as the old gear-menu handler.
    func toggleLoginItem() {
        let (enabled, err) = LoginItemManager.toggle()
        loginItemEnabled = enabled
        if let err = err {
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

private struct GeneralSettingsView: View {
    @ObservedObject var model: GeneralSettingsModel

    var body: some View {
        // A plain VStack, like 同步设置: a grouped Form scrolls and so has
        // no natural height, which leaves the hosted window empty.
        VStack(alignment: .leading, spacing: 14) {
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
            Divider()
            HStack {
                Text("菜单栏图标")
                Spacer()
                Picker("", selection: Binding(
                    get: { model.iconStyle },
                    set: { model.setIconStyle($0) }
                )) {
                    ForEach(MenuBarIconStyle.allCases, id: \.self) { style in
                        iconLabel(style).tag(style)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(18)
        .frame(width: 360)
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

/// Owns the single settings window.
@MainActor
final class GeneralSettingsWindow {
    private let managed = ManagedWindow()
    private var model: GeneralSettingsModel?

    func show(onIconChange: @escaping () -> Void) {
        if let model {
            model.reload()
        } else {
            model = GeneralSettingsModel(onIconChange: onIconChange)
        }
        let model = model!
        managed.show(title: "通用设置") { GeneralSettingsView(model: model) }
    }
}
