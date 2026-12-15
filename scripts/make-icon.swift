// Draws Dombay's placeholder icon (a mountain at dusk) as an .iconset folder.
// Usage: swift scripts/make-icon.swift <folder.iconset>
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
func shape(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: points[0].0, y: points[0].1))
    for p in points.dropFirst() { path.line(to: NSPoint(x: p.0, y: p.1)) }
    path.close()
    return path
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(pixels) / 1024)
        transform.concat()

        let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
        tile.addClip()
        NSGradient(starting: color(0.96, 0.62, 0.38), ending: color(0.16, 0.30, 0.42))!.draw(in: tile, angle: 90)
        color(0.13, 0.40, 0.45).setFill()
        shape([(420, 100), (700, 600), (1000, 100)]).fill()
        color(0.07, 0.22, 0.29).setFill()
        shape([(60, 100), (420, 740), (800, 100)]).fill()
        color(0.97, 0.97, 0.95).setFill()
        shape([(420, 740), (330, 580), (385, 615), (425, 560), (470, 610), (514, 582)]).fill()

        NSGraphicsContext.current?.flushGraphics()
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
    }
}
