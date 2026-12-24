import Foundation
import Testing
@testable import SlapCore

@Suite("ImpactDetector — false positives")
struct DetectorRejectionTests {
    @Test("60 s of rest noise (σ ≈ 1 mg) gives no events", arguments: SensitivityPreset.allCases)
    func restNoise(preset: SensitivityPreset) {
        var s = Synth(seed: 1)
        let samples = s.trace(duration: 60)
        let d = ImpactDetector(config: .preset(preset))
        var events = samples.compactMap { d.process($0) }
        if let e = d.flush() { events.append(e) }
        #expect(events.isEmpty)
        #expect(d.currentThreshold == DetectorConfig.preset(preset).ampThreshold)   // floor + 7·dev ≪ amp
        #expect(d.lastLinearG < 0.01)
        #expect(d.noiseFloor > 0.0005 && d.noiseFloor < 0.005)
    }

    @Test("slow tilt (gravity rotated 60° over 2 s) gives no events", arguments: SensitivityPreset.allCases)
    func slowTilt(preset: SensitivityPreset) {
        var s = Synth(seed: 2)
        let ramp = s.trace(duration: 8, gravity: tilted { t in 60 * min(max((t - 2) / 2, 0), 1) })
        #expect(detect(ramp, preset).isEmpty)
        // Same rotation with a smooth (smoothstep) profile: peak rate 45°/s.
        let smooth = s.trace(duration: 8, gravity: tilted { t in
            let u = min(max((t - 2) / 2, 0), 1)
            return 60 * u * u * (3 - 2 * u)
        })
        #expect(detect(smooth, preset).isEmpty)
    }

    @Test("gravity re-converges after a tilt (no lock-up of the frozen estimate)")
    func tiltReconverges() {
        var s = Synth(seed: 3)
        let samples = s.trace(duration: 8, gravity: tilted { t in 60 * min(max((t - 2) / 2, 0), 1) })
        let d = ImpactDetector(config: .preset(.veryHigh))
        for x in samples { _ = d.process(x) }
        #expect(d.lastLinearG < 0.01)
    }

    @Test("quick tilt (45° in 0.05 / 0.1 / 0.2 s): at most one event, then recovery (no lock-up)",
          arguments: SensitivityPreset.allCases, [0.05, 0.1, 0.2])
    func quickTilt(preset: SensitivityPreset, seconds: Double) {
        var s = Synth(seed: 5)
        let samples = s.trace(duration: 10, gravity: tilted { t in 45 * min(max((t - 2) / seconds, 0), 1) })
        let d = ImpactDetector(config: .preset(preset))
        var events = 0
        for x in samples { if d.process(x) != nil { events += 1 } }
        // One tilt is one m ≥ threshold episode: even when the refractory period ends before the episode
        // counts as sustained, the same episode must not fire again.
        #expect(events <= 1)
        #expect(d.lastLinearG < 0.01)
    }

    @Test("after a quick tilt the detector still hears a slap; an unbounded gravity freeze would lock it up")
    func tiltThenSlap() {
        var s = Synth(seed: 8)
        let slapT = 6.0
        let samples = s.trace(duration: 10, gravity: tilted { t in 45 * min(max((t - 2) / 0.1, 0), 1) },
                              extra: impulses([Impulse(t0: slapT, amplitude: 1.0)]))
        let heard = { (e: ImpactEvent) in abs(e.time - (s.start + slapT)) < 0.01 }
        #expect(detect(samples, .veryHigh).filter(heard).count == 1)
        // With an unbounded freeze the estimate locks at the old gravity: |lin| stays at the tilt's chord,
        // the m ≥ threshold episode never ends, and the slap 4 s later is never reported.
        let locked = ImpactDetector(config: .preset(.veryHigh))
        locked.sustainedLimit = .infinity
        var lockedEvents = samples.compactMap { locked.process($0) }
        if let e = locked.flush() { lockedEvents.append(e) }
        #expect(locked.lastLinearG > 0.5)
        #expect(lockedEvents.filter(heard).isEmpty)
    }

