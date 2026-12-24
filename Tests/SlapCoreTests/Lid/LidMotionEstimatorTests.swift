// LidMotionEstimatorTests.swift — velocity from value changes only (least-squares slope in a 0.25 s window,
// 2-point fallback), the hold/timeout at rest (longer for a slow push), and isMoving (|v| > 2°/s or > 2° within
// 300 ms).
import Foundation
import Testing
@testable import SlapCore

private let t0 = lidBaseTime

private func near(_ a: Double, _ b: Double, _ tol: Double = 1e-6) -> Bool { abs(a - b) <= tol }

/// Feeds (seconds from t0, angle) pairs and returns the readings.
private func feed(_ e: inout LidMotionEstimator, _ seq: [(Double, Double)]) -> [LidReading] {
    seq.map { e.ingest(angle: $0.1, at: t0 + $0.0) }
}

@Suite("LidMotionEstimator")
struct LidMotionEstimatorTests {
    @Test("a lid at rest (±0.05° noise) reads exactly 0 °/s and is not moving, at 10 and 30 Hz")
    func restIsStill() {
        for rate in lidRates {
            let polls = LidSampler(sourceHz: rate.source, pollHz: rate.poll, seed: 11).polls(LidPath([(0, 112), (8, 112)]))
            var e = LidMotionEstimator()
            var maxV = 0.0
            var moving = 0
            for p in polls {
                let r = e.ingest(angle: p.angle, at: p.t)
                maxV = max(maxV, abs(r.velocity))
                if e.isMoving(at: p.t) { moving += 1 }
            }
            #expect(polls.count > 70)
            #expect(maxV == 0, "source \(rate.source) Hz poll \(rate.poll) Hz: max |v| \(maxV)")
            #expect(moving == 0, "source \(rate.source) Hz poll \(rate.poll) Hz")
        }
    }

