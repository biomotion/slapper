// FlashLogicTests.swift — ScreenFlashController's pure opacity / rate-limit functions and its decision flow
// with a fake presenter. Nothing here opens a window: the default presenter is never asked to flash.
import AppKit
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

/// Records what the controller asked for instead of drawing.
@MainActor
final class FakeFlashPresenter: FlashPresenting {
    struct Call: Equatable { var peak: Double; var envelope: FlashEnvelope; var builtInOnly: Bool }
    var calls: [Call] = []
    var dismissals = 0
    var hasScreen = true

    func present(peak: Double, envelope: FlashEnvelope, builtInOnly: Bool) -> Bool {
        guard hasScreen else { return false }
        calls.append(Call(peak: peak, envelope: envelope, builtInOnly: builtInOnly))
        return true
    }

    func dismissAll() { dismissals += 1 }
}

/// Manually advanced clock and Reduce Motion switch for the controller.
@MainActor
final class FlashTestRig {
    var now = 100.0
    var reduceMotion = false
    let presenter = FakeFlashPresenter()
    lazy var controller = ScreenFlashController(presenter: presenter, clock: { [unowned self] in now },
                                                reduceMotion: { [unowned self] in reduceMotion })

    /// Flashes at each offset (seconds after the current time) and returns the peaks.
    func flash(at offsets: [Double], _ intent: FlashIntent = FlashIntent(strength: 1, tier: 3)) -> [Double] {
        let start = now
        return offsets.map { offset in
            now = start + offset
            return controller.flash(intent)
        }
    }
}

private let tolerance = 1e-12

@MainActor
@Suite("Flash peak opacity")
struct FlashPeakOpacityTests {
    @Test("formula: (0.25 + 0.05·tier)·strength·userStrength")
    func formula() {
        let p = { (s: Double, t: Int, u: Double) in
            ScreenFlashController.peakOpacity(for: FlashIntent(strength: s, tier: t), userStrength: u, reduceMotion: false)
        }
        #expect(abs(p(1, 0, 1) - 0.25) < tolerance)
        #expect(abs(p(1, 2, 1) - 0.35) < tolerance)
        #expect(abs(p(0.5, 2, 0.8) - 0.14) < tolerance)
        #expect(abs(p(0.6, 4, 0.6) - 0.162) < tolerance)
        #expect(abs(p(1, 7, 1) - 0.6) < tolerance)           // the cap is first reached at tier 7, full strength
    }

    @Test("never above maxOpacity, whatever the tier or (out-of-range) strengths")
    func cap() {
        for tier in [0, 1, 5, 7, 8, 9, 20, 1000, Int.max] {
            for strength in [0.1, 0.5, 1, 3, 1e9] {
                for user in [0.1, 0.6, 1, 2, 1e9] {
                    let o = ScreenFlashController.peakOpacity(for: FlashIntent(strength: strength, tier: tier),
                                                              userStrength: user, reduceMotion: false)
                    #expect(o > 0)
                    #expect(o <= ScreenFlashController.maxOpacity + tolerance)
                }
            }
        }
        #expect(ScreenFlashController.peakOpacity(for: FlashIntent(strength: 1, tier: 50), userStrength: 1,
                                                  reduceMotion: false) == ScreenFlashController.maxOpacity)
    }

    @Test("non-decreasing in tier, intent strength and user strength")
    func monotonic() {
        func p(_ s: Double, _ t: Int, _ u: Double) -> Double {
            ScreenFlashController.peakOpacity(for: FlashIntent(strength: s, tier: t), userStrength: u, reduceMotion: false)
        }
        let grid = stride(from: 0.0, through: 1.0, by: 0.05).map { $0 }
        for s in grid {
            for u in grid {
                var previous = -1.0
                for tier in 0...12 {
                    let o = p(s, tier, u)
                    #expect(o >= previous - tolerance)
                    previous = o
                }
            }
        }
        for tier in [0, 3, 9] {
            for x in grid {
                var prevS = -1.0, prevU = -1.0
                for y in grid {
                    #expect(p(y, tier, x) >= prevS - tolerance); prevS = p(y, tier, x)
                    #expect(p(x, tier, y) >= prevU - tolerance); prevU = p(x, tier, y)
                }
            }
        }
        // Strictly increasing below the cap.
        #expect(p(1, 1, 1) > p(1, 0, 1))
        #expect(p(0.8, 3, 1) > p(0.5, 3, 1))
        #expect(p(1, 3, 0.8) > p(1, 3, 0.5))
    }

    @Test("Reduce Motion: reduceMotionOpacity·userStrength, independent of tier, never above 0.15")
    func reduceMotion() {
        for tier in [0, 2, 9, 100] {
            for strength in [0.2, 1, 7] {
                let full = ScreenFlashController.peakOpacity(for: FlashIntent(strength: strength, tier: tier),
                                                             userStrength: 1, reduceMotion: true)
                #expect(full == ScreenFlashController.reduceMotionOpacity)
                let half = ScreenFlashController.peakOpacity(for: FlashIntent(strength: strength, tier: tier),
                                                             userStrength: 0.5, reduceMotion: true)
                #expect(abs(half - 0.075) < tolerance)
                for user in [0.0, 0.3, 1, 5] {
                    let o = ScreenFlashController.peakOpacity(for: FlashIntent(strength: strength, tier: tier),
                                                              userStrength: user, reduceMotion: true)
                    #expect(o <= ScreenFlashController.reduceMotionOpacity)
                }
            }
        }
    }

    @Test("zero, negative and non-finite inputs give 0 or a capped value, never NaN")
    func degenerateInputs() {
        let bad: [Double] = [0, -1, -.infinity, .nan]
        for reduceMotion in [false, true] {
            for v in bad {
                #expect(ScreenFlashController.peakOpacity(for: FlashIntent(strength: v, tier: 5), userStrength: 1,
                                                          reduceMotion: reduceMotion) == 0)
                #expect(ScreenFlashController.peakOpacity(for: FlashIntent(strength: 1, tier: 5), userStrength: v,
                                                          reduceMotion: reduceMotion) == 0)
            }
            let inf = ScreenFlashController.peakOpacity(for: FlashIntent(strength: .infinity, tier: 5),
                                                        userStrength: 1, reduceMotion: reduceMotion)
            #expect(inf == 0)
        }
        // A negative tier counts as a plain hit (tier 0).
        #expect(abs(ScreenFlashController.peakOpacity(for: FlashIntent(strength: 1, tier: -4), userStrength: 1,
                                                      reduceMotion: false) - 0.25) < tolerance)
    }
}

