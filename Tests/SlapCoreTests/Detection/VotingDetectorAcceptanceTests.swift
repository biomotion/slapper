// Acceptance for the vote engine: on synthetic traces at 100/400/800 Hz,
// slaps ≥ 95 % detected, typing and rest 0 false triggers. Plus the other scenes of the plan: series, tilt,
// steady vibration, and the same physical hits at different rates.
import Foundation
import Testing
@testable import SlapCore

private typealias DT = DetectionTraces

private let rates: [Double] = [100, 400, 800]
private let sliders: [Double] = [0, 0.25, 0.5, 0.75, 1]

private func seed(_ parts: Double...) -> UInt64 {
    parts.reduce(UInt64(0x5EED)) { ($0 &* 1_000_003) &+ UInt64(($1 * 1000).rounded()) }
}

private func threshold(_ slider: Double) -> Double { SensitivityScale.votingConfig(slider: slider).minAmplitude }

@Suite("VotingImpactDetector — acceptance on synthetic traces")
struct VotingDetectorAcceptanceTests {
    @Test("slaps 2.5–20× the threshold: ≥ 95 % found, no extra triggers", arguments: rates, sliders)
    func slapsDetected(rate: Double, slider: Double) {
        let thr = threshold(slider)
        var g = DT.Generator(seed: seed(1, rate, slider), rate: rate)
        let hits = g.slaps(count: 40, first: 2, spacing: 1.2...2.0, amplitude: (2.5 * thr)...(20 * thr))
        let sig = DT.signal(hits)
        let samples = g.trace(duration: 2 + 40 * 2.0 + 1, extra: sig.extra, active: sig.active)
        let events = DT.vote(samples, slider: slider)
        let score = DT.score(events, hits: hits, start: g.start)
        #expect(score.found >= 38, "found \(score.found)/40")
        #expect(score.extra == 0)
        for e in events {
            #expect(e.peakG >= thr)
            #expect((0...1).contains(e.intensity))
        }
    }

    @Test("every hit whose sampled HPF peak clears the threshold is found; hits clearly below never fire",
          arguments: rates)
    func completeness(rate: Double) {
        let slider = 0.25, thr = threshold(slider)
        var g = DT.Generator(seed: seed(2, rate), rate: rate)
        // Amplitudes straddle the threshold, and thumps up to 45 Hz lose amplitude at 100 Hz: the sampled peak,
        // not the nominal amplitude, decides whether a hit is detectable.
        let hits = g.slaps(count: 60, first: 2, spacing: 1.2...1.8, amplitude: (0.4 * thr)...(8 * thr), thumpHz: 15...45)
        let sig = DT.signal(hits)
        let samples = g.trace(duration: 2 + 60 * 1.8 + 1, extra: sig.extra, active: sig.active)
        let events = DT.vote(samples, slider: slider)
        let peaks = DT.sampledPeaks(samples, hits: hits, start: g.start)
        var strong = 0, strongFound = 0, weakFound = 0
        for (h, p) in zip(hits, peaks) {
            let found = DT.score(events, hits: [h], start: g.start).found == 1
            if p >= 1.15 * thr { strong += 1; if found { strongFound += 1 } }
            if p < 0.85 * thr, found { weakFound += 1 }
        }
        #expect(strong >= 20)
        #expect(strongFound == strong, "\(strongFound)/\(strong) hits above threshold found")
        #expect(weakFound == 0)
    }

    @Test("a series of slaps 0.25–0.4 s apart (連拍): ≥ 95 % found, each once", arguments: rates)
    func rapidSeries(rate: Double) {
        let thr = threshold(0.25)
        var g = DT.Generator(seed: seed(3, rate), rate: rate)
        var hits: [DT.Hit] = []
        for burst in 0..<4 {
            hits += g.slaps(count: 10, first: 2 + Double(burst) * 6, spacing: 0.25...0.4, amplitude: (3 * thr)...(15 * thr))
        }
        let sig = DT.signal(hits)
        let samples = g.trace(duration: 27, extra: sig.extra, active: sig.active)
        let score = DT.score(DT.vote(samples), hits: hits, start: g.start)
        #expect(score.found >= 38, "found \(score.found)/40")
        #expect(score.extra == 0)
    }

