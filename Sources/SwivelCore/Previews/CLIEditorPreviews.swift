#if DEBUG
import SwiftUI

@MainActor
func cliEditorPreview() -> some View {
    LocalAccountEditor(store: PreviewData.sample.local, name: "work").previewCanvas()
}

@MainActor
func cliAddPreview(expanded: Bool) -> some View {
    let adder = AgyAccountAdder()
    if expanded { adder.previewLogin(at: URL(string: "https://accounts.example.com/o/oauth2/auth?client_id=1234567890-abcdefg.apps.example.com&redirect_uri=http%3A%2F%2Flocalhost%3A51121%2Fcallback&response_type=code&scope=openid%20email%20profile&state=a1b2c3d4e5")!) }
    else { adder.phase = .starting }
    return AddAccountSheet(adder: adder, retry: {}, cancel: {}).previewCanvas()
}

@available(macOS 14, *)
#Preview("CLI 添加账号 · 深色") {
    PreviewScene.cliAdd.view(.dark)
}

@available(macOS 14, *)
#Preview("CLI 编辑 · 普通 · 浅色") {
    PreviewScene.cliEdit.view(.light)
}

@available(macOS 14, *)
#Preview("CLI 编辑 · 普通 · 深色") {
    PreviewScene.cliEdit.view(.dark)
}

#endif