    @Test("constant-speed close: velocity tracks −50 °/s at every rate, also with large MonotonicClock times")
    func constantSpeed() {
        let path = LidPath([(0, 110), (1, 110), (3, 10), (4, 10)])        // −50 °/s from 1 s to 3 s
        for rate in lidRates {
            for phase in stride(from: 0.0, to: 0.1, by: 0.023) {
                let s = LidSampler(sourceHz: rate.source, pollHz: rate.poll, sourcePhase: phase, seed: 3)
                var e = LidMotionEstimator()
                var steady: [Double] = []
                for p in s.polls(path) {
                    let r = e.ingest(angle: p.angle, at: p.t)
                    let rel = p.t - t0
                    if rel > 1.35 && rel < 3.0 { steady.append(r.velocity) }
                    if rel > 1.35 && rel < 3.0 { #expect(e.isMoving(at: p.t)) }
                }
                #expect(!steady.isEmpty)
                let mean = steady.reduce(0, +) / Double(steady.count)
                let worst = steady.map { abs($0 + 50) }.max() ?? .infinity
                #expect(abs(mean + 50) < 1.5, "src \(rate.source) poll \(rate.poll) phase \(phase): mean \(mean)")
                // A change is only seen at the next poll: up to one poll period (33 ms at 30 Hz) of timing error
                // per change point over a ≈ 0.2 s slope span bounds a single reading to ≈ 25 %.
                #expect(worst < 12.5, "src \(rate.source) poll \(rate.poll) phase \(phase): worst error \(worst)")
            }
        }
    }

    @Test("polling a 10 Hz source at 30 Hz: repeats neither shorten the slope window nor decay the velocity")
    func repeatsCarryNoTiming() {
        // Every 0.1 s the value drops 6° (−60 °/s); polls at 30 Hz see each value three times.
        var e = LidMotionEstimator()
        var seq: [(Double, Double)] = []
        for k in 0..<12 {
            let v = 110 - 6 * Double(k)
            for j in 0..<3 { seq.append((Double(k) * 0.1 + Double(j) / 30, v)) }
        }
        let r = feed(&e, seq)
        // A per-poll difference would read 6° / 33 ms = −180 °/s.
        for i in 9..<r.count { #expect(near(r[i].velocity, -60, 1e-6), "poll \(i): \(r[i].velocity)") }
        // The repeated polls report the same velocity as the change they follow.
        #expect(r[10].velocity == r[9].velocity && r[11].velocity == r[9].velocity)
    }

    @Test("2-point difference with fewer than 3 changes in the window, least squares with 3 or more")
    func slopeAndFallback() {
        var e = LidMotionEstimator()
        let r = feed(&e, [(0, 100), (0.1, 99), (0.2, 97)])
        #expect(r[0].velocity == 0)
        #expect(near(r[1].velocity, -10))                 // (99 − 100) / 0.1
        #expect(near(r[2].velocity, -15))                 // LSQ over (−0.2, 100), (−0.1, 99), (0, 97)

        // Old points fall out of the 0.25 s window: back to the 2-point difference.
        var f = LidMotionEstimator()
        let s = feed(&f, [(0, 100), (0.1, 98), (0.2, 96), (0.6, 92)])
        #expect(near(s[2].velocity, -20))
        // Only (0.6, 92) is in the window; the previous change is 0.4 s back and was last seen then.
        #expect(near(s[3].velocity, -10))
    }

    @Test("after one value is held for long, the 2-point Δt is bounded by the polls that still saw it")
    func heldValueBound() {
        // Whole-degree report-1 style: 114 held for 5 s (polled at 10 Hz), then 113.
        var e = LidMotionEstimator()
        var seq: [(Double, Double)] = (0..<50).map { (Double($0) * 0.1, 114) }
        seq.append((5.0, 113))
        let r = feed(&e, seq)
        // The change happened after the poll at 4.9 s: Δt = max(0.1, refreshInterval) = 0.1, not 5 s.
        #expect(near(r.last!.velocity, -10), "\(r.last!.velocity)")

        // Not seen in between (no polls): the full gap counts (but below maxGap).
        var f = LidMotionEstimator()
        let s = feed(&f, [(0, 114), (0.8, 113)])
        #expect(near(s[1].velocity, -1.25))
    }

    @Test("whole-degree readings: a 20 °/s close after a long rest reads tens of °/s, not a fraction")
    func coarseReadings() {
        let path = LidPath([(0, 114), (5, 114), (8, 54), (9, 54)])        // −20 °/s
        let polls = LidSampler(sourceHz: 10, pollHz: 10, noise: 0, seed: 1).polls(path)
            .map { LidPoll(t: $0.t, angle: $0.angle.rounded(.down)) }
        var e = LidMotionEstimator()
        var firstMoving: Double?
        var steady: [Double] = []
        for p in polls {
            let r = e.ingest(angle: p.angle, at: p.t)
            let rel = p.t - t0
            if firstMoving == nil && r.velocity != 0 { firstMoving = r.velocity }
            if rel > 5.5 && rel < 8 { steady.append(r.velocity) }
        }
        #expect(firstMoving.map { $0 <= -5 } == true, "first velocity \(String(describing: firstMoving))")
        let mean = steady.reduce(0, +) / Double(steady.count)
        #expect(abs(mean + 20) < 3, "mean \(mean)")
    }

    @Test("when the lid stops: the velocity holds through still readings, 0 after 0.3 s without movement")
    func holdAndTimeout() {
        var e = LidMotionEstimator()
        let r = feed(&e, [(0, 70), (0.1, 65), (0.2, 60), (0.3, 60.1), (0.4, 60.05), (0.42, 60.05), (0.55, 60.12)])
        #expect(near(r[2].velocity, -50))
        #expect(near(r[3].velocity, -50))                 // |60.1 − 60| < 0.5: no movement, the velocity holds
        #expect(near(r[4].velocity, -50))
        #expect(near(r[5].velocity, -50))                 // a repeat neither changes nor counts as a change
        #expect(r[6].velocity == 0)                       // 0.35 s since the last movement (fast: 0.3 s timeout)
        // velocity(at:) also times out without a new reading.
        var f = LidMotionEstimator()
        _ = feed(&f, [(0, 70), (0.1, 65), (0.2, 60)])
        #expect(near(f.velocity(at: t0 + 0.45), -50))
        #expect(f.velocity(at: t0 + 0.55) == 0)
    }

    @Test("a slow push accumulates against the last movement reading instead of being dropped as noise")
    func slowPush() {
        // 3 °/s at 10 Hz = 0.3° per reading, below the 0.5° still threshold per step.
        var e = LidMotionEstimator()
        let r = feed(&e, (0..<30).map { (Double($0) * 0.1, 100 - 0.3 * Double($0)) })
        let tail = r[5...]
        #expect(tail.allSatisfy { $0.velocity < -1 }, "\(tail.map(\.velocity))")      // above the creak deadzone
        #expect(tail.contains { near($0.velocity, -3, 1e-6) })
        // With noise the mean still reads about −3 °/s, and the lid never reads as moving the other way.
        let polls = LidSampler(sourceHz: 10, pollHz: 30, seed: 5).polls(LidPath([(0, 100), (6, 82)]))
        var f = LidMotionEstimator()
        let rs = polls.map { f.ingest(angle: $0.angle, at: $0.t) }.dropFirst(10)
        let mean = rs.map(\.velocity).reduce(0, +) / Double(rs.count)
        #expect(mean < -1.5 && mean > -4, "mean \(mean)")
        #expect(rs.allSatisfy { $0.velocity <= 0 })
    }

    @Test("a slow push holds its velocity between threshold crossings: 2·0.5°/|v|, from 0.3 s up to 0.8 s")
    func slowPushHold() {
        // 1.5 °/s at 10 Hz: 0.15° per reading, a 0.5° crossing every ≈ 0.33 s; the hold is 2 × 0.5 / 1.5 ≈ 0.67 s.
        // Crossings every 4 readings (0.6°), the last one at 3.6 s.
        var e = LidMotionEstimator()
        let r = feed(&e, (0..<37).map { (Double($0) * 0.1, 100 - 0.15 * Double($0)) })
        let tail = r[4...]
        #expect(tail.allSatisfy { $0.velocity < -1 }, "\(tail.map(\.velocity))")      // never below the deadzone
        #expect(near(r.last!.velocity, -1.5, 1e-6))
        // When it stops, the slow velocity holds 2 × 0.5 / 1.5 ≈ 0.67 s after the last crossing, then 0.
        #expect(near(e.velocity(at: t0 + 3.6 + 0.6), -1.5, 1e-6))
        #expect(e.velocity(at: t0 + 3.6 + 0.7) == 0)
        // 1.2 °/s would hold 0.83 s: capped at maxStillTimeout (0.8 s by default; 0.5 s here).
        var c = LidMotionConfig()
        c.maxStillTimeout = 0.5
        var f = LidMotionEstimator(config: c)
        let s = feed(&f, [(0, 100), (0.5, 99.4)])
        #expect(near(s[1].velocity, -1.2))
        #expect(f.velocity(at: t0 + 0.5 + 0.45) != 0 && f.velocity(at: t0 + 0.5 + 0.55) == 0)
        var d = LidMotionEstimator()
        _ = feed(&d, [(0, 100), (0.5, 99.4)])
        #expect(d.velocity(at: t0 + 0.5 + 0.75) != 0 && d.velocity(at: t0 + 0.5 + 0.85) == 0)
        // Noise at rest after a fast move does not keep it alive past 0.3 s.
        var g = LidMotionEstimator()
        _ = feed(&g, [(0, 70), (0.1, 60), (0.2, 50), (0.3, 50.04), (0.4, 49.98), (0.5, 50.03), (0.6, 49.99)])
        #expect(g.velocity(at: t0 + 0.6) == 0)
    }

    @Test("isMoving: true while moving, false at rest and once stale; the 2°-in-300-ms rule on its own")
    func isMoving() {
        var e = LidMotionEstimator()
        #expect(!e.isMoving(at: t0))                      // no readings yet
        _ = feed(&e, [(0, 70), (0.1, 65), (0.2, 60), (0.3, 60.1), (0.4, 60.05)])
        #expect(e.isMoving(at: t0 + 0.2))
        #expect(e.isMoving(at: t0 + 0.45))               // −50 °/s held, last movement 0.25 s ago
        #expect(!e.isMoving(at: t0 + 0.6))               // velocity timed out, range in (0.3, 0.6] is 0.05°
        #expect(!e.isMoving(at: t0 + 30))                // stale

        // Velocity rule disabled: the range rule alone sees the 10° drop within 300 ms, not one 2° step later on.
        var c = LidMotionConfig()
        c.movingVelocity = .infinity
        var f = LidMotionEstimator(config: c)
        _ = feed(&f, [(0, 70), (0.1, 65), (0.2, 60)])
        #expect(f.isMoving(at: t0 + 0.2))
        #expect(f.isMoving(at: t0 + 0.45))               // 65 held at the window start (0.15 s) → 60
        #expect(!f.isMoving(at: t0 + 0.55))
        var g = LidMotionEstimator(config: c)
        _ = feed(&g, [(0, 60), (0.1, 61.5), (0.2, 61.9)])
        #expect(!g.isMoving(at: t0 + 0.2))               // 1.9° within 300 ms: not moving
        _ = feed(&g, [(0.3, 62.2)])
        #expect(g.isMoving(at: t0 + 0.3))                // held 60 at 0.0 s → 62.2 within (0, 0.3]
    }

    @Test("a long gap or a clock step backwards restarts the estimate; reset forgets everything")
    func gapsAndReset() {
        var e = LidMotionEstimator()
        _ = feed(&e, [(0, 100), (0.1, 95)])
        #expect(LidMotionConfig().maxGap == 3)
        let afterGap = e.ingest(angle: 50, at: t0 + 5)
        #expect(afterGap.velocity == 0 && afterGap.angle == 50)
        let next = e.ingest(angle: 49, at: t0 + 5.1)
        #expect(near(next.velocity, -10))                // only the reading after the gap counts

        // A gap below maxGap keeps the 2-point average across it.
        var k = LidMotionEstimator()
        _ = feed(&k, [(0, 3)])
        #expect(near(k.ingest(angle: 40, at: t0 + 2.8).velocity, 37 / 2.8))

        var b = LidMotionEstimator()
        _ = feed(&b, [(10, 100), (10.1, 98)])
        #expect(b.ingest(angle: 97, at: t0 + 9).velocity == 0)

        var r = LidMotionEstimator()
        _ = feed(&r, [(0, 100), (0.1, 90)])
        #expect(r.isMoving(at: t0 + 0.1))
        r.reset()
        #expect(!r.isMoving(at: t0 + 0.1) && r.velocity(at: t0 + 0.1) == 0)
        #expect(r.ingest(angle: 80, at: t0 + 0.2).velocity == 0)
    }

    @Test("non-finite inputs leave the state unchanged")
    func garbage() {
        var e = LidMotionEstimator()
        _ = feed(&e, [(0, 100), (0.1, 99)])
        let bad = e.ingest(angle: .nan, at: t0 + 0.15)
        #expect(bad.angle == 99 && near(bad.velocity, -10))
        _ = e.ingest(angle: 98, at: .infinity)
        let good = e.ingest(angle: 97, at: t0 + 0.2)
        #expect(near(good.velocity, -15))                // LSQ over 100, 99, 97 as if nothing happened
    }
}
