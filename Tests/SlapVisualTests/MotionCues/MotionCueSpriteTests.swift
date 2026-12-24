// MotionCueSpriteTests.swift — the four Motion Cues looks rendered offscreen into bitmaps: canvas size per look
// and scale, alpha (opaque dot, transparent corners, glow / beam only where drawn), colours, determinism.
import AppKit
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

/// RGBA8 premultiplied pixels of an image (row 0 = top), read back through our own bitmap context.
private struct MCPixels {
    let width: Int, height: Int
    let bytes: [UInt8]

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w
        height = h
        bytes = data
    }

    /// (r, g, b, a) 0...1, premultiplied, at pixel (x, y) from the top-left.
    func rgba(_ x: Int, _ y: Int) -> (Double, Double, Double, Double) {
        let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
        return (Double(bytes[i]) / 255, Double(bytes[i + 1]) / 255, Double(bytes[i + 2]) / 255, Double(bytes[i + 3]) / 255)
    }

    /// Alpha at an offset from the centre, in dot radii (+x right, +y up).
    func alpha(radii dx: Double, _ dy: Double, r: Double) -> Double {
        let cx = Double(width) / 2, cy = Double(height) / 2
        return rgba(Int((cx + dx * r).rounded(.down)), Int((cy - dy * r).rounded(.down))).3
    }

    func center() -> (Double, Double, Double, Double) { rgba(width / 2, height / 2) }
}

private struct MCSpriteError: Error {}

/// Renders a sprite and reads it back.
private func mcPixels(_ look: MotionCueLook, _ variant: MotionCueSpriteVariant = .standard, diameter: Double = 42,
                      scale: Double = 2) throws -> MCPixels {
    guard let image = MotionCueSpriteArt.render(look: look, variant: variant, diameter: diameter, scale: scale),
          let px = MCPixels(image) else { throw MCSpriteError() }
    return px
}

@MainActor
@Suite("Motion Cues sprites")
struct MotionCueSpriteTests {
    @Test("square canvas = ⌈diameter × canvasFactor × scale⌉ for every look, size and scale")
    func sizes() throws {
        for look in MotionCueLook.allCases {
            for d in [6.0, 20, 42, 64] {
                for s in [1.0, 2.0, 3.0] {
                    let image = try #require(MotionCuesOverlay.sprite(for: look, diameter: d, scale: s))
                    let expected = Int((d * MotionCueSpriteArt.canvasFactor(look) * s).rounded(.up))
                    #expect(image.width == expected && image.height == expected, "\(look) d=\(d) s=\(s)")
                    #expect(MotionCueSpriteArt.pixelSide(look: look, diameter: d, scale: s) == expected)
                    #expect(image.alphaInfo == .premultipliedLast)
                }
            }
        }
        #expect(MotionCueSpriteArt.canvasFactor(.beacon) > MotionCueSpriteArt.canvasFactor(.lava))   // room for the beam
        #expect(MotionCueSpriteArt.canvasFactor(.simple) < MotionCueSpriteArt.canvasFactor(.ice))
    }

    @Test("invalid sizes give nil; huge ones are clamped")
    func invalid() {
        for (d, s) in [(0.0, 2.0), (-4, 2), (42, 0), (.nan, 2), (42, .infinity), (.infinity, 1)] {
            #expect(MotionCuesOverlay.sprite(for: .lava, diameter: d, scale: s) == nil)
            #expect(MotionCueSpriteArt.pixelSide(look: .lava, diameter: d, scale: s) == nil)
        }
        let big = MotionCuesOverlay.sprite(for: .ice, diameter: 10_000, scale: 50)
        #expect(big?.width == Int((256 * 1.3 * 4).rounded(.up)))
        #expect(MotionCueSpriteArt.canvasPoints(look: .beacon, diameter: 42, scale: 2) == Double(Int((42 * 2.6 * 2).rounded(.up))) / 2)
    }

