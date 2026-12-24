// LidEffectModelTests.swift — Lid Effects numbers (docs/ARCHITECTURE.md §5.9): progress from the hinge angle,
// smoothstep, the 0.915-per-16.67 ms follower (τ ≈ 190 ms, independent of the update rate), the three styles'
// frames, Custom multipliers, visibility, reopen/reset, sanitising and the "▶ 播放預覽" sweep.
import Foundation
import Testing
@testable import SlapCore

private func near(_ a: Double, _ b: Double, _ tol: Double = 1e-9) -> Bool { abs(a - b) <= tol }

private func settings(_ style: LidEffectStyle = .drift, custom: LidEffectParams? = nil,
                      engage: Double = 90) -> LidEffectsSettings {
    var s = LidEffectsSettings()
    s.enabled = true
    s.style = style
    s.engageAngle = engage
    if let custom {
        s.customization = .custom
        s.custom = custom
    }
    return s
}

private func params(tilt: Double = 1, blur: Double = 1, shade: Double = 1) -> LidEffectParams {
    var p = LidEffectParams()
    p.tilt = tilt; p.blur = blur; p.shade = shade
    return p
}

/// Holds `angle` for `seconds` at `hz`, returning the last frame.
@discardableResult
private func hold(_ m: inout LidEffectModel, angle: Double, seconds: Double, hz: Double = 60) -> LidEffectFrame {
    var frame = LidEffectFrame.hidden
    for _ in 0..<Int((seconds * hz).rounded()) { frame = m.update(angle: angle, dt: 1 / hz) }
    return frame
}

@Suite("LidEffectModel: progress and smoothing")
struct LidEffectProgressTests {
    @Test("progress: 0 at/above the engage angle, 1 at/below closed, linear between")
    func progress() {
        let p = { (a: Double) in LidEffectModel.progress(angle: a, engageAngle: 90, closedAngle: 3) }
        #expect(p(130) == 0)
        #expect(p(90) == 0)
        #expect(near(p(46.5), 0.5))
        #expect(near(p(68.25), 0.25))
        #expect(p(3) == 1)
        #expect(p(0) == 1)
        #expect(p(-10) == 1)
        #expect(p(.nan) == 0)
        #expect(p(.infinity) == 0)
        // Custom engage angle.
        #expect(near(LidEffectModel.progress(angle: 51.5, engageAngle: 100, closedAngle: 3), 0.5))
        // Degenerate span: a step at the closed angle.
        #expect(LidEffectModel.progress(angle: 3, engageAngle: 3, closedAngle: 3) == 1)
        #expect(LidEffectModel.progress(angle: 4, engageAngle: 3, closedAngle: 3) == 0)
        #expect(LidEffectModel.progress(angle: 10, engageAngle: .nan, closedAngle: 3) == 0)
        // Monotone: closing never lowers progress.
        var last = 0.0
        for a in stride(from: 120.0, through: -5, by: -0.5) {
            let v = p(a)
            #expect(v >= last && v >= 0 && v <= 1)
            last = v
        }
    }

    @Test("smoothstep p²(3 − 2p), clamped, monotone, symmetric about ½")
    func smoothstep() {
        #expect(LidEffectModel.smoothstep(0) == 0)
        #expect(near(LidEffectModel.smoothstep(0.25), 0.15625))
        #expect(near(LidEffectModel.smoothstep(0.5), 0.5))
        #expect(near(LidEffectModel.smoothstep(0.75), 0.84375))
        #expect(LidEffectModel.smoothstep(1) == 1)
        #expect(LidEffectModel.smoothstep(-1) == 0)
        #expect(LidEffectModel.smoothstep(2) == 1)
        #expect(LidEffectModel.smoothstep(.nan) == 0)
        for x in stride(from: 0.0, through: 1, by: 0.05) {
            #expect(near(LidEffectModel.smoothstep(x) + LidEffectModel.smoothstep(1 - x), 1, 1e-12))
            #expect(LidEffectModel.smoothstep(x + 0.01) >= LidEffectModel.smoothstep(x))
        }
    }

