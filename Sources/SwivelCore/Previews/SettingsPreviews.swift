#if DEBUG
import SwiftUI

@MainActor
func settingsPreview(_ page: SettingsPage, empty: Bool = false, selection: String? = nil) -> some View {
    let data = PreviewData.sample
    return page.pageView {
        switch page {
        case .general:
            GeneralSettingsView(model: GeneralSettingsModel(loginItemEnabled: true, iconStyle: .sync, onIconChange: {}))
        case .claude:
            SyncSettingsView(model: data.sync, accountsModel: data.model)
            GatewaySettingsView(model: empty ? data.emptyGateways : data.gateways)
                .padding(.top, 8)
        case .cli:
            LocalSettingsView(store: empty ? data.emptyLocal : data.local, initialSelection: selection)
        case .cpa:
            CPASettingsView(model: data.cpa, store: data.store, initialSelection: selection)
            QuickSettingsView(model: data.cpa, store: data.store)
                .padding(.top, 4)
        case .api:
            CPASettingsView(model: data.api, store: data.store, initialSelection: selection)
        }
    }
    .previewCanvas()
}

/// Every settings page at once, laid out like a contact sheet.
@MainActor
func settingsOverview() -> some View {
    LazyVGrid(columns: Array(repeating: GridItem(.fixed(SettingsLayout.windowWidth), spacing: 24, alignment: .top), count: 3),
              alignment: .leading, spacing: 24) {
        ForEach(SettingsPage.allCases, id: \.self) { page in
            VStack(alignment: .leading, spacing: 6) {
                Text(page.title).font(.headline)
                settingsPreview(page)
                    .overlay {
                        Rectangle()
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    }
            }
        }
    }
    .padding(24)
}

@available(macOS 14, *)
#Preview("设置 · 全部 · 深色") {
    PreviewScene.settingsAll.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · 全部 · 浅色") {
    PreviewScene.settingsAll.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · 通用 · 浅色") {
    PreviewScene.settingsGeneral.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · 通用 · 深色") {
    PreviewScene.settingsGeneral.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · Claude · 浅色") {
    PreviewScene.settingsClaude.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · Claude · 深色") {
    PreviewScene.settingsClaude.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · CLI · 浅色") {
    PreviewScene.settingsCLI.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · CLI · 深色") {
    PreviewScene.settingsCLI.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · CLI · 空列表") {
    PreviewScene.settingsCLIEmpty.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · Gateway · 空列表") {
    PreviewScene.settingsGatewayEmpty.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · CLI · 选中账号") {
    PreviewScene.settingsCLISelected.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · CPA · 浅色") {
    PreviewScene.settingsCPA.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · CPA · 深色") {
    PreviewScene.settingsCPA.view(.dark)
}

@available(macOS 14, *)
#Preview("设置 · API · 浅色") {
    PreviewScene.settingsAPI.view(.light)
}

@available(macOS 14, *)
#Preview("设置 · API · 深色") {
    PreviewScene.settingsAPI.view(.dark)
}
#endif
