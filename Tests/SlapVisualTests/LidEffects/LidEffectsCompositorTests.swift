// LidEffectsCompositorTests.swift — the Lid Effects image pipeline rendered offscreen (Metal CIContext, no window,
// no capture, no permission): perspective geometry, identity at rest, the top blurrier than the bottom, the
// corner/top shade, the feather, the tilt, and whole LidEffectModel frames on test images.
import CoreGraphics
import CoreImage
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

private func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }

/// Output row (from the top) of the source row `fromTop` (fraction) after the tilt, by the CSS formula.
private func projectedRow(fromTop f: Double, width: Double, height: Double, tilt: Double, perspective d: Double) -> Int {
    let t = tilt * .pi / 180
    let yUp = height * (1 - f)                                  // source height above the bottom edge
    let s = d / (d + yUp * sin(t))
    return Int((height - yUp * cos(t) * s).rounded())
}

@Suite("Lid Effects geometry")
struct LidEffectsGeometryTests {
    @Test("tilt 0 is the identity; the top edge recedes to H·cos t·s and W·s, s = d/(d + H sin t)")
    func quad() {
        let size = CGSize(width: 1470, height: 956)
        let flat = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 0, perspective: 1400)
        #expect(flat == LidQuad(bottomLeft: .zero, bottomRight: CGPoint(x: 1470, y: 0),
                                topLeft: CGPoint(x: 0, y: 956), topRight: CGPoint(x: 1470, y: 956)))

        let q = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 72, perspective: 1400)
        let t = 72.0 * .pi / 180
        let s = 1400 / (1400 + 956 * sin(t))
        #expect(near(Double(q.topLeft.y), 956 * cos(t) * s, 1e-6))
        #expect(near(Double(q.topRight.x - q.topLeft.x), 1470 * s, 1e-6))
        #expect(near(Double(q.topLeft.x + q.topRight.x) / 2, 735, 1e-9))     // centred: the axis is the bottom edge
        #expect(q.bottomLeft == .zero && q.bottomRight == CGPoint(x: 1470, y: 0))
        #expect(near(Double(q.topLeft.y), 179, 1))                            // ≈ 18.7 % of the height
        #expect(near(s, 0.6063, 1e-3))
    }

    @Test("monotone in tilt; a closer eye shrinks the top more; no/invalid perspective is orthographic")
    func monotone() {
        let size = CGSize(width: 400, height: 300)
        var lastTop = 301.0, lastWidth = 401.0
        for tilt in stride(from: 0.0, through: 89, by: 1) {
            let q = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: tilt, perspective: 1400)
            let top = Double(q.topLeft.y), width = Double(q.topRight.x - q.topLeft.x)
            #expect(top < lastTop + 1e-9 && width < lastWidth + 1e-9)
            lastTop = top; lastWidth = width
        }
        let far = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 60, perspective: 1e9)
        let close = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 60, perspective: 300)
        #expect(close.topRight.x - close.topLeft.x < far.topRight.x - far.topLeft.x)
        for d in [0.0, -5, .nan, .infinity] {
            let ortho = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 60, perspective: d)
            #expect(near(Double(ortho.topLeft.y), 300 * 0.5, 1e-9))
            #expect(ortho.topLeft.x == 0 && ortho.topRight.x == 400)
        }
        // Clamped: past 90° (edge-on) never flips; NaN = flat.
        let edge = LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: 140, perspective: 1400)
        #expect(edge.topLeft.y > 0)
        #expect(LidEffectsGeometry.projectedQuad(size: size, tiltDegrees: .nan, perspective: 1400).topLeft.y == 300)
    }

    @Test("perspective in pixels: 1400 pt scaled by pixels per point")
    func perspectivePixels() {
        #expect(LidEffectsGeometry.perspectivePixels(pixelWidth: 2940, pointWidth: 1470) == 2800)
        #expect(LidEffectsGeometry.perspectivePixels(pixelWidth: 1470, pointWidth: 1470) == 1400)
        #expect(near(LidEffectsGeometry.perspectivePixels(pixelWidth: 640, pointWidth: 1470), 1400 * 640 / 1470, 1e-9))
        #expect(LidEffectsGeometry.perspectivePixels(pixelWidth: 800, pointWidth: 0) == 1400)   // unknown: 1 px = 1 pt
        #expect(LidEffectsGeometry.perspectivePixels(pixelWidth: 0, pointWidth: 1470) == 1400)
    }
}