    @Test("typing-like bursts (≈0.1 g, jerk ≈10 g/s) give no events",
          arguments: [SensitivityPreset.high, .medium, .low, .veryLow])
    func typing(preset: SensitivityPreset) {
        var s = Synth(seed: 4)
        var bumps: [Bump] = []
        var t = 1.0
        while t < 14 {
            let amp = 0.08 + 0.04 * s.uniform()             // 0.08...0.12 g
            let dir = SIMD3(0.5 * s.uniform() - 0.25, 0.5 * s.uniform() - 0.25, 1)
            bumps.append(Bump(tc: t, amplitude: amp, direction: dir))
            t += 0.08 + 0.12 * s.uniform()                  // 5–12 keys/s
        }
        let samples = s.trace(duration: 15) { t in bumps.reduce(SIMD3<Double>.zero) { $0 + $1.value(at: t) } }
        // Sanity: the synthetic bursts really are ≈0.1 g with jerk around 10 g/s.
        let probe = ImpactDetector(config: .preset(.veryLow))
        var maxM = 0.0, maxJ = 0.0
        for x in samples { _ = probe.process(x); if x.t - samples[0].t > 0.5 { maxM = max(maxM, probe.lastLinearG); maxJ = max(maxJ, probe.lastJerk) } }
        #expect(maxM > 0.08 && maxM < 0.16)
        #expect(maxJ > 6 && maxJ < 30)
        #expect(detect(samples, preset).isEmpty)
    }
    // .veryHigh is left out above on purpose: its ampThreshold (0.15 g) sits inside the 0.08–0.16 g burst
    // range, so those bursts are rejected by the jerk gate alone, which jerkGate below covers for every preset.

    @Test("slow knocks above ampThreshold but below the jerk threshold give no events (jerk gate)",
          arguments: SensitivityPreset.allCases)
    func jerkGate(preset: SensitivityPreset) {
        let c = DetectorConfig.preset(preset)
        let amp = (c.ampThreshold + c.hardThreshold) / 2    // between the two amplitude thresholds
        var s = Synth(seed: 6)
        let bumps = stride(from: 1.0, to: 9.0, by: 1.0).map { Bump(tc: $0, amplitude: amp, sigma: 0.04) }
        let samples = s.trace(duration: 10) { t in bumps.reduce(SIMD3<Double>.zero) { $0 + $1.value(at: t) } }
        // Sanity: the bumps cross ampThreshold while their jerk stays below jerkThreshold.
        let probe = ImpactDetector(config: c)
        var maxM = 0.0, maxJ = 0.0
        for x in samples { _ = probe.process(x); if x.t - samples[0].t > 0.5 { maxM = max(maxM, probe.lastLinearG); maxJ = max(maxJ, probe.lastJerk) } }
        #expect(maxM > c.ampThreshold && maxM < c.hardThreshold)
        #expect(maxJ < c.jerkThreshold)
        #expect(detect(samples, preset).isEmpty)
    }

    @Test("heavy broadband vibration raises the adaptive threshold above ampThreshold")
    func adaptiveThreshold() {
        var s = Synth(seed: 7)
        s.noise = 0.06                                      // 60 mg per axis, e.g. a vibrating surface
        let samples = s.trace(duration: 8)
        let c = DetectorConfig.preset(.high)
        let d = ImpactDetector(config: c)
        for x in samples { _ = d.process(x) }
        // |noise| is Maxwell-distributed: mean ≈ 1.6 σ, so floor ≈ 0.096 g and floor + 7·dev ≈ 0.32 g.
        #expect(d.noiseFloor > 0.08 && d.noiseFloor < 0.12)
        #expect(d.currentThreshold > c.ampThreshold * 1.15)
    }
}