    @Test("alpha: opaque dot, transparent corners, nothing beyond each look's glow")
    func alpha() throws {
        let d = 42.0, s = 2.0
        let r = d / 2 * s
        for look in MotionCueLook.allCases {
            let px = try mcPixels(look, diameter: d, scale: s)
            #expect(px.center().3 > 0.99, "\(look) centre")
            #expect(px.alpha(radii: 0.7, 0, r: r) > 0.99, "\(look) inside the dot")
            for (x, y) in [(0, 0), (px.width - 1, 0), (0, px.height - 1), (px.width - 1, px.height - 1)] {
                #expect(px.rgba(x, y).3 < 0.01, "\(look) corner")
            }
        }
        let lava = try mcPixels(.lava, diameter: d, scale: s)
        let glow = lava.alpha(radii: 1.25, 0, r: r)
        #expect(glow > 0.02 && glow < 0.6)                                  // soft outer glow
        #expect(lava.alpha(radii: 1.25, 0, r: r) > lava.alpha(radii: 1.55, 0, r: r))   // fading outwards

        let ice = try mcPixels(.ice, diameter: d, scale: s)
        let halo = ice.alpha(radii: 1.1, 0, r: r)
        #expect(halo > 0.01 && halo < 0.4)

        let simple = try mcPixels(.simple, diameter: d, scale: s)
        #expect(simple.alpha(radii: 1.08, 0, r: r) > 0.02)                 // faint contrast halo
        #expect(simple.alpha(radii: 1.22, 0, r: r) < 0.01)                 // and nothing past it
    }

    @Test("Beacon: beam along +x only")
    func beam() throws {
        let d = 42.0, s = 2.0, r = d / 2 * s
        let px = try mcPixels(.beacon, diameter: d, scale: s)
        let ahead = px.alpha(radii: 1.9, 0, r: r)
        let behind = px.alpha(radii: -1.9, 0, r: r)
        let above = px.alpha(radii: 0, 1.9, r: r)
        #expect(ahead > 0.05)
        #expect(behind < 0.01 && above < 0.01)
        #expect(px.alpha(radii: 1.2, 0, r: r) > px.alpha(radii: 2.3, 0, r: r))    // fades along the beam
    }

    @Test("colours: Lava warm, Ice cool, Beacon golden, Simple white, Simple dark variant black")
    func colours() throws {
        func core(_ look: MotionCueLook, _ variant: MotionCueSpriteVariant = .standard) throws -> (Double, Double, Double, Double) {
            let px = try mcPixels(look, variant)
            return px.alpha(radii: 0, 0, r: 1) > 0 ? px.rgba(px.width / 2 + 20, px.height / 2 + 12) : (0, 0, 0, 0)
        }
        let lava = try core(.lava)
        #expect(lava.0 > lava.2 + 0.3 && lava.0 > 0.8)
        let ice = try core(.ice)
        #expect(ice.2 > ice.0 + 0.2)
        let beacon = try core(.beacon)
        #expect(beacon.0 > beacon.2 + 0.2 && beacon.1 > beacon.2)
        let white = try core(.simple)
        #expect(white.0 > 0.99 && white.1 > 0.99 && white.2 > 0.99 && white.3 > 0.99)
        let black = try core(.simple, .dark)
        #expect(black.0 < 0.01 && black.1 < 0.01 && black.2 < 0.01 && black.3 > 0.99)
        // The dark variant's halo is light, the standard one's is dark.
        let darkPx = try mcPixels(.simple, .dark)
        let halo = darkPx.alpha(radii: 1.08, 0, r: 42)
        #expect(halo > 0.02)
    }

    @Test("rendering is deterministic; the public sprite is the standard art")
    func deterministic() throws {
        for look in MotionCueLook.allCases {
            let image = try #require(MotionCuesOverlay.sprite(for: look, diameter: 30, scale: 2))
            let a = try #require(MCPixels(image))
            let b = try mcPixels(look, diameter: 30, scale: 2)
            #expect(a.bytes == b.bytes)
        }
    }

    @Test("sprite set: only Simple has a dark variant; canvas in points")
    func spriteSet() {
        let simple = MotionCueSpriteSet(look: .simple, diameter: 42, scale: 2)
        #expect(simple.standard != nil && simple.dark != nil)
        #expect(simple.image(.dark) === simple.dark && simple.image(.standard) === simple.standard)
        let lava = MotionCueSpriteSet(look: .lava, diameter: 42, scale: 2)
        #expect(lava.dark == nil && lava.image(.dark) === lava.standard)
        #expect(lava.canvas == CGFloat(Double(Int((42 * 1.7 * 2).rounded(.up))) / 2))
    }
}