@Suite("Lid Effects compositor (offscreen)")
struct LidEffectsCompositorTests {
    let w = 480, h = 320

    private func render(_ input: CIImage, _ frame: LidEffectFrame, halfGroup: Bool = true,
                        perspective: Double? = nil) throws -> LidFxBitmap {
        let group = frame.blurOpacity > 0
            ? LidEffectsCompositor.blurGroup(of: input, layers: frame.blurLayers,
                                             targetSize: halfGroup ? nil : input.extent.size)
            : nil
        let d = perspective ?? LidEffectsGeometry.perspectivePixels(pixelWidth: Double(w), pointWidth: Double(w))
        let out = LidEffectsCompositor.compose(sharp: input, blurGroup: group, frame: frame, perspective: d)
        #expect(out.extent == CGRect(x: 0, y: 0, width: input.extent.width, height: input.extent.height))
        return try #require(LidFxBitmap(out))
    }

    @Test("at rest (progress 0) and with every effect off the output is the input")
    func identity() throws {
        let input = LidFxImages.checkerboard(width: w, height: h)
        let reference = try #require(LidFxBitmap(input))
        let rest = try render(input, .hidden)
        #expect(rest.maxDifference(reference) <= 2)
        let off = try render(input, LidFxImages.frame(progress: 0.01))
        #expect(off.maxDifference(reference) <= 2)
        // Opaque output.
        #expect(off.alpha(0, 0) == 1 && off.alpha(w - 1, h - 1) == 1)
        // An input not at the origin is moved there.
        let shifted = input.transformed(by: CGAffineTransform(translationX: 50, y: -20))
        let moved = try render(shifted, LidFxImages.frame(progress: 0.01))
        #expect(moved.maxDifference(reference) <= 2)
    }

    @Test("blur: the top is blurrier than the middle, the middle than the bottom; the bottom 20 % stays sharp")
    func topBlurrierThanBottom() throws {
        let input = LidFxImages.checkerboard(width: w, height: h)
        let sharp = try #require(LidFxBitmap(input))
        let sharpDetail = sharp.detail(rows: sharp.rows(0.85, 0.98))
        #expect(sharpDetail > 0.2)                                   // 4-px cells: an edge every 4 px
        for halfGroup in [true, false] {
            let out = try render(input, LidFxImages.frame(blur: 1), halfGroup: halfGroup)
            let top = out.detail(rows: out.rows(0.0, 0.04))
            let upper = out.detail(rows: out.rows(0.25, 0.30))
            let middle = out.detail(rows: out.rows(0.55, 0.60))
            let bottom = out.detail(rows: out.rows(0.85, 0.98))
            #expect(top < 0.05 * sharpDetail)                        // all three layers, σ up to 3.8 % of the width
            #expect(top < upper && upper < middle && middle < bottom)
            #expect(near(bottom, sharpDetail, 0.02 * sharpDetail))   // below every mask: untouched
            #expect(near(out.meanLuma(rows: out.rows(0, 0.04)), 0.5, 0.15))   // blurred to grey, not darkened
        }
    }

