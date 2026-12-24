// FlashEnvelopeTests.swift — the 40 / 180 ms envelope, the Reduce Motion fade, and the Core Animation setup the
// presenter applies to a flash layer. Layers here are standalone CALayers (never in a window).
import AppKit
import Foundation
import QuartzCore
import Testing
@testable import SlapVisual

private func controlPoints(_ f: CAMediaTimingFunction) -> [Float] {
    (0...3).flatMap { i -> [Float] in
        var v: [Float] = [0, 0]
        f.getControlPoint(at: i, values: &v)
        return v
    }
}

@MainActor
@Suite("Flash envelope")
struct FlashEnvelopeTests {
    @Test("normal flash: 40 ms rise, 180 ms fall; Reduce Motion: one slower fade")
    func constants() {
        #expect(FlashEnvelope.flash.attack == 0.040)
        #expect(FlashEnvelope.flash.release == 0.180)
        #expect(abs(FlashEnvelope.flash.duration - 0.22) < 1e-12)
        #expect(FlashEnvelope.flash.shape == .flash)
        #expect(FlashEnvelope.reduceMotionFade.shape == .fade)
        #expect(FlashEnvelope.reduceMotionFade.attack > FlashEnvelope.flash.attack)
        #expect(FlashEnvelope.reduceMotionFade.release > FlashEnvelope.flash.release)
        #expect(ScreenFlashController.envelope(reduceMotion: false) == .flash)
        #expect(ScreenFlashController.envelope(reduceMotion: true) == .reduceMotionFade)
        // A normal flash is over before the next one may start (no overlap, no pulsing).
        #expect(FlashEnvelope.flash.duration < ScreenFlashController.minInterval)
    }

    @Test("opacity(at:) rises to the peak at the attack time and is back at 0 at the end")
    func shape() {
        let e = FlashEnvelope.flash
        let peak = 0.5
        #expect(e.opacity(at: -0.01, peak: peak) == 0)
        #expect(e.opacity(at: 0, peak: peak) == 0)
        #expect(abs(e.opacity(at: 0.02, peak: peak) - 0.25) < 1e-12)
        #expect(e.opacity(at: 0.04, peak: peak) == peak)
        #expect(abs(e.opacity(at: 0.13, peak: peak) - 0.25) < 1e-12)
        #expect(e.opacity(at: 0.22, peak: peak) < 1e-12)
        #expect(e.opacity(at: 0.5, peak: peak) == 0)
        for envelope in [FlashEnvelope.flash, .reduceMotionFade] {
            var previous = 0.0, previousT = -1.0
            for i in 0...1000 {
                let t = envelope.duration * Double(i) / 1000
                let o = envelope.opacity(at: t, peak: peak)
                #expect(o >= 0 && o <= peak)
                if t <= envelope.attack { #expect(o >= previous - 1e-12) }             // rising
                if previousT > envelope.attack { #expect(o <= previous + 1e-12) }      // falling
                previous = o; previousT = t
            }
        }
        #expect(e.opacity(at: .nan, peak: peak) == 0)
        #expect(e.opacity(at: 0.04, peak: .nan) == 0)
        #expect(e.opacity(at: 0.04, peak: 0) == 0)
    }

    @Test("keyframes: from → peak at attack/duration → 0, over the envelope duration")
    func keyframes() {
        let a = OverlayFlashPresenter.animation(from: 0, peak: 0.42, envelope: .flash)
        #expect(a.keyPath == "opacity")
        #expect(abs(a.duration - 0.22) < 1e-12)
        #expect((a.values as? [NSNumber])?.map(\.doubleValue).map { ($0 * 1000).rounded() / 1000 } == [0, 0.42, 0])
        let times = (a.keyTimes ?? []).map(\.doubleValue)
        #expect(times.count == 3)
        #expect(times.first == 0 && times.last == 1)
        #expect(abs(times[1] - 0.04 / 0.22) < 1e-6)
        #expect(a.timingFunctions?.count == 2)
        #expect(a.isRemovedOnCompletion)

        let fade = OverlayFlashPresenter.animation(from: 0.1, peak: 0.15, envelope: .reduceMotionFade)
        #expect(abs(fade.duration - FlashEnvelope.reduceMotionFade.duration) < 1e-12)
        #expect(abs(((fade.keyTimes ?? [])[1]).doubleValue - 0.25) < 1e-6)
        #expect((fade.values as? [NSNumber])?.first?.doubleValue ?? -1 > 0.09)
        let easeInOut = controlPoints(CAMediaTimingFunction(name: .easeInEaseOut))
        #expect(fade.timingFunctions?.map(controlPoints) == [easeInOut, easeInOut])
        #expect(a.timingFunctions?.map(controlPoints) == [controlPoints(CAMediaTimingFunction(name: .linear)),
                                                          controlPoints(CAMediaTimingFunction(name: .easeOut))])
    }

    @Test("flash layer: white only, model opacity 0, one envelope animation")
    func layerSetup() {
        let layer = CALayer()
        layer.opacity = 1
        OverlayFlashPresenter.prepare(layer)
        #expect(layer.opacity == 0)                 // transparent before and after the animation
        let color = layer.backgroundColor.flatMap { $0.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                 intent: .defaultIntent, options: nil) }
        #expect(color?.components?.map { ($0 * 1000).rounded() / 1000 } == [1, 1, 1, 1])

        // A standalone layer has no render context, so Core Animation would drop the animation at commit; keep an
        // outer transaction open while inspecting it (the presenter animates only after the window is shown).
        CATransaction.begin()
        defer { CATransaction.commit() }
        OverlayFlashPresenter.animate(layer, peak: 0.3, envelope: .flash)
        #expect(layer.animationKeys() == [OverlayFlashPresenter.animationKey])
        let added = layer.animation(forKey: OverlayFlashPresenter.animationKey) as? CAKeyframeAnimation
        let firstValues = (added?.values as? [NSNumber])?.map(\.doubleValue) ?? []
        #expect(firstValues.count == 3)
        #expect(firstValues.first == 0)
        #expect(abs((firstValues.max() ?? 0) - 0.3) < 1e-6)
        #expect(layer.opacity == 0)                 // animating never touches the model value

        // A second flash replaces the animation instead of stacking another one.
        OverlayFlashPresenter.animate(layer, peak: 0.5, envelope: .flash)
        #expect(layer.animationKeys() == [OverlayFlashPresenter.animationKey])
        let values = ((layer.animation(forKey: OverlayFlashPresenter.animationKey) as? CAKeyframeAnimation)?
            .values as? [NSNumber])?.map(\.doubleValue) ?? []
        #expect(values.count == 3)
        #expect(values.allSatisfy { $0 >= 0 && $0 <= ScreenFlashController.maxOpacity })
        #expect(abs(values.dropFirst().first.map { $0 - 0.5 } ?? 1) < 1e-6)
        #expect(values.last == 0)
    }
}
