// CreakModelTests.swift — the LidAngleSensor CreakAudioEngine mapping: deadzone, inverted-smoothstep gain,
// rate 0.80…1.10, one-pole smoothing (τ 50 / 80 ms), output ×2 clamped to 1, and when the loop may stop.
import Foundation
import Testing
@testable import SlapCore

private func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }
private func near(_ a: Float, _ b: Double, _ tol: Double) -> Bool { abs(Double(a) - b) <= tol }

private func at(_ v: Double) -> LidReading { LidReading(t: 0, angle: 90, velocity: v) }

/// Runs `seconds` of updates at a constant velocity.
@discardableResult
private func hold(_ m: inout CreakModel, v: Double, seconds: Double, dt: Double = 1.0 / 30) -> [CreakTarget] {
    (0..<Int((seconds / dt).rounded())).map { _ in m.update(at(v), dt: dt) }
}

@Suite("CreakModel")
struct CreakModelTests {
    @Test("target curve: silent below 1 °/s, full at ≤ 9.5 °/s, inverted smoothstep to 0 at 100.5 °/s")
    func gainCurve() {
        let m = CreakModel()
        #expect(m.targets(forSpeed: 0).gain == 0)
        #expect(m.targets(forSpeed: 0.99).gain == 0)
        #expect(m.targets(forSpeed: 1).gain == 1)
        #expect(m.targets(forSpeed: 9.5).gain == 1)
        #expect(near(m.targets(forSpeed: 55).gain, 0.5, 1e-12))                    // x = 0.5
        #expect(near(m.targets(forSpeed: 80).gain, 0.129382, 1e-5))                // x = 70.5 / 91
        #expect(m.targets(forSpeed: 100).gain < 1e-4)
        #expect(m.targets(forSpeed: 100.5).gain == 0)
        #expect(m.targets(forSpeed: 500).gain == 0)
        #expect(m.targets(forSpeed: -55).gain == m.targets(forSpeed: 55).gain)     // closing = opening
        #expect(m.targets(forSpeed: .nan).gain == 0)
        // Monotone: slower is never quieter above the deadzone.
        var last = 1.0
        for s in stride(from: 1.0, through: 120, by: 0.5) {
            let g = m.targets(forSpeed: s).gain
            #expect(g <= last + 1e-12 && g >= 0 && g <= 1)
            last = g
        }
    }

    @Test("rate: 0.80 at rest, 0.80 + 0.30·|v|/100, 1.10 from 100 °/s up")
    func rateCurve() {
        let m = CreakModel()
        #expect(near(m.targets(forSpeed: 0).rate, 0.80, 1e-12))
        #expect(near(m.targets(forSpeed: 50).rate, 0.95, 1e-12))
        #expect(near(m.targets(forSpeed: -50).rate, 0.95, 1e-12))
        #expect(near(m.targets(forSpeed: 100).rate, 1.10, 1e-12))
        #expect(near(m.targets(forSpeed: 400).rate, 1.10, 1e-12))
    }

    @Test("steady state: output = min(1, 2·gain); |v| = 9.5 → 1, ≥ 100 → ≈ 0, below the deadzone → 0")
    func steadyState() {
        let cases: [(v: Double, gain: Double, rate: Double)] = [
            (0.5, 0, 0.8015), (9.5, 1, 0.8285), (55, 1, 0.965), (80, 0.258764, 1.04), (100, 0, 1.1), (300, 0, 1.1),
        ]
        for c in cases {
            var m = CreakModel()
            let last = hold(&m, v: c.v, seconds: 1.5).last!
            #expect(near(last.gain, c.gain, 2e-4), "v \(c.v): gain \(last.gain)")
            #expect(near(last.rate, c.rate, 1e-4), "v \(c.v): rate \(last.rate)")
            #expect(last.gain >= 0 && last.gain <= 1)
        }
    }

    @Test("gain follows with τ = 50 ms and rate with τ = 80 ms, independent of the update interval")
    func timeConstants() {
        var raw = CreakConfig()
        raw.outputGain = 1                                                         // observe the unclamped gain
        for dt in [0.001, 0.005, 1.0 / 30] {
            var m = CreakModel(config: raw)
            let steps = Int((0.05 / dt).rounded())
            let afterTau = hold(&m, v: 9.5, seconds: Double(steps) * dt, dt: dt).last!
            #expect(near(afterTau.gain, 1 - exp(-Double(steps) * dt / 0.05), 1e-6), "dt \(dt)")

            var r = CreakModel()
            let rs = Int((0.08 / dt).rounded())
            let afterRateTau = hold(&r, v: 100, seconds: Double(rs) * dt, dt: dt).last!
            #expect(near(afterRateTau.rate, 0.8 + 0.3 * (1 - exp(-Double(rs) * dt / 0.08)), 1e-6), "dt \(dt)")
        }
        // Default output (×2): after the lid stops, 0.736 after one τ, 0.271 after two.
        var m = CreakModel()
        hold(&m, v: 9.5, seconds: 1, dt: 0.01)
        let decay = hold(&m, v: 0, seconds: 0.1, dt: 0.01)
        #expect(near(decay[4].gain, 2 * exp(-1), 1e-5))
        #expect(near(decay[9].gain, 2 * exp(-2), 1e-5))
        // Same end state whatever the update rate.
        var a = CreakModel(config: raw), b = CreakModel(config: raw)
        hold(&a, v: 30, seconds: 0.3, dt: 1.0 / 30)
        hold(&b, v: 30, seconds: 0.3, dt: 0.005)
        #expect(near(a.update(at(30), dt: 0).gain, Double(b.update(at(30), dt: 0).gain), 1e-6))
    }