    @Test("follower: 1 − 0.915 per 16.67 ms, τ ≈ 190 ms, the same curve at 10, 30 and 60 Hz")
    func follower() {
        #expect(near(LidEffectModel.followFactor(dt: 1.0 / 60), 0.085, 1e-12))
        #expect(LidEffectModel.followFactor(dt: 0) == 0)
        #expect(LidEffectModel.followFactor(dt: -1) == 0)
        #expect(LidEffectModel.followFactor(dt: .nan) == 0)
        #expect(near(LidEffectModel.followFactor(dt: 100), 1, 1e-12))
        let tau = LidEffectModel.followTimeConstant
        #expect(tau > 0.185 && tau < 0.195)                                        // "τ ≈ 190 ms"
        #expect(near(tau, 0.18762, 1e-4))

        // Step to fully closed: after τ the follower has covered 1 − 1/e of the way.
        var m = LidEffectModel(settings: settings())
        _ = m.update(angle: 3, dt: 0)
        #expect(m.targetProgress == 1 && m.smoothedProgress == 0)
        _ = m.update(angle: 3, dt: tau)
        #expect(near(m.smoothedProgress, 1 - exp(-1), 1e-9))

        // Exact exponential: 1 s in steps of 1/60, 1/30, 1/10 or one step land on the same value.
        var results: [Double] = []
        for hz in [60.0, 30, 10, 1] {
            var model = LidEffectModel(settings: settings())
            hold(&model, angle: 46.5, seconds: 1, hz: hz)
            results.append(model.smoothedProgress)
        }
        for r in results { #expect(near(r, results[0], 1e-9)) }
        #expect(near(results[0], 0.5 * (1 - pow(0.915, 60)), 1e-9))
    }

    @Test("converges to the target and snaps exactly; never overshoots")
    func convergence() {
        var m = LidEffectModel(settings: settings())
        var last = 0.0
        for _ in 0..<600 {
            _ = m.update(angle: 3, dt: 1.0 / 60)
            #expect(m.smoothedProgress >= last && m.smoothedProgress <= 1)
            last = m.smoothedProgress
        }
        #expect(m.smoothedProgress == 1)
    }
}

@Suite("LidEffectModel: frames")
struct LidEffectFrameTests {
    @Test("builtIn styles: Drift 0.85/0.45/72°, Dusk 0.70/0.95/78°, Mist 1.30/0.50/68°")
    func styles() {
        #expect(LidEffectStyleParams.builtIn(.drift) == LidEffectStyleParams(blurStrength: 0.85, maxShade: 0.45, maxTiltDegrees: 72))
        #expect(LidEffectStyleParams.builtIn(.dusk) == LidEffectStyleParams(blurStrength: 0.70, maxShade: 0.95, maxTiltDegrees: 78))
        #expect(LidEffectStyleParams.builtIn(.mist) == LidEffectStyleParams(blurStrength: 1.30, maxShade: 0.50, maxTiltDegrees: 68))
        #expect(LidEffectStyleParams.builtIn(.none) == nil)
    }

