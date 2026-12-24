// LidPreviewSnapshot.swift — the static "desktop" the Lid Effects settings preview folds (phase C, C-lid-effects).
// Our own drawing in plain CoreGraphics (dusk gradient wallpaper, menu bar, two windows with text lines, a dock):
// no capture and no permission, and enough fine detail (text lines, a checker tile) that the blur reads clearly.
// Also the synthetic frame of LidEffectsOverlay.dryRun().
import CoreGraphics
import Foundation

enum LidPreviewSnapshot {
    /// sRGB, premultiplied RGBA8, `width`×`height` pixels (each clamped to 8...4096).
    static func make(width: Int, height: Int) -> CGImage? {
        let w = min(max(width, 8), 4096), h = min(max(height, 8), 4096)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let W = CGFloat(w), H = CGFloat(h)
        let u = min(W, H)                                   // unit for sizes that should not stretch
        func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
        /// Rect from the top-left in fractions of the size (CoreGraphics is y-up).
        func rect(_ x: CGFloat, _ yTop: CGFloat, _ rw: CGFloat, _ rh: CGFloat) -> CGRect {
            CGRect(x: x * W, y: H - (yTop + rh) * H, width: rw * W, height: rh * H)
        }
        func fill(_ r: CGRect, _ color: CGColor, radius: CGFloat = 0) {
            ctx.setFillColor(color)
            if radius > 0 {
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            } else {
                ctx.fill(r)
            }
        }

        // Wallpaper: indigo night at the top to a warm horizon, two soft glows, layered hills.
        if let sky = CGGradient(colorsSpace: space,
                                colors: [rgb(0.09, 0.11, 0.30), rgb(0.40, 0.24, 0.55), rgb(0.97, 0.60, 0.44)] as CFArray,
                                locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(sky, start: CGPoint(x: 0, y: H), end: CGPoint(x: W * 0.2, y: 0),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        for (cx, cy, r, color) in [(0.78, 0.30, 0.30, rgb(1, 0.80, 0.55, 0.55)), (0.18, 0.72, 0.22, rgb(0.55, 0.65, 1, 0.35))] {
            if let glow = CGGradient(colorsSpace: space, colors: [color, rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1]) {
                let c = CGPoint(x: cx * W, y: H - cy * H)
                ctx.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: r * max(W, H),
                                       options: [])
            }
        }
        for (i, base) in [0.78, 0.86].enumerated() {
            let path = CGMutablePath()
            path.move(to: CGPoint(x: 0, y: 0))
            let steps = 24
            for s in 0...steps {
                let x = CGFloat(s) / CGFloat(steps)
                let y = base + 0.035 * sin(Double(x) * .pi * (2.2 + Double(i))) + 0.015 * sin(Double(x) * 17)
                path.addLine(to: CGPoint(x: x * W, y: H - CGFloat(y) * H))
            }
            path.addLine(to: CGPoint(x: W, y: 0))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.setFillColor(i == 0 ? rgb(0.30, 0.16, 0.36, 0.55) : rgb(0.18, 0.09, 0.24, 0.75))
            ctx.fillPath()
        }

        // Menu bar with menu titles and status items.
        fill(rect(0, 0, 1, 0.034), rgb(1, 1, 1, 0.26))
        var x: CGFloat = 0.018
        for width in [0.018, 0.040, 0.030, 0.034, 0.026] as [CGFloat] {
            fill(rect(x, 0.011, width, 0.012), rgb(1, 1, 1, 0.85), radius: u * 0.003)
            x += width + 0.016
        }
        for i in 0..<4 {
            fill(rect(0.86 + CGFloat(i) * 0.03, 0.010, 0.016, 0.014), rgb(1, 1, 1, 0.85), radius: u * 0.003)
        }

        // Back window (dark) and front window (light) with traffic lights, text lines and a checker tile.
        func window(_ r: CGRect, body: CGColor, bar: CGColor, line: CGColor) {
            let radius = u * 0.018
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -u * 0.01), blur: u * 0.04, color: rgb(0, 0, 0, 0.35))
            fill(r, body, radius: radius)
            ctx.restoreGState()
            let barHeight = r.height * 0.11
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
            fill(CGRect(x: r.minX, y: r.maxY - barHeight, width: r.width, height: barHeight), bar)
            ctx.restoreGState()
            let dot = barHeight * 0.42
            for (i, color) in [rgb(0.99, 0.37, 0.34), rgb(0.99, 0.74, 0.18), rgb(0.16, 0.79, 0.25)].enumerated() {
                ctx.setFillColor(color)
                ctx.fillEllipse(in: CGRect(x: r.minX + barHeight * (0.45 + 0.62 * CGFloat(i)),
                                           y: r.maxY - barHeight / 2 - dot / 2, width: dot, height: dot))
            }
            // Text lines: thin bars with ragged right edges.
            let left = r.minX + r.width * 0.07
            var y = r.maxY - barHeight - r.height * 0.09
            var k = 0
            while y > r.minY + r.height * 0.36 {
                let lw = r.width * (0.52 + 0.30 * CGFloat((k * 37) % 11) / 10)
                fill(CGRect(x: left, y: y, width: lw, height: max(1, r.height * 0.022)), line,
                     radius: r.height * 0.011)
                y -= r.height * 0.055
                k += 1
            }
            // A checker tile ("photo") at the bottom.
            let tile = CGRect(x: left, y: r.minY + r.height * 0.07, width: r.width * 0.38, height: r.height * 0.24)
            let cells = 12
            let cw = tile.width / CGFloat(cells), ch = tile.height / CGFloat(cells / 2)
            for cx in 0..<cells {
                for cy in 0..<(cells / 2) where (cx + cy) % 2 == 0 {
                    fill(CGRect(x: tile.minX + CGFloat(cx) * cw, y: tile.minY + CGFloat(cy) * ch, width: cw, height: ch),
                         line)
                }
            }
        }
        window(rect(0.07, 0.17, 0.48, 0.46), body: rgb(0.14, 0.15, 0.21, 0.96), bar: rgb(0.22, 0.23, 0.30),
               line: rgb(0.70, 0.74, 0.86, 0.85))
        window(rect(0.39, 0.27, 0.52, 0.50), body: rgb(0.98, 0.98, 0.99), bar: rgb(0.90, 0.90, 0.92),
               line: rgb(0.36, 0.38, 0.46))

        // Dock.
        let dock = rect(0.27, 0.885, 0.46, 0.085)
        fill(dock, rgb(1, 1, 1, 0.28), radius: dock.height * 0.32)
        let icons = [rgb(0.20, 0.55, 0.98), rgb(0.98, 0.42, 0.30), rgb(0.30, 0.80, 0.45), rgb(0.98, 0.78, 0.25),
                     rgb(0.62, 0.40, 0.95), rgb(0.95, 0.35, 0.62), rgb(0.35, 0.82, 0.86)]
        let side = dock.height * 0.72
        let gap = (dock.width - side * CGFloat(icons.count)) / CGFloat(icons.count + 1)
        for (i, color) in icons.enumerated() {
            fill(CGRect(x: dock.minX + gap + CGFloat(i) * (side + gap), y: dock.minY + (dock.height - side) / 2,
                        width: side, height: side), color, radius: side * 0.24)
        }
        return ctx.makeImage()
    }
}