@MainActor
@Suite("Flash rate limit")
struct FlashRateLimitTests {
    @Test("pure rule: nil allows; ≥ minInterval allows; closer is dropped")
    func pureRule() {
        #expect(ScreenFlashController.isAllowed(at: 5, lastFlash: nil, reduceMotion: false))
        #expect(ScreenFlashController.isAllowed(at: 5, lastFlash: nil, reduceMotion: true))
        #expect(!ScreenFlashController.isAllowed(at: 0.2, lastFlash: 0, reduceMotion: false))
        #expect(!ScreenFlashController.isAllowed(at: 0.339, lastFlash: 0, reduceMotion: false))
        #expect(ScreenFlashController.isAllowed(at: 0.34, lastFlash: 0, reduceMotion: false))
        #expect(ScreenFlashController.isAllowed(at: 1.34, lastFlash: 1.0, reduceMotion: false))
        #expect(ScreenFlashController.isAllowed(at: 0.4, lastFlash: 0, reduceMotion: false))
        // Clock running backwards or garbage never lets a flash through early.
        #expect(!ScreenFlashController.isAllowed(at: 0.9, lastFlash: 1.0, reduceMotion: false))
        #expect(!ScreenFlashController.isAllowed(at: .nan, lastFlash: 1.0, reduceMotion: false))
        #expect(!ScreenFlashController.isAllowed(at: 2, lastFlash: .nan, reduceMotion: false))
    }

    @Test("Reduce Motion waits for the whole fade")
    func reduceMotionInterval() {
        let fade = FlashEnvelope.reduceMotionFade.duration
        #expect(ScreenFlashController.minimumInterval(reduceMotion: false) == ScreenFlashController.minInterval)
        #expect(ScreenFlashController.minimumInterval(reduceMotion: true) == max(ScreenFlashController.minInterval, fade))
        #expect(!ScreenFlashController.isAllowed(at: 0.4, lastFlash: 0, reduceMotion: true))
        #expect(!ScreenFlashController.isAllowed(at: fade - 0.01, lastFlash: 0, reduceMotion: true))
        #expect(ScreenFlashController.isAllowed(at: fade, lastFlash: 0, reduceMotion: true))
    }

    @Test("flashes at 0, 0.2, 0.4 s → the second is dropped (not queued)")
    func plannedSequence() {
        let rig = FlashTestRig()
        let peaks = rig.flash(at: [0, 0.2, 0.4])
        #expect(peaks[0] > 0)
        #expect(peaks[1] == 0)
        #expect(peaks[2] > 0)
        #expect(rig.presenter.calls.count == 2)
        #expect(rig.controller.lastFlashTime == 100.4)
    }