    @Test("frame(progress:): tilt i·maxTilt, feather 22 %·i, blur min(1, i·strength), shade i·maxShade")
    func frameValues() {
        for style in [LidEffectStyle.drift, .dusk, .mist] {
            let base = LidEffectStyleParams.builtIn(style)!
            for i in [0.1, 0.25, 0.5, 0.75, 0.9, 1.0] {
                let f = LidEffectModel.frame(progress: i, style: style, params: LidEffectParams())
                #expect(near(f.progress, i))
                #expect(near(f.tiltDegrees, i * base.maxTiltDegrees))
                #expect(near(f.featherFraction, 0.22 * i))
                #expect(near(f.blurOpacity, min(1, i * base.blurStrength)))
                #expect(near(f.shadeOpacity, i * base.maxShade))
                #expect(f.blurLayers == LidEffectModel.blurLayers)
            }
        }
        // Mist's 1.30 caps the displayed opacity at 1 from i ≈ 0.77.
        #expect(LidEffectModel.frame(progress: 0.8, style: .mist, params: LidEffectParams()).blurOpacity == 1)
        #expect(LidEffectModel.frame(progress: 0.7, style: .mist, params: LidEffectParams()).blurOpacity < 1)
        // Out-of-range progress.
        #expect(LidEffectModel.frame(progress: 0, style: .drift, params: LidEffectParams()) == .hidden)
        #expect(LidEffectModel.frame(progress: -1, style: .drift, params: LidEffectParams()) == .hidden)
        #expect(LidEffectModel.frame(progress: .nan, style: .drift, params: LidEffectParams()) == .hidden)
        #expect(LidEffectModel.frame(progress: 3, style: .drift, params: LidEffectParams())
                == LidEffectModel.frame(progress: 1, style: .drift, params: LidEffectParams()))
        #expect(LidEffectModel.frame(progress: 0.5, style: .none, params: LidEffectParams()) == .hidden)
    }

    @Test("the demo's three blur layers: 0.7 % 20→80, 1.8 % 12→56, 3.8 % 4→36 — wider blur nearer the top")
    func blurLayers() {
        let l = LidEffectModel.blurLayers
        #expect(l == [LidBlurLayer(radiusFraction: 0.007, maskStart: 0.20, maskEnd: 0.80),
                      LidBlurLayer(radiusFraction: 0.018, maskStart: 0.12, maskEnd: 0.56),
                      LidBlurLayer(radiusFraction: 0.038, maskStart: 0.04, maskEnd: 0.36)])
        for (a, b) in zip(l, l.dropFirst()) {
            #expect(b.radiusFraction > a.radiusFraction)
            #expect(b.maskStart < a.maskStart && b.maskEnd < a.maskEnd)
        }
        for layer in l { #expect(layer.maskStart < layer.maskEnd) }
    }

    @Test("Custom multiplies tilt/blur/shade; Defaults ignores the stored multipliers")
    func custom() {
        let i = 0.5
        var m = LidEffectModel(settings: settings(.drift, custom: params(tilt: 1.5, blur: 0.5, shade: 2)))
        _ = m.settle(angle: 3 + (90 - 3) * (1 - 0.5))           // p = 0.5 → m = 0.5
        let f = m.currentFrame
        #expect(near(f.progress, i))
        #expect(near(f.tiltDegrees, i * 72 * 1.5))
        #expect(near(f.blurOpacity, i * 0.85 * 0.5))
        #expect(near(f.shadeOpacity, i * 0.45 * 2))
        #expect(near(f.featherFraction, 0.22 * i))              // not a multiplier

        // The same stored multipliers with customization = .defaults are ignored.
        var d = settings(.drift, custom: params(tilt: 1.5, blur: 0.5, shade: 2))
        d.customization = .defaults
        let plain = LidEffectModel(settings: d)
        #expect(plain.params == LidEffectParams())

        // Blur 0: no blur layers at all (the renderer skips the blur); shade capped at 1; tilt capped at 85°.
        let off = LidEffectModel.frame(progress: 1, style: .dusk, params: params(tilt: 2, blur: 0, shade: 2))
        #expect(off.blurOpacity == 0 && off.blurLayers.isEmpty)
        #expect(off.shadeOpacity == 1)
        #expect(off.tiltDegrees == LidEffectModel.maxRenderedTilt)
        #expect(LidEffectModel.maxRenderedTilt < 90)
        // Monotone in each multiplier.
        var lastTilt = -1.0, lastBlur = -1.0, lastShade = -1.0
        for k in stride(from: 0.0, through: 2, by: 0.25) {
            let f = LidEffectModel.frame(progress: 0.4, style: .drift, params: params(tilt: k, blur: k, shade: k))
            #expect(f.tiltDegrees >= lastTilt && f.blurOpacity >= lastBlur && f.shadeOpacity >= lastShade)
            lastTilt = f.tiltDegrees; lastBlur = f.blurOpacity; lastShade = f.shadeOpacity
        }
    }

    @Test("multipliers outside 0…2 or non-finite are sanitised (the settings sanitiser's range)")
    func sanitise() {
        let p = LidEffectModel.sanitized(params(tilt: 5, blur: -1, shade: .nan))
        #expect(p.tilt == 2 && p.blur == 0 && p.shade == 1)
        let m = LidEffectModel(settings: settings(.mist, custom: params(tilt: .infinity, blur: 3, shade: -2)))
        #expect(m.params.tilt == 1 && m.params.blur == 2 && m.params.shade == 0)
        // Engage angle: clamped to 30…130, NaN → 90; closed angle NaN → 3.
        #expect(LidEffectModel(settings: settings(engage: 200)).engageAngle == 130)
        #expect(LidEffectModel(settings: settings(engage: 10)).engageAngle == 30)
        #expect(LidEffectModel(settings: settings(engage: .nan)).engageAngle == 90)
        #expect(LidEffectModel(settings: settings(), closedAngle: .nan).closedAngle == 3)
        #expect(LidEffectModel(settings: settings(), closedAngle: 5).closedAngle == 5)
        #expect(LidEffectModel(settings: settings()).closedAngle == LidEffectModel.defaultClosedAngle)
    }
}

