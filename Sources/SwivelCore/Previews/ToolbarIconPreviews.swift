#if DEBUG
import AppKit
import SwiftUI

@MainActor
func toolbarIconsPreview() -> some View {
    HStack(spacing: 12) {
        ForEach(SettingsPage.allCases, id: \.self) { page in
            VStack(spacing: 0) {
                if let image = page.image { Image(nsImage: image) }
                Text(page.title).font(.system(size: 11))
            }
            .frame(width: 76)
            .foregroundStyle(page == .general ? Color.accentColor : .secondary)
        }
    }
    .padding()
    .previewCanvas()
}

@available(macOS 14, *)
#Preview("工具栏图标 · 浅色") {
    PreviewScene.toolbarIcons.view(.light)
}

@available(macOS 14, *)
#Preview("工具栏图标 · 深色") {
    PreviewScene.toolbarIcons.view(.dark)
}
#endif