    @Test("60 s of normal typing (knocks 3–12 mg): no trigger at any slider", arguments: rates, sliders)
    func normalTyping(rate: Double, slider: Double) {
        var g = DT.Generator(seed: seed(4, rate), rate: rate)
        let keys = g.typing(first: 1, duration: 60, amplitude: 0.003...0.012)
        let sig = DT.signal(keys)
        let samples = g.trace(duration: 62, extra: sig.extra, active: sig.active)
        #expect(keys.count > 200)
        #expect(DT.vote(samples, slider: slider).isEmpty)
    }

    @Test("60 s of hard typing (knocks 10–35 mg): no trigger from the default slider up", arguments: rates, [0.25, 0.5, 0.75, 1])
    func hardTyping(rate: Double, slider: Double) {
        var g = DT.Generator(seed: seed(5, rate), rate: rate)
        let keys = g.typing(first: 1, duration: 60, amplitude: 0.01...0.035)
        let sig = DT.signal(keys)
        let samples = g.trace(duration: 62, extra: sig.extra, active: sig.active)
        #expect(DT.vote(samples, slider: slider).isEmpty)
    }

    @Test("most sensitive end (0.02 g): hard typing crosses the threshold, but every such trigger is below the typing gate's override",
          arguments: rates)
    func hardTypingAtMaxSensitivity(rate: Double) {
        // SlapMac's FAQ: typing does not trigger "unless you crank the sensitivity to max". Here the knocks exceed
        // 0.02 g, so separating them is the job of the app's typing gate (HID input within 80 ms, peak < 0.5 g).
        var g = DT.Generator(seed: seed(5, rate), rate: rate)
        let keys = g.typing(first: 1, duration: 60, amplitude: 0.01...0.035)
        let sig = DT.signal(keys)
        let samples = g.trace(duration: 62, extra: sig.extra, active: sig.active)
        let events = DT.vote(samples, slider: 0)
        let gate = ImpactGate()
        let typing = DetectorContext(secondsSinceHIDInput: 0.02, ownPlaybackActive: false)
        for e in events {
            #expect(e.peakG < gate.config.typingOverrideG)
            #expect(gate.evaluate(e, context: typing, detector: .preset(.veryHigh)) == .reject("typing"))
        }
    }

    @Test("120 s of rest noise: no trigger even at the most sensitive slider", arguments: rates)
    func rest(rate: Double) {
        var g = DT.Generator(seed: seed(6, rate), rate: rate)
        let samples = g.trace(duration: 120)
        let d = VotingImpactDetector(config: SensitivityScale.votingConfig(slider: 0))
        #expect(DT.run(d, samples).isEmpty)
        #expect(d.lastLinearG < 0.01)
        #expect(!d.isWarmingUp)
        #expect(abs(d.estimatedRateHz - rate) < rate * 0.01)
    }

    @Test("slaps in the middle of hard typing are still found, and typing adds nothing", arguments: rates)
    func slapsWhileTyping(rate: Double) {
        let thr = threshold(0.25)
        var g = DT.Generator(seed: seed(7, rate), rate: rate)
        let keys = g.typing(first: 1, duration: 30, amplitude: 0.01...0.035)
        let hits = g.slaps(count: 12, first: 2, spacing: 2.0...2.5, amplitude: (3 * thr)...(15 * thr))
        let k = DT.signal(keys), h = DT.signal(hits)
        let samples = g.trace(duration: 32, extra: { k.extra($0) + h.extra($0) }, active: { k.active($0) || h.active($0) })
        let score = DT.score(DT.vote(samples), hits: hits, start: g.start)
        #expect(score.found >= 12)
        #expect(score.extra == 0)
    }