@Suite("LidEffectModel: following the lid")
struct LidEffectFollowTests {
    @Test("open lid: hidden, not visible; closing past the engage angle makes it visible within one update")
    func engage() {
        var m = LidEffectModel(settings: settings())
        #expect(hold(&m, angle: 120, seconds: 1) == .hidden)
        #expect(!m.isVisible)
        #expect(m.update(angle: 90, dt: 1.0 / 30) == .hidden)   // exactly at the engage angle: p = 0
        #expect(!m.isVisible)
        let f = m.update(angle: 60, dt: 1.0 / 30)
        #expect(m.isVisible)
        #expect(f.progress > 0 && f.progress < m.targetProgress)
        #expect(f.blurLayers.count == 3)
        // Just under the engage angle the target stays below the threshold: still hidden (no capture for noise).
        var near90 = LidEffectModel(settings: settings())
        #expect(hold(&near90, angle: 88, seconds: 2) == .hidden)
        #expect(!near90.isVisible)
    }

    @Test("closing fully: frame approaches the style's maximum; tilt follows smoothly (no jumps > 3°/frame at 60 Hz)")
    func closing() {
        var m = LidEffectModel(settings: settings(.dusk))
        hold(&m, angle: 110, seconds: 0.5)
        var lastTilt = 0.0
        // A 1 s close from 110° to 3° at 60 Hz.
        for k in 0...60 {
            let angle = 110 - 107 * Double(k) / 60
            let f = m.update(angle: angle, dt: 1.0 / 60)
            #expect(f.tiltDegrees - lastTilt <= 3.0)
            #expect(f.tiltDegrees >= lastTilt - 1e-9)
            lastTilt = f.tiltDegrees
        }
        let f = hold(&m, angle: 3, seconds: 3)
        #expect(near(f.progress, 1, 1e-6))
        #expect(near(f.tiltDegrees, 78, 1e-4))
        #expect(near(f.shadeOpacity, 0.95, 1e-6))
        #expect(near(f.blurOpacity, 0.70, 1e-6))
        #expect(near(f.featherFraction, 0.22, 1e-6))
    }

