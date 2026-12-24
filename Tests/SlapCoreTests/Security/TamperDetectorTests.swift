// TamperDetectorTests.swift — TamperConfig's geometric sensitivity mapping and TamperDetector on synthetic
// 50/100/800 Hz traces (1 mg noise, the measured resting floor is 0.6 mg): rest → nothing (also with drift,
// jitter and bursts), a light push, a slow 5° tilt, the hinge (4° no, 6° yes, both directions), the settle
// window and its baselines, at most one reason per 0.5 s (accelerometer and lid together), gaps, garbage input,
// and monotonicity in sensitivity and push strength.
import Foundation
import Testing
@testable import SlapCore

private let t0 = 1000.0

@Suite("TamperConfig")
struct TamperConfigTests {
    @Test("sensitivity 0/1 hit the documented ends exactly; the middle is the geometric mean")
    func ends() {
        let least = TamperConfig(sensitivity: 0), most = TamperConfig(sensitivity: 1)
        #expect(least.linearG == 0.25 && least.tiltDegrees == 20)
        #expect(most.linearG == 0.02 && most.tiltDegrees == 3)
        let mid = TamperConfig(sensitivity: 0.5)
        #expect(abs(mid.linearG - (0.25 * 0.02).squareRoot()) < 1e-12)
        #expect(abs(mid.tiltDegrees - (20.0 * 3).squareRoot()) < 1e-12)
        // Geometric: equal sensitivity steps are equal ratios.
        let q = TamperConfig(sensitivity: 0.25), tq = TamperConfig(sensitivity: 0.75)
        #expect(abs(q.linearG / least.linearG - mid.linearG / q.linearG) < 1e-12)
        #expect(abs(tq.tiltDegrees / mid.tiltDegrees - most.tiltDegrees / tq.tiltDegrees) < 1e-12)
        #expect(least.lidDegrees == 5 && least.settle == 2 && least.minInterval == 0.5 && least.lidEnabled)
    }

    @Test("both thresholds fall strictly with sensitivity; out-of-range and NaN are clamped / defaulted")
    func monotonicAndClamped() {
        let grid = (0...20).map { TamperConfig(sensitivity: Double($0) / 20) }
        for (a, b) in zip(grid, grid.dropFirst()) {
            #expect(b.linearG < a.linearG && b.tiltDegrees < a.tiltDegrees)
        }
        #expect(TamperConfig(sensitivity: -3) == TamperConfig(sensitivity: 0))
        #expect(TamperConfig(sensitivity: 7) == TamperConfig(sensitivity: 1))
        #expect(TamperConfig(sensitivity: .nan) == TamperConfig(sensitivity: AntiTheftSettings().sensitivity))
        #expect(TamperConfig(sensitivity: .infinity) == TamperConfig(sensitivity: 0.5))
    }

    @Test("init(settings:) maps the Anti-Theft sensitivity and the lid switch")
    func fromSettings() {
        var s = AntiTheftSettings()
        s.sensitivity = 0.8
        s.lidTriggers = false
        let c = TamperConfig(settings: s)
        #expect(c.linearG == TamperConfig(sensitivity: 0.8).linearG && !c.lidEnabled)
        #expect(TamperConfig(settings: AntiTheftSettings()).lidEnabled)
    }
}

@Suite("TamperDetector accelerometer")
struct TamperDetectorMotionTests {
    @Test("rest: 2 minutes of 1 mg noise never trigger, even at the most sensitive setting (50/100/800 Hz)")
    func rest() {
        for rate in [50.0, 100, 800] {
            var d = secDetector(sensitivity: 1)
            let fired = secDetect(&d, secTrace(duration: 120, rate: rate, seed: UInt64(rate)))
            #expect(fired.isEmpty, "\(rate) Hz: \(fired.map(\.reason))")
        }
        // Heavier noise (3 mg) at the default sensitivity, and a slow 4 mg bias drift at the most sensitive one.
        var noisy = secDetector(sensitivity: 0.5)
        #expect(secDetect(&noisy, secTrace(duration: 60, noise: 0.003, seed: 11)).isEmpty)
        var drift = secDetector(sensitivity: 1)
        let drifting = secTrace(duration: 120, seed: 12, gravity: { t in restGravity + SIMD3(0.004 * t / 120, 0, 0) })
        #expect(secDetect(&drift, drifting).isEmpty)
    }

