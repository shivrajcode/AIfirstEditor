// Draws assets/AppIcon.icns to match assets/icon.svg. Run: swift scripts/make-icon.swift
import AppKit

let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ p in [1, 2].map { (p, $0) } }) {
    let px = points * scale, s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Mac icons leave a margin around the tile.
    let tile = CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * 0.098, dy: s * 0.098)
    NSColor(srgbRed: 0.051, green: 0.58, blue: 0.533, alpha: 1).setFill()
    NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225).fill()
    let text = NSAttributedString(string: "A", attributes: [.font: NSFont.systemFont(ofSize: tile.width * 0.5, weight: .semibold), .foregroundColor: NSColor.white])
    let b = text.size()
    text.draw(at: CGPoint(x: tile.midX - b.width / 2, y: tile.midY - b.height / 2))
    try rep.representation(using: .png, properties: [:])!.write(to: set.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "assets/AppIcon.icns"]
try p.run(); p.waitUntilExit()
try FileManager.default.removeItem(at: set)