    @Test("reopening: decays with τ, turns hidden (not visible) within ~1.1 s, state exactly 0 afterwards")
    func reopen() throws {
        var m = LidEffectModel(settings: settings())
        hold(&m, angle: 3, seconds: 3)
        #expect(m.isVisible)
        var hiddenAt: Double?
        var t = 0.0
        while t < 3 {
            let f = m.update(angle: 120, dt: 1.0 / 60)
            t += 1.0 / 60
            if f == .hidden, hiddenAt == nil { hiddenAt = t }
            if hiddenAt == nil { #expect(m.isVisible && f.progress > 0) }
        }
        let hidden = try #require(hiddenAt)
        // i drops below 0.005: τ·ln(1/0.005) ≈ 0.995 s.
        #expect(hidden > 0.9 && hidden < 1.1)
        #expect(!m.isVisible)
        #expect(m.smoothedProgress == 0 && m.targetProgress == 0)
    }

    @Test("style none never shows; apply() swaps style/params without resetting the follower")
    func noneAndApply() {
        var m = LidEffectModel(settings: settings(.none))
        #expect(hold(&m, angle: 3, seconds: 2) == .hidden)
        #expect(!m.isVisible)
        m.apply(settings(.mist))
        #expect(m.style == .mist)
        let f = m.update(angle: 3, dt: 1.0 / 60)
        #expect(f.progress > 0.9)                                // the follower kept running under .none
        #expect(near(f.tiltDegrees, f.progress * 68))
        m.apply(settings(.drift, custom: params(tilt: 0.5)))
        #expect(m.params.tilt == 0.5)
        #expect(near(m.currentFrame.tiltDegrees, m.smoothedProgress * 72 * 0.5))
    }

    @Test("reset; non-finite angle keeps the target; non-finite or negative dt does not advance")
    func robustness() {
        var m = LidEffectModel(settings: settings())
        _ = m.update(angle: 46.5, dt: 0.2)
        let target = m.targetProgress, value = m.smoothedProgress
        _ = m.update(angle: .nan, dt: 0)
        #expect(m.targetProgress == target && m.smoothedProgress == value)
        _ = m.update(angle: 46.5, dt: .nan)
        _ = m.update(angle: 46.5, dt: -1)
        #expect(m.smoothedProgress == value)
        _ = m.update(angle: .infinity, dt: 0.1)
        #expect(m.targetProgress == target && m.smoothedProgress > value)
        m.reset()
        #expect(m.smoothedProgress == 0 && m.targetProgress == 0 && !m.isVisible)
        #expect(m.currentFrame == .hidden)
    }

    @Test("settle(angle:) jumps without smoothing (preview slider)")
    func settle() {
        var m = LidEffectModel(settings: settings(.dusk))
        let f = m.settle(angle: 46.5)
        #expect(near(m.smoothedProgress, 0.5) && near(m.targetProgress, 0.5))
        #expect(f == LidEffectModel.frame(progress: 0.5, style: .dusk, params: LidEffectParams()))
        #expect(m.settle(angle: 130) == .hidden)
        #expect(!m.isVisible)
    }

    @Test("engage angle 100: the fold starts earlier")
    func engageAngle() {
        var a = LidEffectModel(settings: settings(engage: 100))
        var b = LidEffectModel(settings: settings(engage: 90))
        _ = a.settle(angle: 95)
        _ = b.settle(angle: 95)
        #expect(a.isVisible && !b.isVisible)
    }
}

@Suite("LidEffectPreviewSweep")
struct LidEffectPreviewSweepTests {
    @Test("▶ 播放預覽: open → closed → open in 3.2 s; through the model it goes 0 → ≈1 → 0")
    func sweep() {
        let engage = 90.0
        #expect(LidEffectPreviewSweep.angle(at: -0.1, engageAngle: engage) == nil)
        #expect(LidEffectPreviewSweep.angle(at: LidEffectPreviewSweep.duration + 0.01, engageAngle: engage) == nil)
        #expect(LidEffectPreviewSweep.angle(at: .nan, engageAngle: engage) == nil)
        #expect(near(LidEffectPreviewSweep.angle(at: 0, engageAngle: engage)!, 100))
        #expect(near(LidEffectPreviewSweep.angle(at: LidEffectPreviewSweep.duration / 2, engageAngle: engage)!, 3))
        #expect(near(LidEffectPreviewSweep.angle(at: LidEffectPreviewSweep.duration, engageAngle: engage)!, 100))

        var m = LidEffectModel(settings: settings(.drift))
        var peak = 0.0
        var t = 0.0
        var first = LidEffectFrame.hidden
        while let angle = LidEffectPreviewSweep.angle(at: t, engageAngle: engage) {
            let f = m.update(angle: angle, dt: 1.0 / 60)
            if t == 0 { first = f }
            peak = max(peak, f.progress)
            t += 1.0 / 60
        }
        #expect(first == .hidden)
        #expect(peak > 0.85 && peak <= 1)
        // Let the follower finish after the sweep (the caller keeps feeding the open angle).
        let end = hold(&m, angle: 100, seconds: 1.5)
        #expect(end == .hidden && !m.isVisible)
    }
}

@Suite("LidEffectModel: a lid resting at a slight fold (phase C fix)")
struct LidEffectRestTests {
    @Test("parked at 86°, 85° or 80° (engage 90°): hidden within ~2 s and for the rest of a minute", arguments: [86.0, 85.0, 80.0, 75.0])
    func parkedSlightFold(angle: Double) {
        var m = LidEffectModel(settings: settings())
        hold(&m, angle: 110, seconds: 0.5)
        hold(&m, angle: angle, seconds: 2.5)
        #expect(m.isResting, "\(angle)°")
        #expect(!m.isVisible, "\(angle)°")
        // A minute at 60 Hz with ±0.05° sensor noise: still hidden, no frame drawn.
        var shown = 0
        for i in 0..<(60 * 60) {
            let f = m.update(angle: angle + (i % 2 == 0 ? 0.05 : -0.05), dt: 1.0 / 60)
            if f != .hidden { shown += 1 }
        }
        #expect(shown == 0 && !m.isVisible && m.smoothedProgress == 0, "\(angle)°")
    }