    @Test("rest with timestamp jitter (±1 ms) and bursts (4 samples on one timestamp) stays quiet")
    func jitterAndBursts() {
        var jittered = Synth(seed: 21)
        jittered.rate = 100; jittered.start = t0; jittered.timestampJitter = 0.001
        var d = secDetector(sensitivity: 1)
        #expect(secDetect(&d, jittered.trace(duration: 60)).isEmpty)
        // Bursts: groups of 4 samples delivered with the group's last timestamp.
        var bursty = secTrace(duration: 60, rate: 100, seed: 22)
        for i in bursty.indices { bursty[i].t = bursty[min(i | 3, bursty.count - 1)].t }
        var b = secDetector(sensitivity: 1)
        #expect(secDetect(&b, bursty).isEmpty)
        // …and a push still triggers through the bursts.
        var pushed = secTrace(duration: 8, rate: 100, seed: 23, extra: SecPush(t0: 5, amplitude: 0.1).value)
        for i in pushed.indices { pushed[i].t = pushed[min(i | 3, pushed.count - 1)].t }
        var p = secDetector(sensitivity: 0.5)
        #expect(secDetect(&p, pushed).count == 1)
    }

    @Test("a light push (0.1 g, 0.3 s) triggers at the default sensitivity within the push, at 50/100/800 Hz")
    func lightPush() {
        for rate in [50.0, 100, 800] {
            var d = secDetector(sensitivity: 0.5)
            let fired = secDetect(&d, secTrace(duration: 8, rate: rate, seed: 31, extra: SecPush(t0: 5, amplitude: 0.1).value))
            #expect(fired.count == 1, "\(rate) Hz: \(fired.map(\.reason))")
            guard let f = fired.first else { continue }
            #expect(f.t >= t0 + 5 && f.t <= t0 + 5.3, "\(rate) Hz: fired at \(f.t - t0)")
            let g = f.reason.secLinearG ?? 0
            #expect(g >= TamperConfig(sensitivity: 0.5).linearG && g < 0.1, "\(rate) Hz: \(f.reason)")
            #expect((f.reason.secTilt ?? 99) < 1, "\(rate) Hz: \(f.reason)")
        }
        // The least sensitive setting needs a real shove (≥ 0.25 g after filtering).
        var dull = secDetector(sensitivity: 0)
        #expect(secDetect(&dull, secTrace(duration: 8, seed: 32, extra: SecPush(t0: 5, amplitude: 0.2).value)).isEmpty)
        var shove = secDetector(sensitivity: 0)
        #expect(secDetect(&shove, secTrace(duration: 8, seed: 33, extra: SecPush(t0: 5, amplitude: 0.35).value)).count == 1)
    }

