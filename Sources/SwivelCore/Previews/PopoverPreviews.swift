#if DEBUG
import SwiftUI

@MainActor
func popoverPreview(_ page: String) -> some View {
    let data = PreviewData.sample
    let defaults = UserDefaults(suiteName: "SwivelPreview.\(page)")!
    defaults.setVolatileDomain(["selectedQuotaPage": page], forName: UserDefaults.argumentDomain)
    return PopoverRootView(model: data.model, cpaStore: data.store, localStore: data.local, actions: UIActions())
        .defaultAppStorage(defaults)
        .previewCanvas()
}

@available(macOS 14, *)
#Preview("菜单栏 · Claude · 浅色") {
    PreviewScene.popoverClaude.view(.light)
}

@available(macOS 14, *)
#Preview("菜单栏 · Claude · 深色") {
    PreviewScene.popoverClaude.view(.dark)
}

@available(macOS 14, *)
#Preview("菜单栏 · CLI · 浅色") {
    PreviewScene.popoverCLI.view(.light)
}

@available(macOS 14, *)
#Preview("菜单栏 · CLI · 深色") {
    PreviewScene.popoverCLI.view(.dark)
}

@available(macOS 14, *)
#Preview("菜单栏 · CPA · 浅色") {
    PreviewScene.popoverCPA.view(.light)
}

@available(macOS 14, *)
#Preview("菜单栏 · CPA · 深色") {
    PreviewScene.popoverCPA.view(.dark)
}

@available(macOS 14, *)
#Preview("菜单栏 · API · 浅色") {
    PreviewScene.popoverAPI.view(.light)
}

@available(macOS 14, *)
#Preview("菜单栏 · API · 深色") {
    PreviewScene.popoverAPI.view(.dark)
}
#endif