    @Test("audible: false at rest, true while creaking, false once silent for more than 0.5 s")
    func audible() {
        var m = CreakModel()
        #expect(!m.update(at(0), dt: 1.0 / 30).audible)                          // nothing before any movement
        let moving = hold(&m, v: 20, seconds: 1)
        #expect(moving.allSatisfy { $0.audible })
        #expect(moving.first!.gain > 0.9)                                          // τ 50 ms, ×2 output: fast attack
        let stop = hold(&m, v: 0, seconds: 2)
        let firstSilent = stop.firstIndex { !$0.audible }
        // Output < −60 dB after ≈ 0.38 s, then 0.5 s of silence.
        let seconds = firstSilent.map { Double($0 + 1) / 30 }
        #expect(seconds.map { $0 > 0.85 && $0 < 0.95 } == true, "\(String(describing: seconds))")
        if let i = firstSilent {
            #expect(stop[i...].allSatisfy { !$0.audible && $0.gain == 0 })
            #expect(stop[..<i].allSatisfy { $0.audible })
        }
        // Movement again: audible at once.
        #expect(m.update(at(-15), dt: 1.0 / 30).audible)
    }

    @Test("reset, and dt of 0, negative or NaN does not advance the smoothing")
    func resetAndBadDt() {
        var m = CreakModel()
        hold(&m, v: 20, seconds: 0.5)
        m.reset()
        let r = m.update(at(0), dt: 1.0 / 30)
        #expect(!r.audible && r.gain == 0 && near(r.rate, 0.8, 1e-6))
        var n = CreakModel()
        for dt in [0, -1, Double.nan, Double.infinity, -Double.infinity] {
            let t = n.update(at(20), dt: dt)
            #expect(t.gain == 0 && !t.audible && near(t.rate, 0.8, 1e-6), "dt \(dt)")
        }
        let big = n.update(at(20), dt: 10)                                          // jumps to the target
        #expect(big.gain == 1 && big.audible)
    }

    @Test("following the lid: a slow push creaks loudly, a fast swing barely, and the loop stops after the lid does")
    func followsTheLid() {
        func creak(_ path: LidPath) -> [(t: Double, target: CreakTarget, v: Double)] {
            let polls = LidSampler(sourceHz: 10, pollHz: 30, seed: 17).polls(path)
            var e = LidMotionEstimator()
            var m = CreakModel()
            var out: [(t: Double, target: CreakTarget, v: Double)] = []
            var last = polls.first!.t
            for p in polls {
                let r = e.ingest(angle: p.angle, at: p.t)
                out.append((p.t - lidBaseTime, m.update(r, dt: p.t - last), r.velocity))
                last = p.t
            }
            return out
        }
        // 6 °/s push from 1 s to 6 s, then rest.
        let slow = creak(LidPath([(0, 60), (1, 60), (6, 90), (9, 90)]))
        #expect(slow.filter { $0.t < 1 }.allSatisfy { !$0.target.audible })      // rest: silent
        let pushing = slow.filter { $0.t > 1.5 && $0.t < 6 }
        let loud = pushing.filter { $0.target.gain >= 0.9 }.count
        #expect(Double(loud) / Double(pushing.count) > 0.9, "\(loud)/\(pushing.count)")
        #expect(pushing.allSatisfy { $0.target.audible && $0.target.rate < 0.84 })
        let stopped = slow.first { $0.t > 6 && !$0.target.audible }
        #expect(stopped.map { $0.t < 7.5 } == true, "\(String(describing: stopped?.t))")
        #expect(slow.filter { $0.t > 7.5 }.allSatisfy { !$0.target.audible && $0.target.gain == 0 })

        // 200 °/s swing: quiet while it moves fast.
        let fast = creak(LidPath([(0, 110), (1, 110), (1.5, 10), (3, 10)]))
        let swinging = fast.filter { $0.t > 1.25 && $0.t < 1.5 }
        let mean = swinging.map { Double($0.target.gain) }.reduce(0, +) / Double(swinging.count)
        #expect(mean < 0.1, "mean gain while swinging \(mean)")
        #expect(fast.filter { $0.t > 3 }.allSatisfy { !$0.target.audible })
    }
    /// Review finding (phase B): a steady slow push used to flutter (the velocity decayed ×0.5 per reading between
    /// 0.5° threshold crossings and fell below the 1 °/s deadzone). Inside the full-volume band the output gain must
    /// stay up, with the las refreshing at 10 Hz (measured at rest) or 30 Hz (if it refreshes faster while moving).
    @Test("a steady 1.5–9 °/s push keeps the creak at full gain (10 and 30 Hz refresh, ±0.05° noise)",
          arguments: [10.0, 30.0])
    func steadySlowPush(_ sourceHz: Double) {
        for speed in [1.5, 2.0, 3.0, 4.0, 6.0, 9.0] {
            let polls = LidSampler(sourceHz: sourceHz, pollHz: 30, noise: 0.05, seed: 11)
                .polls(LidPath([(0, 110), (8, 110 - speed * 8)]))
            var e = LidMotionEstimator()
            var m = CreakModel()
            var last: Double?
            var gains: [Double] = []
            for p in polls {
                let r = e.ingest(angle: p.angle, at: p.t)
                let out = m.update(r, dt: last.map { p.t - $0 } ?? 0)
                last = p.t
                if p.t - lidBaseTime >= 1.5 && p.t - lidBaseTime <= 7.5 { gains.append(Double(out.gain)) }
            }
            let low = gains.min() ?? 0
            #expect(low >= 0.5, "\(speed) °/s at \(sourceHz) Hz: gain fell to \(low)")
        }
    }
}