@Suite("ImpactDetector — hits")
struct DetectorHitTests {
    @Test("0.8 g damped 150 Hz slap → exactly one .slap, peak within 15 %",
          arguments: [SensitivityPreset.veryHigh, .high, .medium, .low])
    func slap(preset: SensitivityPreset) throws {
        var s = Synth(seed: 10)
        let samples = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.5, amplitude: 0.8)]))
        let events = detect(samples, preset)
        try #require(events.count == 1)
        let e = events[0]
        #expect(e.tier == .slap)
        #expect(abs(e.peakG - 0.8) <= 0.8 * 0.15)
        #expect(abs(e.time - (s.start + 1.5)) < 0.003)
        let c = DetectorConfig.preset(preset)
        #expect(e.peakJerk >= c.jerkThreshold)
        let expected = min(max((e.peakG - c.ampThreshold) / (c.intensityCeiling - c.ampThreshold), 0), 1)
        #expect(abs(e.intensity - expected) < 1e-12)
    }

    @Test("a slap with a 5 ms rise triggers on its rising edge; the peak hold reports the true peak and tier",
          arguments: [SensitivityPreset.veryHigh, .high])
    func peakHoldOnRisingEdge(preset: SensitivityPreset) throws {
        var s = Synth(seed: 17)
        let samples = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.5, amplitude: 0.8, rise: 0.005)]))
        let d = ImpactDetector(config: .preset(preset))
        var mAtTrigger: Double?
        var events: [ImpactEvent] = []
        for x in samples {
            let pending = d.isImpactPending
            if let e = d.process(x) { events.append(e) }
            if !pending && d.isImpactPending { mAtTrigger = d.lastLinearG }
        }
        if let e = d.flush() { events.append(e) }
        try #require(events.count == 1)
        let trigger = try #require(mAtTrigger)
        #expect(trigger < 0.5)                              // a .tap if the trigger sample were reported
        let e = events[0]
        #expect(abs(e.peakG - 0.8) < 0.05)
        #expect(e.tier == .slap)
        let c = DetectorConfig.preset(preset)
        #expect(abs(e.intensity - (e.peakG - c.ampThreshold) / (c.intensityCeiling - c.ampThreshold)) < 1e-12)
    }

    @Test("a 0.8 g slap is below every threshold of .veryLow")
    func slapVeryLow() {
        var s = Synth(seed: 11)
        let samples = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.5, amplitude: 0.8)]))
        #expect(detect(samples, .veryLow).isEmpty)
    }

    @Test("2.0 g hit → .punch at full intensity", arguments: [SensitivityPreset.high, .medium, .veryLow])
    func punch(preset: SensitivityPreset) throws {
        var s = Synth(seed: 12)
        let samples = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.2, amplitude: 2.0, frequency: 120)]))
        let events = detect(samples, preset)
        try #require(events.count == 1)
        #expect(events[0].tier == .punch)
        #expect(abs(events[0].peakG - 2.0) < 0.3)
        #expect(events[0].intensity == 1)
    }

    @Test("0.3 g sharp tap at .veryHigh → .tap; ignored at .medium")
    func tap() throws {
        var s = Synth(seed: 13)
        let samples = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.0, amplitude: 0.3, frequency: 220, decay: 0.008)]))
        let events = detect(samples, .veryHigh)
        try #require(events.count == 1)
        #expect(events[0].tier == .tap)
        #expect(abs(events[0].peakG - 0.3) < 0.05)
        #expect(detect(samples, .medium).isEmpty)
    }

    @Test("two slaps 100 ms apart → one event (refractory); 400 ms apart → two")
    func refractory() {
        var s = Synth(seed: 14)
        let close = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.0, amplitude: 0.8), Impulse(t0: 1.1, amplitude: 0.8)]))
        #expect(detect(close, .high).count == 1)
        let apart = s.trace(duration: 3, extra: impulses([Impulse(t0: 1.0, amplitude: 0.8), Impulse(t0: 1.4, amplitude: 0.8)]))
        let events = detect(apart, .high)
        #expect(events.count == 2)
        if events.count == 2 { #expect(abs(events[1].time - events[0].time - 0.4) < 0.003) }
    }

    @Test("the event is emitted when the peak-hold window closes, not at the trigger")
    func emissionTiming() throws {
        var s = Synth(seed: 15)
        let samples = s.trace(duration: 2, extra: impulses([Impulse(t0: 1.0, amplitude: 0.8)]))
        let d = ImpactDetector(config: .preset(.high))
        var emittedAt: Double?
        var event: ImpactEvent?
        for x in samples { if let e = d.process(x) { emittedAt = x.t; event = e } }
        let e = try #require(event)
        let at = try #require(emittedAt)
        #expect(abs(at - e.time - 0.05) < 0.002)
    }

    @Test("flush() closes a window still open at the end of the input")
    func flush() {
        var s = Synth(seed: 16)
        let samples = s.trace(duration: 1.01, extra: impulses([Impulse(t0: 1.0, amplitude: 0.8)]))
        let d = ImpactDetector(config: .preset(.high))
        #expect(samples.compactMap { d.process($0) }.isEmpty)
        #expect(d.isImpactPending)
        #expect(d.flush()?.tier == .slap)
        #expect(d.flush() == nil)
    }
}