    @Test("steady 0.1 g vibration: at most a few triggers at its onset, then none; a slap on top is found",
          arguments: rates)
    func steadyVibration(rate: Double) {
        // 0.1 g is twice the default threshold (a speaker playing loud, a car); 80 Hz, or 30 Hz at 100 Hz.
        var g = DT.Generator(seed: seed(8, rate), rate: rate)
        let f = rate >= 400 ? 80.0 : 30.0
        let hit = DT.Hit(t0: 14, thump: 0.8, thumpHz: 22, ring: 0.5)
        let dir = SIMD3<Double>(0.1, 0.2, 0.97)
        let samples = g.trace(duration: 24, extra: { t in
            let v = (t >= 2 && t < 22) ? 0.1 * sin(2 * .pi * f * (t - 2)) : 0
            return dir * v + hit.value(at: t)
        })
        let times = DT.vote(samples).map { $0.time - g.start }
        #expect(times.filter { $0 >= 2 && $0 < 3.5 }.count <= 3, "\(times)")
        #expect(times.filter { $0 >= 3.5 && $0 < 13.9 }.isEmpty, "\(times)")
        #expect(times.filter { $0 >= 13.99 && $0 <= 14.06 }.count == 1, "\(times)")
        #expect(times.filter { $0 > 14.06 }.isEmpty, "\(times)")
    }

    @Test("slow tilts (up to 60° over 2 s) never trigger at the default slider", arguments: rates)
    func slowTilts(rate: Double) {
        for (deg, secs) in [(10.0, 1.0), (20.0, 2.0), (30.0, 2.0), (60.0, 2.0)] {
            var g = DT.Generator(seed: seed(9, rate, deg), rate: rate)
            let samples = g.trace(duration: 8, gravity: DT.tilted(DT.ramp(deg, from: 2, seconds: secs)))
            let d = VotingImpactDetector(config: SensitivityScale.votingConfig(slider: 0.25))
            #expect(DT.run(d, samples).isEmpty, "\(deg)° in \(secs) s")
            #expect(d.lastLinearG < 0.01)
        }
    }

    @Test("a quick tilt (45° in 0.1 / 0.3 s) fires at most once, then a slap is still heard (no lock-up)",
          arguments: rates, [0.1, 0.3])
    func quickTilt(rate: Double, seconds: Double) {
        let thr = threshold(0.25)
        var g = DT.Generator(seed: seed(10, rate, seconds), rate: rate)
        let hit = DT.Hit(t0: 6, thump: 6 * thr, thumpHz: 20, ring: 3 * thr)
        let sig = DT.signal([hit])
        let samples = g.trace(duration: 9, gravity: DT.tilted(DT.ramp(45, from: 2, seconds: seconds)),
                              extra: sig.extra, active: sig.active)
        let d = VotingImpactDetector(config: SensitivityScale.votingConfig(slider: 0.25))
        let events = DT.run(d, samples)
        let tilt = events.filter { $0.time - g.start < 5 }
        #expect(tilt.count <= 1)
        #expect(DT.score(events, hits: [hit], start: g.start).found == 1)
        #expect(d.lastLinearG < 0.01)
    }

    @Test("the same physical slaps at 100, 400 and 800 Hz give the same hits at nearly the same times")
    func rateIndependence() {
        let thr = threshold(0.25)
        var plan = DT.Generator(seed: 99, rate: 800)
        let hits = plan.slaps(count: 20, first: 2, spacing: 1.0...1.5, amplitude: (4 * thr)...(15 * thr), thumpHz: 15...25)
        let sig = DT.signal(hits)
        var times: [[Double]] = []
        for rate in rates {
            var g = DT.Generator(seed: seed(11, rate), rate: rate)
            let events = DT.vote(g.trace(duration: 2 + 20 * 1.5 + 1, extra: sig.extra, active: sig.active))
            #expect(DT.score(events, hits: hits, start: g.start).found == 20, "rate \(rate)")
            times.append(events.map { $0.time - g.start })
        }
        #expect(times.allSatisfy { $0.count == 20 })
        if times.allSatisfy({ $0.count == 20 }) {
            for k in 0..<20 {
                // A 100 Hz sample averages the 10 ms before it and the threshold may be crossed one sample
                // later on the coarser grid: up to two 100 Hz steps. 400 and 800 Hz agree within ~2 ms.
                let ts = times.map { $0[k] }
                #expect(ts.max()! - ts.min()! <= 0.021, "hit \(k): \(ts)")
                #expect(abs(ts[1] - ts[2]) <= 0.006, "hit \(k): \(ts)")
            }
        }
    }
}