    @Test("blur opacity scales the blur: half opacity sits between none and full at the top")
    func blurOpacity() throws {
        let input = LidFxImages.checkerboard(width: w, height: h)
        let none = try render(input, LidFxImages.frame(blur: 0)).detail(rows: 0..<12)
        let half = try render(input, LidFxImages.frame(blur: 0.5)).detail(rows: 0..<12)
        let full = try render(input, LidFxImages.frame(blur: 1)).detail(rows: 0..<12)
        #expect(full < half && half < none)
        #expect(near(half, 0.5 * none, 0.12 * none))
        // Layers without a radius do nothing.
        let flat = [LidBlurLayer(radiusFraction: 0, maskStart: 0, maskEnd: 1)]
        let unblurred = try render(input, LidFxImages.frame(blur: 1, layers: flat)).detail(rows: 0..<12)
        #expect(near(unblurred, none, 0.02 * none))
    }

    @Test("shade: top corners darkest, the top band darker than the bottom, symmetric, bottom untouched")
    func shade() throws {
        let out = try render(LidFxImages.uniform(width: w, height: h), LidFxImages.frame(shade: 1))
        let corner = out.luma(1, 1), cornerR = out.luma(w - 2, 1)
        let topCenter = out.luma(w / 2, 1)
        let midCenter = out.luma(w / 2, h / 2)
        let bottom = out.meanLuma(rows: out.rows(0.8, 1))
        // Corner: 1 − (1 − 0.733)(1 − 0.4) ≈ 0.84 black over white, composited like CSS (encoded values).
        #expect(near(corner, 0.16, 0.05))
        #expect(near(corner, cornerR, 0.01))
        #expect(corner < topCenter && topCenter < midCenter)
        #expect(topCenter < 0.75)
        #expect(bottom > 0.99)
        // Half the opacity: half the darkening at the corner.
        let half = try render(LidFxImages.uniform(width: w, height: h), LidFxImages.frame(shade: 0.5))
        #expect(near(1 - half.luma(1, 1), 0.5 * (1 - corner), 0.03))
    }

    @Test("feather: the top edge fades to the black backdrop over featherFraction of the height")
    func feather() throws {
        let out = try render(LidFxImages.uniform(width: w, height: h), LidFxImages.frame(feather: 0.22))
        #expect(out.luma(w / 2, 0) < 0.03)
        #expect(out.luma(w / 2, Int(0.25 * Double(h))) > 0.97)
        var last = -1.0
        for y in 0..<Int(0.22 * Double(h)) {
            let l = out.luma(w / 2, y)
            #expect(l >= last - 0.01)
            last = l
        }
        #expect(near(out.luma(w / 2, Int(0.11 * Double(h))), 0.5, 0.08))
    }

    @Test("tilt: the desktop recedes about the bottom edge; the uncovered top is black")
    func tilt() throws {
        let tilt = 60.0
        let d = LidEffectsGeometry.perspectivePixels(pixelWidth: Double(w), pointWidth: Double(w))
        let out = try render(LidFxImages.uniform(width: w, height: h), LidFxImages.frame(tilt: tilt))
        let topRow = projectedRow(fromTop: 0, width: Double(w), height: Double(h), tilt: tilt, perspective: d)
        #expect(topRow > h / 2)                                     // the top edge came down past the middle
        #expect(out.luma(w / 2, topRow - 6) < 0.03)                 // above the receded edge: backdrop
        #expect(out.luma(w / 2, topRow + 6) > 0.97)                 // just below it: the desktop
        #expect(out.luma(2, 2) < 0.03 && out.luma(w - 3, 2) < 0.03)
        // The receded top edge is narrower than the bottom edge.
        let s = d / (d + Double(h) * sin(tilt * .pi / 180))
        let inset = Int((1 - s) * Double(w) / 2)
        #expect(out.luma(inset / 2, topRow + 4) < 0.1)              // outside the trapezoid
        #expect(out.luma(inset + 8, topRow + 6) > 0.9)              // inside
        let bottomRow = out.meanLuma(rows: (h - 2)..<h, columns: 2..<(w - 2))
        #expect(bottomRow > 0.97)                                   // the bottom edge spans the full width
    }

