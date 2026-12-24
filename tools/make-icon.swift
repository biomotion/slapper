// make-icon.swift — draws Slapper's app icon into an .iconset folder, entirely off-screen (NSBitmapImageRep +
// NSGraphicsContext; no window, no NSApplication). `make icon` compiles and runs it, then turns the folder into
// Resources/AppIcon.icns with iconutil. Only needed when the icon changes; the .icns is committed.
//
//     swiftc tools/make-icon.swift -o .build/make-icon && .build/make-icon .build/AppIcon.iconset
//
// Design: a macOS-style rounded square (continuous corners, 824/1024 of the canvas, as Apple's icon grid) with a
// warm orange-to-red gradient, a soft top highlight and an own drawing: an open laptop seen from the side, with a
// comic-style impact burst on the back of its lid. (No SF Symbols here: Apple does not allow them in app icons.)
import AppKit
import Foundation

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write("usage: make-icon <output .iconset folder>\n".data(using: .utf8)!)
    exit(2)
}
let out = URL(fileURLWithPath: args[1], isDirectory: true)
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

/// The laptop in 1024-unit canvas coordinates: base and lid as one rounded stroke that bends at the hinge.
func laptop(unit u: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 200 * u, y: 336 * u))
    path.line(to: NSPoint(x: 524 * u, y: 336 * u))
    path.line(to: NSPoint(x: 616 * u, y: 716 * u))
    path.lineWidth = 74 * u
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    return path
}

/// The impact burst: an uneven star whose left point touches the back of the lid.
func burst(unit u: CGFloat) -> NSBezierPath {
    let center = NSPoint(x: 754 * u, y: 548 * u)
    let outer: [CGFloat] = [126, 104, 134, 106, 128, 102, 136, 108, 126]
    let path = NSBezierPath()
    for i in 0..<(outer.count * 2) {
        let angle = CGFloat.pi * (1 + CGFloat(i) / CGFloat(outer.count)) + 0.06
        let radius = (i % 2 == 0 ? outer[i / 2] : 64) * u
        let point = NSPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
        if i == 0 { path.move(to: point) } else { path.line(to: point) }
    }
    path.close()
    path.lineJoinStyle = .round
    path.lineWidth = 14 * u
    return path
}

func render(pixels: Int) throws -> Data {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "make-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "no bitmap context"])
    }
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    defer { NSGraphicsContext.restoreGraphicsState() }

    let s = CGFloat(pixels)
    let unit = s / 1024
    let tile = NSRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    let radius = 185 * unit
    let shape = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

    // Drop shadow under the tile (skipped at tiny sizes, where it only blurs the edge).
    if pixels >= 64 {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 18 * unit
        shadow.shadowOffset = NSSize(width: 0, height: -8 * unit)
        shadow.set()
        NSColor(calibratedRed: 0.93, green: 0.36, blue: 0.20, alpha: 1).setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    // Warm gradient, light at the top.
    let gradient = NSGradient(colors: [NSColor(calibratedRed: 1.00, green: 0.69, blue: 0.28, alpha: 1),
                                       NSColor(calibratedRed: 0.98, green: 0.44, blue: 0.22, alpha: 1),
                                       NSColor(calibratedRed: 0.86, green: 0.22, blue: 0.24, alpha: 1)],
                              atLocations: [0, 0.55, 1], colorSpace: .deviceRGB)
    gradient?.draw(in: shape, angle: -90)

    // Soft highlight on the upper half.
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    let gloss = NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])
    gloss?.draw(in: NSRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // The laptop and the burst.
    NSGraphicsContext.saveGraphicsState()
    if pixels >= 64 {
        let glyphShadow = NSShadow()
        glyphShadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        glyphShadow.shadowBlurRadius = 10 * unit
        glyphShadow.shadowOffset = NSSize(width: 0, height: -5 * unit)
        glyphShadow.set()
    }
    NSColor.white.setStroke()
    laptop(unit: unit).stroke()
    NSGraphicsContext.restoreGraphicsState()
    let star = burst(unit: unit)
    NSColor(calibratedRed: 1.00, green: 0.95, blue: 0.62, alpha: 1).set()
    star.fill()
    star.stroke()
    ctx.flushGraphics()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make-icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    return png
}

// iconutil's names: icon_<pt>x<pt>[@2x].png for 16, 32, 128, 256, 512 pt.
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
        try render(pixels: points * scale).write(to: out.appendingPathComponent(name))
    }
}
print("wrote \(out.path)")
