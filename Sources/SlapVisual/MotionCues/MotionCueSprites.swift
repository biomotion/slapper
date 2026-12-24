// MotionCueSprites.swift — the four Motion Cues looks, drawn once per look / size / backing scale with
// CoreGraphics into premultiplied sRGB bitmaps. Our own art and colours (nothing taken from SlapMac):
//   Lava    warm molten sphere (pale-yellow core → orange → deep red rim), soft orange outer glow, a few brighter
//           blobs inside ("a little fire inside").
//   Ice     cool blue sphere with a pale highlight, frost spokes with side branches, a faint hexagon, a white rim
//           and a light halo.
//   Beacon  golden lens with a bright centre and ring, plus a soft beam pointing along +x; the overlay rotates
//           the layer to MotionCueFrame.heading.
//   Simple  flat white dot with a faint dark halo (readable on any background); the .dark variant (black dot,
//           faint light halo) is used over bright content.
// The canvas is larger than the dot to hold the glow / beam; the dot is centred on it.
import CoreGraphics
import Foundation
import SlapCore

enum MotionCueSpriteVariant: Sendable, Hashable {
    /// The look itself (Simple: white dot).
    case standard
    /// Simple over bright content: black dot.
    case dark
}

enum MotionCueSpriteArt {
    /// Canvas side ÷ dot diameter.
    static func canvasFactor(_ look: MotionCueLook) -> Double {
        switch look {
        case .lava: return 1.7
        case .ice: return 1.3
        case .beacon: return 2.6
        case .simple: return 1.24
        }
    }

    /// Largest accepted diameter (points) and backing scale; larger values are clamped.
    static let maxDiameter: Double = 256
    static let maxScale: Double = 4

    /// Pixel side of a sprite's square canvas; nil for non-finite or non-positive inputs.
    static func pixelSide(look: MotionCueLook, diameter: Double, scale: Double) -> Int? {
        guard let (d, s) = sanitized(diameter: diameter, scale: scale) else { return nil }
        return max(2, Int((d * canvasFactor(look) * s).rounded(.up)))
    }

    /// Canvas side in points (pixel side ÷ scale).
    static func canvasPoints(look: MotionCueLook, diameter: Double, scale: Double) -> Double? {
        guard let side = pixelSide(look: look, diameter: diameter, scale: scale),
              let (_, s) = sanitized(diameter: diameter, scale: scale) else { return nil }
        return Double(side) / s
    }