    @Test("Mist frame from the model: blur, feather and tilt together — the top of the fold is blurrier")
    func mistFrame() throws {
        let input = LidFxImages.checkerboard(width: w, height: h)
        let frame = LidEffectModel.frame(progress: 0.8, style: .mist, params: LidEffectParams())
        #expect(frame.blurOpacity == 1)
        let d = LidEffectsGeometry.perspectivePixels(pixelWidth: Double(w), pointWidth: Double(w))
        let out = try render(input, frame)
        // Source band 22–30 % from the top (just below the feather) vs 85–95 % (unblurred), in output rows.
        let upper = projectedRow(fromTop: 0.22, width: Double(w), height: Double(h), tilt: frame.tiltDegrees,
                                 perspective: d)..<projectedRow(fromTop: 0.30, width: Double(w), height: Double(h),
                                                               tilt: frame.tiltDegrees, perspective: d)
        let lower = projectedRow(fromTop: 0.85, width: Double(w), height: Double(h), tilt: frame.tiltDegrees,
                                 perspective: d)..<projectedRow(fromTop: 0.95, width: Double(w), height: Double(h),
                                                               tilt: frame.tiltDegrees, perspective: d)
        #expect(!upper.isEmpty && !lower.isEmpty)
        let centre = (w / 2 - 60)..<(w / 2 + 60)
        let upperDetail = out.detail(rows: upper, columns: centre)
        let lowerDetail = out.detail(rows: lower, columns: centre)
        #expect(upperDetail < 0.35 * lowerDetail)
    }

    @Test("Dusk frame from the model: the top of the fold is darker than the bottom (shade + feather)")
    func duskFrame() throws {
        let frame = LidEffectModel.frame(progress: 0.7, style: .dusk, params: LidEffectParams())
        let d = LidEffectsGeometry.perspectivePixels(pixelWidth: Double(w), pointWidth: Double(w))
        let out = try render(LidFxImages.uniform(width: w, height: h, white: 0.9), frame)
        let top = projectedRow(fromTop: 0.18, width: Double(w), height: Double(h), tilt: frame.tiltDegrees,
                               perspective: d)
        let centre = (w / 2 - 40)..<(w / 2 + 40)
        let upper = out.meanLuma(rows: top..<(top + 4), columns: centre)
        let lower = out.meanLuma(rows: (h - 6)..<(h - 2), columns: centre)
        #expect(upper < lower - 0.1)            // demo shade at 18 % from the top: ≈ 0.2 darker
        #expect(lower > 0.85)
        // More shade (Custom ×2) is darker still.
        let darker = try render(LidFxImages.uniform(width: w, height: h, white: 0.9),
                                LidEffectModel.frame(progress: 0.7, style: .dusk, params: {
                                    var p = LidEffectParams(); p.shade = 2; return p }()))
        #expect(darker.meanLuma(rows: top..<(top + 4), columns: centre) < upper)
    }

    @Test("live buffers: render into an IOSurface BGRA buffer and read it back")
    func pixelBufferRender() throws {
        let buffer = try #require(LidEffectsCompositor.makePixelBuffer(width: 64, height: 48))
        #expect(CVPixelBufferGetIOSurface(buffer) != nil)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try LidEffectsCompositor.shared.render(LidFxImages.uniform(width: 64, height: 48, white: 0.5), to: buffer,
                                               colorSpace: space)
        let bitmap = try #require(LidFxBitmap(bgra: buffer))
        #expect(near(bitmap.luma(10, 10), 0.5, 0.02))
        #expect(LidEffectsCompositor.makePixelBuffer(width: 0, height: 10) == nil)
        #expect(LidEffectsCompositor.makePool(width: 0, height: 10) == nil)
        #expect(LidEffectsCompositor.makePool(width: 64, height: 48) != nil)
    }
}