    @Test("a dense stream never shows more than 3 flashes in any 1 s window")
    func atMostThreePerSecond() {
        for step in [0.01, 0.05, 0.1, 0.17, 0.2, 0.33, 0.34, 0.5] {
            let rig = FlashTestRig()
            let offsets = stride(from: 0.0, to: 6.0, by: step).map { $0 }
            let peaks = rig.flash(at: offsets)
            let shown = zip(offsets, peaks).filter { $0.1 > 0 }.map(\.0)
            #expect(!shown.isEmpty)
            for (i, t) in shown.enumerated() {
                #expect(shown[i...].prefix { $0 < t + 1.0 }.count <= 3)
                if i > 0 { #expect(t - shown[i - 1] >= ScreenFlashController.minInterval - 1e-9) }
            }
            // Dropped intents do not delay the next one: with 0.17 s steps every second intent shows.
            if step == 0.17 { #expect(shown.count == (offsets.count + 1) / 2) }
        }
    }

    @Test("an intent that shows nothing does not use up the slot")
    func zeroOpacityAndNoScreen() {
        let rig = FlashTestRig()
        rig.controller.userStrength = 0
        #expect(rig.flash(at: [0]) == [0])
        #expect(rig.presenter.calls.isEmpty)
        #expect(rig.controller.lastFlashTime == nil)

        rig.controller.userStrength = 1
        #expect(rig.flash(at: [0.05], FlashIntent(strength: 0, tier: 4)) == [0])
        #expect(rig.controller.lastFlashTime == nil)

        rig.presenter.hasScreen = false        // e.g. built-in only while the lid is closed
        #expect(rig.flash(at: [0.05]) == [0])
        #expect(rig.controller.lastFlashTime == nil)

        rig.presenter.hasScreen = true
        #expect(rig.flash(at: [0.05])[0] > 0)  // immediately allowed
        #expect(rig.presenter.calls.count == 1)
    }
}

@MainActor
@Suite("ScreenFlashController")
struct ScreenFlashControllerTests {
    @Test("defaults: userStrength = SlapModeSettings default, all screens")
    func defaults() {
        let real = ScreenFlashController()          // never asked to flash: no window is created
        #expect(real.userStrength == SlapModeSettings().comboFlashStrength)
        #expect(real.builtInOnly == false)
        real.cancel()                               // nothing to remove; must not crash
        let rig = FlashTestRig()
        #expect(rig.controller.userStrength == 0.6)
        #expect(rig.controller.lastFlashTime == nil)
    }

    @Test("userStrength is clamped to 0...1; non-finite becomes 0")
    func userStrengthClamp() {
        let rig = FlashTestRig()
        let c = rig.controller
        c.userStrength = 0.42; #expect(c.userStrength == 0.42)
        c.userStrength = 2; #expect(c.userStrength == 1)
        c.userStrength = -1; #expect(c.userStrength == 0)
        c.userStrength = .nan; #expect(c.userStrength == 0)
        c.userStrength = .infinity; #expect(c.userStrength == 0)
    }

    @Test("passes the peak, the envelope for the current Reduce Motion state and builtInOnly")
    func presenterArguments() {
        let rig = FlashTestRig()
        rig.controller.userStrength = 0.5
        let intent = FlashIntent(strength: 0.8, tier: 5)
        let p1 = rig.flash(at: [0], intent)[0]
        #expect(abs(p1 - 0.5 * 0.8 * 0.5) < tolerance)
        #expect(rig.presenter.calls.last == .init(peak: p1, envelope: .flash, builtInOnly: false))

        rig.controller.builtInOnly = true
        rig.reduceMotion = true
        let p2 = rig.flash(at: [1], intent)[0]
        #expect(abs(p2 - ScreenFlashController.reduceMotionOpacity * 0.5) < tolerance)
        #expect(rig.presenter.calls.last == .init(peak: p2, envelope: .reduceMotionFade, builtInOnly: true))

        // Reduce Motion read per flash: switching it off goes back to the normal flash.
        rig.reduceMotion = false
        rig.controller.builtInOnly = false
        _ = rig.flash(at: [1])
        #expect(rig.presenter.calls.last?.envelope == .flash)
        #expect(rig.presenter.calls.count == 3)
    }

    @Test("the return value is exactly peakOpacity for every shown intent")
    func returnValueMatchesPureFunction() {
        let rig = FlashTestRig()
        rig.controller.userStrength = 0.7
        for tier in 0...10 {
            let intent = FlashIntent(strength: Double(tier + 1) / 11, tier: tier)
            let shown = rig.flash(at: [0.5], intent)[0]
            #expect(shown == ScreenFlashController.peakOpacity(for: intent, userStrength: 0.7, reduceMotion: false))
            #expect(rig.presenter.calls.last?.peak == shown)
        }
    }

    @Test("cancel removes the flash windows but keeps the rate limit")
    func cancelKeepsRateLimit() {
        let rig = FlashTestRig()
        #expect(rig.flash(at: [0])[0] > 0)
        rig.controller.cancel()
        #expect(rig.presenter.dismissals == 1)
        #expect(rig.flash(at: [0.1]) == [0])       // cancel is no way around ≤ 3 per second
        #expect(rig.flash(at: [0.34])[0] > 0)
    }
}