    @Test("moving again wakes it: closing further from a rest shows the fold at once")
    func wakesWhenMoving() {
        var m = LidEffectModel(settings: settings())
        hold(&m, angle: 84, seconds: 2.5)
        #expect(m.isResting && !m.isVisible)
        #expect(!m.wouldWake(at: 84.6) && m.wouldWake(at: 82.5) && m.wouldWake(at: 100))
        for a in stride(from: 84.0, through: 40, by: -0.5) { _ = m.update(angle: a, dt: 1.0 / 60) }
        #expect(!m.isResting && m.isVisible)
    }

    @Test("held part-way closed (a real fold, target ≥ 0.1) keeps showing")
    func heldDeepFoldStays() {
        var m = LidEffectModel(settings: settings())
        let f = hold(&m, angle: 50, seconds: 5)
        #expect(!m.isResting && m.isVisible && f.progress > 0.3)
        // A closed lid (≈ 0°) is never "resting hidden" either.
        let closed = hold(&m, angle: 2, seconds: 5)
        #expect(!m.isResting && closed.progress > 0.99)
    }

    @Test("closing slowly (1° per 0.5 s) never rests on the way down")
    func slowCloseNeverRests() {
        var m = LidEffectModel(settings: settings())
        var a = 92.0
        var everResting = false
        while a > 30 {
            for _ in 0..<30 { _ = m.update(angle: a, dt: 1.0 / 60); everResting = everResting || m.isResting }
            a -= 1
        }
        #expect(!everResting && m.isVisible)
    }

    @Test("reset and settle (preview) clear the rest")
    func resetClears() {
        var m = LidEffectModel(settings: settings())
        hold(&m, angle: 86, seconds: 2.5)
        #expect(m.isResting)
        m.reset()
        #expect(!m.isResting && m.wouldWake(at: 86))
        hold(&m, angle: 86, seconds: 2.5)
        _ = m.settle(angle: 60)
        #expect(!m.isResting && m.isVisible)
    }
}