@Suite("ImpactDetector — timing robustness")
struct DetectorTimingTests {
    @Test("no triggers during warm-up after the first sample and after reset()")
    func warmup() {
        var s = Synth(seed: 20)
        let early = s.trace(duration: 2, extra: impulses([Impulse(t0: 0.15, amplitude: 0.8)]))
        #expect(detect(early, .high).isEmpty)
        let later = s.trace(duration: 2, extra: impulses([Impulse(t0: 0.6, amplitude: 0.8)]))
        #expect(detect(later, .high).count == 1)

        // reset() mid-stream restarts the warm-up.
        let stream = s.trace(duration: 4, extra: impulses([Impulse(t0: 2.1, amplitude: 0.8)]))
        let d = ImpactDetector(config: .preset(.high))
        var events: [ImpactEvent] = []
        for x in stream {
            if abs(x.t - (s.start + 2.0)) < 1e-6 { d.reset(); #expect(d.isWarmingUp) }
            if let e = d.process(x) { events.append(e) }
        }
        #expect(events.isEmpty)
    }

    @Test("batched delivery (8 per 10 ms, regularised timestamps) gives the same result as per-sample")
    func batched() throws {
        // Per-sample: true sample times 1244 µs apart with jitter (first session after boot).
        var a = Synth(seed: 21)
        a.rate = 1 / 0.001244
        a.timestampJitter = 0.000_02
        let onGrid = Double(1206) / a.rate                  // impulse onset on a sample, as in the batched trace
        let perSample = a.trace(duration: 3, extra: impulses([Impulse(t0: onGrid, amplitude: 0.8)]))
        // Batched: identical signal model, timestamps regularised to 1250 µs with a small correction at
        // every 8-sample batch boundary; samples are handed over in bursts of 8.
        var b = Synth(seed: 21)
        b.rate = 800
        var batched = b.trace(duration: 3, extra: impulses([Impulse(t0: 1.5, amplitude: 0.8)]))
        for i in batched.indices where i % 8 == 0 && i > 0 { batched[i].t += 0.000_05 }
        let ea = detect(perSample, .high)
        let d = ImpactDetector(config: .preset(.high))
        var eb: [ImpactEvent] = []
        for chunk in stride(from: 0, to: batched.count, by: 8) {
            for x in batched[chunk..<min(chunk + 8, batched.count)] { if let e = d.process(x) { eb.append(e) } }
        }
        try #require(ea.count == 1)
        try #require(eb.count == 1)
        #expect(ea[0].tier == eb[0].tier)
        #expect(abs(ea[0].peakG - eb[0].peakG) < 0.05)
        #expect(abs(ea[0].time - eb[0].time) < 0.003)
        // Chunked feeding is exactly per-sample feeding.
        #expect(eb == detect(batched, .high))
    }

    @Test("a 200 ms stall is a discontinuity: no jerk across it, gravity kept, no event")
    func shortGap() {
        var s = Synth(seed: 22)
        var samples = s.trace(duration: 6, extra: impulses([Impulse(t0: 4.5, amplitude: 0.8)]))
        samples.removeAll { $0.t > s.start + 2.0 && $0.t < s.start + 2.2 }
        let d = ImpactDetector(config: .preset(.veryHigh))
        var events: [ImpactEvent] = []
        var jerkAfterGap: Double?
        var previous: Double?
        for x in samples {
            if let e = d.process(x) { events.append(e) }
            if let p = previous, x.t - p > 0.1 { jerkAfterGap = d.lastJerk }
            previous = x.t
        }
        #expect(jerkAfterGap == 0)
        #expect(events.count == 1)                   // the slap after the gap is still detected
        #expect(events.first?.tier == .slap)
    }

    @Test("a long stall (system sleep) with a new orientation restarts instead of firing")
    func longGapNewOrientation() {
        var s = Synth(seed: 23)
        let before = s.trace(duration: 3)
        s.start += 10                                       // 7 s without samples
        let after = s.trace(duration: 3, gravity: tilted { _ in 45 })
        #expect(detect(before + after, .veryHigh).isEmpty)
        // A 0.5 s stall keeps gravity (brief: keep gravity across gaps); the same orientation stays quiet.
        var q = Synth(seed: 24)
        let a1 = q.trace(duration: 3)
        q.start += 3.5
        let a2 = q.trace(duration: 3)
        #expect(detect(a1 + a2, .veryHigh).isEmpty)
    }

    @Test("non-finite samples are ignored")
    func nonFinite() {
        var s = Synth(seed: 25)
        var samples = s.trace(duration: 2)
        samples[1000].x = .nan
        samples[1200].z = .infinity
        #expect(detect(samples, .veryHigh).isEmpty)
    }

    @Test("duplicate timestamps do not create jerk spikes")
    func duplicateTimestamps() {
        var s = Synth(seed: 26)
        var samples = s.trace(duration: 3)
        for i in stride(from: 500, to: samples.count, by: 97) { samples[i].t = samples[i - 1].t }
        #expect(detect(samples, .veryHigh).isEmpty)
    }

    @Test("gravity stays frozen through an impact, so the meter returns to the noise level afterwards")
    func frozenDuringImpact() {
        var s = Synth(seed: 27)
        // A hit with a strong one-sided (DC) component would leak into an unfrozen gravity estimate.
        let push = { (t: Double) -> SIMD3<Double> in
            (t >= 1.0 && t < 1.04) ? SIMD3(0, 0, 1.2) : .zero
        }
        let samples = s.trace(duration: 2, extra: { t in push(t) + impulses([Impulse(t0: 1.0, amplitude: 0.6)])(t) })
        let d = ImpactDetector(config: .preset(.high))
        var events: [ImpactEvent] = []
        var meterAfter = 1.0
        for x in samples {
            if let e = d.process(x) { events.append(e) }
            if abs(x.t - (s.start + 1.3)) < 0.0006 { meterAfter = d.lastLinearG }
        }
        #expect(events.count == 1)
        #expect(meterAfter < 0.01)
    }
}
