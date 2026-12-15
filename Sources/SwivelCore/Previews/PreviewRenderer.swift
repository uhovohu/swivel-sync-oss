#if DEBUG
import SwiftUI

@MainActor
enum PreviewRenderer {
    static func run(_ arguments: [String]) -> Int32 {
        guard let directory = arguments.first else {
            fputs("用法：Swivel --render-previews <输出目录> [场景名...]\n", stderr)
            return 2
        }
        let names = Set(arguments.dropFirst())
        let scenes = PreviewScene.allCases.filter { names.isEmpty || names.contains($0.rawValue) }
        let unknown = names.subtracting(scenes.map(\.rawValue))
        guard unknown.isEmpty else {
            fputs("未知场景：\(unknown.sorted().joined(separator: ", "))\n可用场景：\(PreviewScene.allCases.map(\.rawValue).joined(separator: " "))\n", stderr)
            return 2
        }

        let output = URL(fileURLWithPath: directory, isDirectory: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            var paths = [String]()
            for scene in scenes {
                for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
                    let url = output.appendingPathComponent("\(scene.rawValue)-\(suffix).png")
                    try autoreleasepool {
                        try render(scene, scheme: scheme).write(to: url, options: .atomic)
                    }
                    paths.append(url.path)
                }
            }
            print(paths.joined(separator: "\n"))
            return 0
        } catch {
            fputs("预览出图失败：\(error)\n", stderr)
            return 1
        }
    }

    private static func render(_ scene: PreviewScene, scheme: ColorScheme) throws -> Data {
        if let alert = scene.alert {
            alert.window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            alert.layout()
            guard let content = alert.window.contentView else { throw CocoaError(.fileWriteUnknown) }
            content.layoutSubtreeIfNeeded()
            return try snapshot(content)
        }
        let host = NSHostingView(rootView: scene.view(scheme))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(host.fittingSize.roundedUp)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        return try snapshot(host)
    }

    private static func snapshot(_ host: NSView) throws -> Data {
        let size = host.bounds.size
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                                           pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw CocoaError(.fileWriteUnknown) }
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return png
    }
}

private extension NSSize {
    var roundedUp: NSSize { NSSize(width: ceil(width), height: ceil(height)) }
}
#endif
