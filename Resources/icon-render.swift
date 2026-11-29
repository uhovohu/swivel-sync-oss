import AppKit

// Swivel app icon: the square artwork in Resources/AppIcon-source.png, clipped
// to the macOS rounded tile with the standard margin, at every iconset size.
// Run from the repository root, then: iconutil -c icns Swivel.iconset -o Resources/Swivel.icns
let source = NSImage(contentsOfFile: "Resources/AppIcon-source.png")!

func render(_ size: CGFloat) -> Data {
    let px = Int(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high

    // macOS icon grid: the tile occupies ~80% of the canvas, leaving margin
    // for the system's shadow treatment.
    let inset = size * 0.0977
    let tile = NSRect(x: inset, y: inset, width: size - 2*inset, height: size - 2*inset)
    let radius = tile.width * 0.2237
    NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius).addClip()
    source.draw(in: tile)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(String, CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
let dir = "Swivel.iconset"
try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for (name, s) in sizes {
    try! render(s).write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
}
print("rendered \(sizes.count) sizes")
