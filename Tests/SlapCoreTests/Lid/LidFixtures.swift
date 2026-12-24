// LidFixtures.swift — synthetic las angle sequences for the lid tests: a piecewise-linear lid path, sampled the
// way the hardware delivers it (report 7 refreshes at `sourceHz` with ±0.05° noise and 0.01° resolution; the
// service polls at `pollHz` and sees the last refreshed value, so polling faster than the source repeats values).
import Foundation
import Testing
@testable import SlapCore

/// MonotonicClock-sized base time (seconds since boot), so the estimator is exercised with large timestamps.
let lidBaseTime = 86_400.0 * 3

/// Piecewise-linear lid path: keyframes (seconds from the start, degrees). Constant before the first and after
/// the last keyframe.
struct LidPath {
    var keys: [(t: Double, angle: Double)]

    init(_ keys: [(Double, Double)]) { self.keys = keys.map { (t: $0.0, angle: $0.1) } }

    func angle(at t: Double) -> Double {
        guard let first = keys.first, let last = keys.last else { return 0 }
        if t <= first.t { return first.angle }
        if t >= last.t { return last.angle }
        for i in 1..<keys.count where t <= keys[i].t {
            let a = keys[i - 1], b = keys[i]
            let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 1
            return a.angle + (b.angle - a.angle) * f
        }
        return last.angle
    }

    var duration: Double { keys.last?.t ?? 0 }
}

/// One poll as the service would deliver it.
struct LidPoll {
    var t: Double
    var angle: Double
}

struct LidSampler {
    var sourceHz: Double = 10
    var pollHz: Double = 30
    /// Uniform noise half-width per refresh (report 7 at rest: ±0.05°).
    var noise: Double = 0.05
    /// Offset of the source's refresh grid and of the poll grid (s).
    var sourcePhase: Double = 0.013
    var pollPhase: Double = 0.0
    var seed: UInt64 = 7

    func polls(_ path: LidPath, from start: Double = 0, to end: Double? = nil) -> [LidPoll] {
        var rng = SplitMix64(seed: seed)
        let stop = end ?? path.duration
        let srcDt = 1 / sourceHz, pollDt = 1 / pollHz
        // Pre-compute the refreshed values (one noise draw per refresh tick).
        var ticks: [(t: Double, value: Double)] = []
        var k = 0
        while true {
            let t = start - srcDt + sourcePhase + Double(k) * srcDt
            if t > stop + srcDt { break }
            let n = noise > 0 ? (Double(rng.next() % 10_001) / 10_000 * 2 - 1) * noise : 0
            let v = max(0, (path.angle(at: t) + n) * 100).rounded() / 100
            ticks.append((t, v))
            k += 1
        }
        var out: [LidPoll] = []
        var j = 0
        var i = 0
        while true {
            let t = start + pollPhase + Double(i) * pollDt
            if t > stop + 1e-9 { break }
            while j + 1 < ticks.count && ticks[j + 1].t <= t { j += 1 }
            out.append(LidPoll(t: lidBaseTime + t, angle: ticks[j].value))
            i += 1
        }
        return out
    }
}

/// Estimator → detector over a poll sequence, recording every emitted transition.
struct LidRun {
    struct Event: Equatable {
        var transition: LidTransition
        var source: LidTriggerSource
        var t: Double
        /// Nil for clamshell events.
        var angle: Double?
    }

    var estimator = LidMotionEstimator()
    var detector: LidOpenCloseDetector
    var events: [Event] = []
    var readings: [LidReading] = []

    init(config: LidOpenCloseConfig = LidOpenCloseConfig(), initialAngle: Double?) {
        detector = LidOpenCloseDetector(config: config, initialAngle: initialAngle)
    }

    mutating func feed(_ polls: [LidPoll]) {
        for p in polls {
            let r = estimator.ingest(angle: p.angle, at: p.t)
            readings.append(r)
            if let (tr, src) = detector.ingest(r) { events.append(Event(transition: tr, source: src, t: r.t, angle: r.angle)) }
        }
    }

    mutating func clamshell(closed: Bool, at t: Double) {
        if let (tr, src) = detector.clamshell(closed: closed, at: lidBaseTime + t) {
            events.append(Event(transition: tr, source: src, t: lidBaseTime + t, angle: nil))
        }
    }
}

/// The source/poll combinations every scenario runs at (10 Hz measured at rest; 30 Hz if the sensor refreshes
/// faster while moving).
let lidRates: [(source: Double, poll: Double)] = [(10, 10), (10, 30), (30, 30)]
