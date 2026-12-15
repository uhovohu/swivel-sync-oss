#if DEBUG
import SwiftUI

@MainActor
func accountPreview() -> some View {
    let groups = SourceAccountsSection(store: PreviewData.sample.store, isCPA: true).sourceGroups
    return AccountPickerControl(groups: groups).accountEditor.previewCanvas()
}

@available(macOS 14, *)
#Preview("显示与查询 · CPA 分组与尚未查询 · 浅色") {
    PreviewScene.accounts.view(.light)
}

@available(macOS 14, *)
#Preview("显示与查询 · CPA 分组与尚未查询 · 深色") {
    PreviewScene.accounts.view(.dark)
}

@available(macOS 14, *)
#Preview("同步账号 · 浅色") {
    PreviewScene.syncAccounts.view(.light)
}

@available(macOS 14, *)
#Preview("同步账号 · 深色") {
    PreviewScene.syncAccounts.view(.dark)
}
#endif