    @Test("monotonic: a push that triggers keeps triggering at higher sensitivity and with more force")
    func monotonic() {
        let sens = [0.0, 0.25, 0.5, 0.75, 1]
        let amps = [0.01, 0.025, 0.05, 0.1, 0.2, 0.4]
        var fires: [[Bool]] = []
        for (i, a) in amps.enumerated() {
            fires.append(sens.map { s in
                var d = secDetector(sensitivity: s)
                return !secDetect(&d, secTrace(duration: 7, seed: 40 + UInt64(i), extra: SecPush(t0: 5, amplitude: a).value)).isEmpty
            })
        }
        for (i, row) in fires.enumerated() {
            for j in 1..<row.count { #expect(!row[j - 1] || row[j], "amp \(amps[i]): \(row)") }
            if i > 0 { for j in row.indices { #expect(!fires[i - 1][j] || row[j], "s \(sens[j]): \(fires)") } }
        }
        #expect(fires.first == [false, false, false, false, false], "1 cg is below every threshold: \(fires)")
        #expect(fires.last == [true, true, true, true, true], "\(fires)")
    }

    @Test("a slow 5° tilt (0.5°/s) triggers on the tilt at sensitivity ≥ 0.75, not at the default 7.7°")
    func slowTilt() {
        let trace = { (seed: UInt64) in
            secTrace(duration: 25, seed: seed, gravity: tilted(secKeys([(5, 0), (15, 5)])))
        }
        var mid = secDetector(sensitivity: 0.5)
        #expect(secDetect(&mid, trace(51)).isEmpty)
        for s in [0.8, 1.0] {
            var d = secDetector(sensitivity: s)
            let fired = secDetect(&d, trace(52))
            let c = TamperConfig(sensitivity: s)
            #expect(fired.count == 1, "s \(s): \(fired.map(\.reason))")
            guard let f = fired.first else { continue }
            let tilt = f.reason.secTilt ?? 0
            #expect(tilt >= c.tiltDegrees && tilt < c.tiltDegrees + 0.2, "s \(s): \(f.reason)")
            #expect((f.reason.secLinearG ?? 1) < c.linearG, "tilt-driven, not linear: \(f.reason)")
        }
    }

    @Test("a tilt held in its new position is reported a few times while moving, then never again")
    func heldTilt() {
        var d = secDetector(sensitivity: 1)
        let fired = secDetect(&d, secTrace(duration: 40, seed: 61, gravity: tilted(secKeys([(5, 0), (7, 10)]))))
        #expect(!fired.isEmpty && fired.count <= 10, "\(fired.map { ($0.t - t0, $0.reason) })")
        #expect(fired.allSatisfy { $0.t < t0 + 15 }, "\(fired.map { $0.t - t0 })")
    }

    @Test("at most one reason per 0.5 s while someone keeps handling the Mac")
    func rateLimit() {
        var d = secDetector(sensitivity: 0.5)
        let fired = secDetect(&d, secTrace(duration: 9, seed: 71, extra: SecShake(t0: 5, t1: 8, amplitude: 0.3).value))
        #expect(fired.count >= 5 && fired.count <= 7, "\(fired.map { $0.t - t0 })")
        for (a, b) in zip(fired, fired.dropFirst()) { #expect(b.t - a.t >= 0.5 - 1e-9) }
        // A longer refractory is honoured too.
        var slow = TamperDetector(config: { var c = TamperConfig(sensitivity: 0.5); c.minInterval = 1.5; return c }())
        slow.rebaseline(at: t0)
        let few = secDetect(&slow, secTrace(duration: 9, seed: 71, extra: SecShake(t0: 5, t1: 8, amplitude: 0.3).value))
        #expect(few.count >= 2 && few.count <= 3, "\(few.map { $0.t - t0 })")
    }

    @Test("settle window: nothing fires in the first 2 s after rebaseline; the gravity baseline is taken at its end")
    func settle() {
        var early = secDetector(sensitivity: 0.5)
        #expect(secDetect(&early, secTrace(duration: 4, seed: 81, extra: SecPush(t0: 1, amplitude: 0.3).value)).isEmpty)
        var late = secDetector(sensitivity: 0.5)
        #expect(secDetect(&late, secTrace(duration: 6, seed: 82, extra: SecPush(t0: 3, amplitude: 0.3).value)).count == 1)
        // The owner tilts the Mac 15° inside the window: that is the new baseline, not a tamper.
        var adjusted = secDetector(sensitivity: 1)
        let tilt = secTrace(duration: 20, seed: 83, gravity: tilted(secKeys([(0.2, 0), (0.6, 15)])))
        let fired = secDetect(&adjusted, tilt)
        #expect(fired.isEmpty, "\(fired.map { ($0.t - t0, $0.reason) })")
        // rebaseline(at:) restarts the window (and the rate limit) mid-stream.
        var d = secDetector(sensitivity: 0.5)
        let first = secTrace(duration: 6, seed: 84, extra: SecPush(t0: 4, amplitude: 0.3).value)
        #expect(secDetect(&d, first).count == 1)
        d.rebaseline(at: t0 + 6)
        let second = secTrace(duration: 6, seed: 85, start: t0 + 6, extra: SecPush(t0: 1, amplitude: 0.3).value)
        #expect(secDetect(&d, second).isEmpty)
        let third = secTrace(duration: 4, seed: 86, start: t0 + 12, extra: SecPush(t0: 1, amplitude: 0.3).value)
        #expect(secDetect(&d, third).count == 1)
    }

    @Test("without rebaseline the first sample opens the settle window")
    func implicitSession() {
        var d = TamperDetector(config: TamperConfig(sensitivity: 0.5))
        #expect(secDetect(&d, secTrace(duration: 1.9, seed: 91, extra: SecPush(t0: 1, amplitude: 0.3).value)).isEmpty)
        let more = secTrace(duration: 6, seed: 92, start: t0 + 1.9, extra: SecPush(t0: 2, amplitude: 0.3).value)
        #expect(secDetect(&d, more).count == 1)
    }

    @Test("a sensor gap: turned over while paused → tilt trigger after warm-up; untouched → nothing")
    func gap() {
        var turned = secDetector(sensitivity: 0.5)
        #expect(secDetect(&turned, secTrace(duration: 5, seed: 101)).isEmpty)
        let after = secTrace(duration: 3, seed: 102, start: t0 + 15, gravity: tilted({ _ in 30 }))
        let fired = secDetect(&turned, after)
        #expect(fired.count == 1, "\(fired.map(\.reason))")
        if let f = fired.first {
            #expect(f.t - (t0 + 15) >= 0.09 && f.t - (t0 + 15) < 0.2, "warm-up first: \(f.t - t0 - 15)")
            #expect(abs((f.reason.secTilt ?? 0) - 30) < 0.5 && (f.reason.secLinearG ?? 1) < 0.01, "\(f.reason)")
        }
        var still = secDetector(sensitivity: 1)
        #expect(secDetect(&still, secTrace(duration: 5, seed: 103)).isEmpty)
        #expect(secDetect(&still, secTrace(duration: 30, seed: 104, start: t0 + 15)).isEmpty)
        // A clock step backwards restarts the filter without a false trigger.
        #expect(secDetect(&still, secTrace(duration: 10, seed: 105, start: t0 + 2)).isEmpty)
    }

    @Test("a broken hand-built config (NaN / negative values) never switches detection off")
    func brokenConfig() {
        var c = TamperConfig(sensitivity: 0.5)
        c.linearG = .nan; c.tiltDegrees = -1; c.lidDegrees = .nan; c.settle = .nan; c.minInterval = .nan
        c.gravityTau = .nan; c.linearTau = -1; c.settleTau = .infinity
        var d = TamperDetector(config: c)
        d.rebaseline(at: t0)
        // Behaves like sensitivity 0.5: rest stays quiet, a 0.1 g push triggers once, the settle window is 2 s.
        #expect(secDetect(&d, secTrace(duration: 20, seed: 131)).isEmpty)
        let push = secTrace(duration: 5, seed: 132, start: t0 + 20, extra: SecPush(t0: 2, amplitude: 0.1).value)
        #expect(secDetect(&d, push).count == 1)
        #expect(d.ingestLid(LidReading(t: t0 + 30, angle: 110, velocity: 0)) == nil)
        #expect(d.ingestLid(LidReading(t: t0 + 31, angle: 116, velocity: 0)) == .lidMoved(degrees: 6))
        var early = TamperDetector(config: c)
        early.rebaseline(at: t0)
        #expect(secDetect(&early, secTrace(duration: 4, seed: 133, extra: SecPush(t0: 1, amplitude: 0.3).value)).isEmpty)
    }

    @Test("non-finite samples are dropped without poisoning the filter")
    func garbage() {
        var d = secDetector(sensitivity: 1)
        var samples = secTrace(duration: 20, seed: 111)
        for i in stride(from: 300, to: samples.count, by: 97) {
            samples[i].x = .nan
            samples[i + 1].z = .infinity
            samples[i + 2].t = .nan
        }
        #expect(secDetect(&d, samples).isEmpty)
        #expect(d.ingest(IMUSample(t: .infinity, x: 0, y: 0, z: -1)) == nil)
        let push = secTrace(duration: 5, seed: 112, start: t0 + 20, extra: SecPush(t0: 2, amplitude: 0.1).value)
        #expect(secDetect(&d, push).count == 1)
    }
}

@Suite("TamperDetector lid")
struct TamperDetectorLidTests {
    private func lidRun(_ d: inout TamperDetector, _ angle: @escaping (Double) -> Double, to end: Double = 12,
                        seed: UInt64 = 5) -> [(t: Double, reason: TamperReason)] {
        secLidReadings(from: 0, to: end, seed: seed, angle: angle).compactMap { r in d.ingestLid(r).map { (r.t, $0) } }
    }

    @Test("hinge: 4° from the armed angle does not trigger, 6° does (opening and closing)")
    func fourAndSix() {
        var four = secDetector(sensitivity: 0.5)
        #expect(lidRun(&four, secKeys([(4, 110), (5, 106)])).isEmpty)
        var six = secDetector(sensitivity: 0.5)
        let fired = lidRun(&six, secKeys([(4, 110), (5, 104)]))
        #expect(fired.count == 1, "\(fired)")
        if let f = fired.first {
            // 10 Hz readings along a 6 °/s ramp: the first one past −5° is at ≈ −5.4°.
            #expect((f.reason.secLidDegrees ?? 0) <= -5 && (f.reason.secLidDegrees ?? 0) > -5.7, "\(f.reason)")
            #expect(f.t > t0 + 4.8 && f.t <= t0 + 5, "\(f.t - t0)")
        }
        var opening = secDetector(sensitivity: 0.5)
        let up = lidRun(&opening, secKeys([(4, 30), (5, 36)]))
        #expect(up.count == 1 && (up.first?.reason.secLidDegrees ?? 0) >= 5, "\(up)")
        // The lid threshold does not depend on the motion sensitivity.
        for s in [0.0, 1.0] {
            var d = secDetector(sensitivity: s)
            #expect(lidRun(&d, secKeys([(4, 110), (5, 106)])).isEmpty, "s \(s)")
        }
    }

    @Test("the noise of a resting hinge (±0.05°) never triggers")
    func restingHinge() {
        var d = secDetector(sensitivity: 1)
        #expect(lidRun(&d, { _ in 117 }, to: 600, seed: 9).isEmpty)
    }

    @Test("closing the lid all the way reports every 5° step at most once per 0.5 s, then stays quiet")
    func closing() {
        var d = secDetector(sensitivity: 0.5)
        let fired = lidRun(&d, secKeys([(4, 110), (6, 0)]), to: 30)
        #expect(fired.count >= 3 && fired.count <= 5, "\(fired.map { ($0.t - t0, $0.reason) })")
        for (a, b) in zip(fired, fired.dropFirst()) { #expect(b.t - a.t >= 0.5 - 1e-9) }
        #expect(fired.allSatisfy { $0.t <= t0 + 6.6 }, "\(fired.map { $0.t - t0 })")
    }

    @Test("the lid baseline is the last angle inside the settle window")
    func baselineFromSettle() {
        var d = secDetector(sensitivity: 0.5)
        // The owner pushes the lid from 110° to 90° right after arming: no trigger; later 90° → 84° triggers.
        let fired = lidRun(&d, secKeys([(0.3, 110), (1.5, 90), (6, 90), (6.5, 84)]))
        #expect(fired.count == 1 && fired.first.map { $0.t > t0 + 6 } == true, "\(fired)")
        // No reading inside the window: the first one after it is the baseline.
        var late = secDetector(sensitivity: 0.5)
        let readings = secLidReadings(from: 3, to: 8, angle: secKeys([(5, 100), (5.5, 93)]))
        let r = readings.compactMap { late.ingestLid($0) }
        #expect(r.count == 1)
    }

    @Test("lid triggers off: never")
    func lidOff() {
        var c = TamperConfig(sensitivity: 1)
        c.lidEnabled = false
        var d = TamperDetector(config: c)
        d.rebaseline(at: t0)
        #expect(lidRun(&d, secKeys([(4, 110), (5, 0)])).isEmpty)
    }

    @Test("accelerometer and lid share the 0.5 s limit")
    func sharedRateLimit() {
        var d = secDetector(sensitivity: 0.5)
        // Quiet accelerometer until 5 s, then the lid jumps 10° at 5.0 s, then a push at 5.1 s and one at 6 s.
        let quiet = secTrace(duration: 5, seed: 121)
        #expect(secDetect(&d, quiet).isEmpty)
        #expect(d.ingestLid(LidReading(t: t0 + 4.9, angle: 110, velocity: 0)) == nil)
        #expect(d.ingestLid(LidReading(t: t0 + 5.0, angle: 100, velocity: 0)) == .lidMoved(degrees: -10))
        let push = secTrace(duration: 2, seed: 122, start: t0 + 5.01,
                            extra: { t in SecPush(t0: 0.09, amplitude: 0.3).value(at: t) + SecPush(t0: 0.99, amplitude: 0.3).value(at: t) })
        let fired = secDetect(&d, push)
        #expect(fired.count == 1 && fired.first.map { $0.t >= t0 + 6 } == true, "\(fired.map { $0.t - t0 })")
        // A lid reading inside 0.5 s of the push trigger is held back.
        if let last = fired.first?.t {
            #expect(d.ingestLid(LidReading(t: last + 0.2, angle: 80, velocity: 0)) == nil)
            #expect(d.ingestLid(LidReading(t: last + 0.6, angle: 80, velocity: 0)) == .lidMoved(degrees: -20))
        }
    }

    @Test("non-finite lid readings are dropped")
    func garbage() {
        var d = secDetector(sensitivity: 0.5)
        _ = d.ingestLid(LidReading(t: t0 + 1, angle: 110, velocity: 0))
        #expect(d.ingestLid(LidReading(t: t0 + 3, angle: .nan, velocity: 0)) == nil)
        #expect(d.ingestLid(LidReading(t: .nan, angle: 50, velocity: 0)) == nil)
        #expect(d.ingestLid(LidReading(t: t0 + 3.1, angle: 110.2, velocity: 0)) == nil)
        #expect(d.ingestLid(LidReading(t: t0 + 3.2, angle: 116, velocity: 0)) == .lidMoved(degrees: 6))
    }
}