    static func render(look: MotionCueLook, variant: MotionCueSpriteVariant = .standard,
                       diameter: Double, scale: Double) -> CGImage? {
        guard let (d, s) = sanitized(diameter: diameter, scale: scale),
              let side = pixelSide(look: look, diameter: d, scale: s),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setShouldAntialias(true)
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(s), y: CGFloat(s))
        let canvas = CGFloat(Double(side) / s)
        let pen = Pen(ctx: ctx, space: space, center: CGPoint(x: canvas / 2, y: canvas / 2),
                      r: CGFloat(d / 2), half: canvas / 2)
        switch look {
        case .lava: drawLava(pen)
        case .ice: drawIce(pen)
        case .beacon: drawBeacon(pen)
        case .simple: drawSimple(pen, dark: variant == .dark)
        }
        return ctx.makeImage()
    }

    // MARK: Looks

    private static func drawLava(_ p: Pen) {
        p.radial(from: p.center, 0.8 * p.r, to: p.center, 0.98 * p.half,
                 [(1, 0.42, 0.08, 0.5), (1, 0.3, 0.05, 0.18), (1, 0.25, 0.05, 0)], [0, 0.45, 1])
        p.clipped(toCircle: p.r) {
            p.radial(from: p.offset(-0.28, 0.32), 0, to: p.center, p.r,
                     [(1, 0.97, 0.78, 1), (1, 0.76, 0.24, 1), (0.94, 0.36, 0.08, 1), (0.6, 0.11, 0.04, 1)],
                     [0, 0.3, 0.72, 1], fillOutside: true)
            // Brighter molten blobs.
            for (dx, dy, rr, a) in [(0.22, -0.2, 0.42, 0.42), (-0.32, -0.3, 0.3, 0.32), (0.08, 0.28, 0.26, 0.24)] {
                let c = p.offset(dx, dy)
                p.radial(from: c, 0, to: c, CGFloat(rr) * p.r, [(1, 0.9, 0.45, a), (1, 0.6, 0.15, 0)], [0, 1])
            }
        }
    }

    private static func drawIce(_ p: Pen) {
        p.radial(from: p.center, 0.85 * p.r, to: p.center, 0.98 * p.half,
                 [(0.6, 0.85, 1, 0.38), (0.5, 0.8, 1, 0)], [0, 1])
        p.clipped(toCircle: p.r) {
            p.radial(from: p.offset(-0.3, 0.36), 0, to: p.center, p.r,
                     [(0.94, 0.99, 1, 1), (0.62, 0.86, 0.99, 1), (0.24, 0.55, 0.9, 1), (0.09, 0.27, 0.66, 1)],
                     [0, 0.3, 0.75, 1], fillOutside: true)
            // Frost: six spokes with two side branches each, and a faint hexagon.
            let ctx = p.ctx
            ctx.setLineCap(.round)
            ctx.setStrokeColor(p.color(1, 1, 1, 0.5))
            ctx.setLineWidth(max(0.5, 0.07 * p.r))
            for k in 0..<6 {
                let angle = Double(k) * .pi / 3 + 0.26
                let dir = CGPoint(x: cos(angle), y: sin(angle))
                ctx.move(to: p.along(dir, 0.16))
                ctx.addLine(to: p.along(dir, 0.94))
                let fork = p.along(dir, 0.55)
                for side in [-1.0, 1.0] {
                    let b = angle + side * 0.7
                    ctx.move(to: fork)
                    ctx.addLine(to: CGPoint(x: fork.x + CGFloat(cos(b)) * 0.24 * p.r,
                                            y: fork.y + CGFloat(sin(b)) * 0.24 * p.r))
                }
            }
            ctx.strokePath()
            ctx.setStrokeColor(p.color(1, 1, 1, 0.28))
            ctx.setLineWidth(max(0.5, 0.05 * p.r))
            for k in 0...6 {
                let angle = Double(k) * .pi / 3
                let pt = p.along(CGPoint(x: cos(angle), y: sin(angle)), 0.52)
                if k == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.strokePath()
            // Specular highlight.
            let h = p.offset(-0.32, 0.42)
            p.radial(from: h, 0, to: h, 0.3 * p.r, [(1, 1, 1, 0.75), (1, 1, 1, 0)], [0, 1])
        }
        p.ctx.setStrokeColor(p.color(1, 1, 1, 0.45))
        p.ctx.setLineWidth(max(0.5, 0.06 * p.r))
        p.ctx.strokeEllipse(in: p.circle(0.96 * p.r))
    }

    private static func drawBeacon(_ p: Pen) {
        // Beam towards +x: a widening wedge with alpha fading along it.
        let ctx = p.ctx
        let start = p.center.x + 0.35 * p.r, end = p.center.x + 2.5 * p.r
        ctx.saveGState()
        ctx.move(to: CGPoint(x: start, y: p.center.y + 0.42 * p.r))
        ctx.addLine(to: CGPoint(x: end, y: p.center.y + 0.95 * p.r))
        ctx.addLine(to: CGPoint(x: end, y: p.center.y - 0.95 * p.r))
        ctx.addLine(to: CGPoint(x: start, y: p.center.y - 0.42 * p.r))
        ctx.closePath()
        ctx.clip()
        if let g = p.gradient([(1, 0.87, 0.48, 0.6), (1, 0.82, 0.4, 0.22), (1, 0.8, 0.35, 0)], [0, 0.5, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: start, y: p.center.y), end: CGPoint(x: end, y: p.center.y),
                                   options: [])
        }
        ctx.restoreGState()
        p.radial(from: p.center, 0.7 * p.r, to: p.center, 1.45 * p.r, [(1, 0.82, 0.32, 0.45), (1, 0.8, 0.3, 0)], [0, 1])
        p.clipped(toCircle: p.r) {
            p.radial(from: p.offset(-0.2, 0.25), 0, to: p.center, p.r,
                     [(1, 1, 0.94, 1), (1, 0.9, 0.5, 1), (0.93, 0.66, 0.16, 1), (0.66, 0.42, 0.08, 1)],
                     [0, 0.35, 0.78, 1], fillOutside: true)
        }
        ctx.setStrokeColor(p.color(1, 0.97, 0.8, 0.85))
        ctx.setLineWidth(max(0.5, 0.1 * p.r))
        ctx.strokeEllipse(in: p.circle(0.9 * p.r))
    }

    private static func drawSimple(_ p: Pen, dark: Bool) {
        let halo: Double = dark ? 1 : 0
        let dot: Double = dark ? 0 : 1
        p.radial(from: p.center, 0.98 * p.r, to: p.center, 1.2 * p.r,
                 [(halo, halo, halo, 0.3), (halo, halo, halo, 0)], [0, 1])
        p.ctx.setFillColor(p.color(dot, dot, dot, 1))
        p.ctx.fillEllipse(in: p.circle(p.r))
    }

    // MARK: Drawing helpers

    private static func sanitized(diameter: Double, scale: Double) -> (Double, Double)? {
        guard diameter.isFinite, scale.isFinite, diameter > 0, scale > 0 else { return nil }
        return (min(diameter, maxDiameter), min(scale, maxScale))
    }

    typealias RGBA = (Double, Double, Double, Double)

    /// A context plus the sprite's centre, dot radius and canvas half-side (points).
    struct Pen {
        let ctx: CGContext
        let space: CGColorSpace
        let center: CGPoint
        let r: CGFloat
        let half: CGFloat

        func color(_ red: Double, _ green: Double, _ blue: Double, _ alpha: Double) -> CGColor {
            CGColor(colorSpace: space, components: [CGFloat(red), CGFloat(green), CGFloat(blue), CGFloat(alpha)])
                ?? CGColor(gray: 1, alpha: CGFloat(alpha))
        }

        func gradient(_ colors: [RGBA], _ locations: [CGFloat]) -> CGGradient? {
            CGGradient(colorsSpace: space, colors: colors.map { color($0.0, $0.1, $0.2, $0.3) } as CFArray,
                       locations: locations)
        }

        /// Point at (dx, dy) dot radii from the centre.
        func offset(_ dx: Double, _ dy: Double) -> CGPoint {
            CGPoint(x: center.x + CGFloat(dx) * r, y: center.y + CGFloat(dy) * r)
        }

        func along(_ dir: CGPoint, _ radii: Double) -> CGPoint {
            CGPoint(x: center.x + dir.x * CGFloat(radii) * r, y: center.y + dir.y * CGFloat(radii) * r)
        }

        func circle(_ radius: CGFloat) -> CGRect {
            CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        }

        func radial(from c0: CGPoint, _ r0: CGFloat, to c1: CGPoint, _ r1: CGFloat, _ colors: [RGBA],
                    _ locations: [CGFloat], fillOutside: Bool = false) {
            guard let g = gradient(colors, locations) else { return }
            ctx.drawRadialGradient(g, startCenter: c0, startRadius: r0, endCenter: c1, endRadius: r1,
                                   options: fillOutside ? [.drawsAfterEndLocation] : [])
        }

        func clipped(toCircle radius: CGFloat, _ body: () -> Void) {
            ctx.saveGState()
            ctx.addEllipse(in: circle(radius))
            ctx.clip()
            body()
            ctx.restoreGState()
        }
    }
}
