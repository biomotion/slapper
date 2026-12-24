// DetectionTraces.swift — synthetic accelerometer traces for the detection tests (own generator; the M1 Synth.swift
// is 800 Hz only). Physical signals are defined in continuous time and sampled at 100/400/800 Hz the way an
// accelerometer's output data rate does it: each sample is the mean over its interval (boxcar anti-aliasing),
// so a slap's 150 Hz ring is mostly averaged away at 100 Hz while its low-frequency thump survives.
import Foundation
@testable import SlapCore

enum DetectionTraces {
    /// Resting orientation of the Air lying flat (probe-kit/accel/README.md).
    static let restGravity = SIMD3<Double>(0.075, 0.004, -1.006)

    /// A slap: a low-frequency thump (the chassis giving way) plus a high-frequency ring, both damped sines that
    /// start at zero (continuous acceleration). Amplitudes in g.
    struct Hit {
        var t0: Double
        var thump: Double
        var thumpHz: Double = 28
        var thumpDecay: Double = 0.025
        var ring: Double = 0
        var ringHz: Double = 150
        var ringDecay: Double = 0.012
        var direction = SIMD3<Double>(0.2, 0.1, 0.975)

        var end: Double { t0 + 12 * max(thumpDecay, ringDecay) }

        func value(at t: Double) -> SIMD3<Double> {
            let d = t - t0
            guard d >= 0, t < end else { return .zero }
            let u = direction / (direction * direction).sum().squareRoot()
            let a = thump * exp(-d / thumpDecay) * sin(2 * .pi * thumpHz * d)
                + ring * exp(-d / ringDecay) * sin(2 * .pi * ringHz * d)
            return u * a
        }
    }

    /// A keystroke-like knock: a narrow Gaussian bump with a small rebound (mostly along z).
    struct Knock {
        var tc: Double
        var amplitude: Double
        var sigma: Double = 0.004
        var direction = SIMD3<Double>(0.1, 0.05, 1)

        var start: Double { tc - 8 * sigma }
        var end: Double { tc + 12 * sigma }

        func value(at t: Double) -> SIMD3<Double> {
            guard t > start, t < end else { return .zero }
            let u = direction / (direction * direction).sum().squareRoot()
            let d = t - tc
            let main = exp(-d * d / (2 * sigma * sigma))
            let r = d - 3 * sigma
            let rebound = -0.3 * exp(-r * r / (2 * sigma * sigma))
            return u * (amplitude * (main + rebound))
        }
    }

    /// Seeded generator: noise, sampling, and random hit / typing / vibration scenes.
    struct Generator {
        var rng: SplitMix64
        var rate: Double
        /// σ per axis (g); the Air rests at ≈ 0.6 mg.
        var noise = 0.0008
        var start = 5000.0
        /// Sub-samples averaged per output sample (boxcar), ≈ 3.2 kHz internal rate.
        var oversample: Int { max(1, Int((3200 / rate).rounded())) }

        init(seed: UInt64, rate: Double) {
            rng = SplitMix64(seed: seed)
            self.rate = rate
        }

        mutating func uniform() -> Double { Double(rng.next() >> 11) * 0x1.0p-53 }
        mutating func uniform(_ a: Double, _ b: Double) -> Double { a + (b - a) * uniform() }
        mutating func logUniform(_ a: Double, _ b: Double) -> Double { exp(uniform(log(a), log(b))) }

        mutating func gaussian() -> Double {
            let u1 = max(uniform(), 1e-300), u2 = uniform()
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }

        mutating func unitVector(around v: SIMD3<Double>, spread: Double) -> SIMD3<Double> {
            let w = v + SIMD3(gaussian(), gaussian(), gaussian()) * spread
            return w / (w * w).sum().squareRoot()
        }

        /// Samples on start + k/rate for `duration` s: mean over [t − 1/rate, t] of gravity + extra, plus noise.
        /// `extra` is only evaluated where `active` says a signal may be non-zero (speed).
        mutating func trace(duration: Double,
                            gravity: (Double) -> SIMD3<Double> = { _ in DetectionTraces.restGravity },
                            extra: (Double) -> SIMD3<Double> = { _ in .zero },
                            active: (Double) -> Bool = { _ in true }) -> [IMUSample] {
            let n = Int((duration * rate).rounded())
            let k = oversample
            let step = 1 / rate
            var out: [IMUSample] = []
            out.reserveCapacity(n)
            for i in 0..<n {
                let t = Double(i) * step
                var acc = SIMD3<Double>.zero
                let busy = active(t) || active(t - step)
                for j in 0..<k {
                    let ts = t - step + step * (Double(j) + 0.5) / Double(k)
                    acc += gravity(ts)
                    if busy { acc += extra(ts) }
                }
                let a = acc / Double(k) + SIMD3(gaussian(), gaussian(), gaussian()) * noise
                out.append(IMUSample(t: start + t, x: a.x, y: a.y, z: a.z, seq: UInt16(truncatingIfNeeded: i)))
            }
            return out
        }

        /// `count` random slaps from `first`, spaced `spacing` s (± jitter), thump amplitude log-uniform in
        /// `amplitude` (g), random direction, frequencies, decays, ring share and sample-grid phase.
        mutating func slaps(count: Int, first: Double, spacing: ClosedRange<Double>,
                            amplitude: ClosedRange<Double>, thumpHz: ClosedRange<Double> = 15...30) -> [Hit] {
            var t = first
            var out: [Hit] = []
            for _ in 0..<count {
                let a = logUniform(amplitude.lowerBound, amplitude.upperBound)
                out.append(Hit(t0: t + uniform(0, 0.01), thump: a, thumpHz: uniform(thumpHz.lowerBound, thumpHz.upperBound),
                               thumpDecay: uniform(0.015, 0.035), ring: a * uniform(0.2, 1.0),
                               ringHz: uniform(100, 220), ringDecay: uniform(0.008, 0.02),
                               direction: unitVector(around: SIMD3(0.15, 0.1, 1), spread: 0.4)))
                t += uniform(spacing.lowerBound, spacing.upperBound)
            }
            return out
        }

        /// Typing from `first` for `duration` s: bursts of 4–9 keys/s with pauses; knock peaks in `amplitude` (g).
        mutating func typing(first: Double, duration: Double, amplitude: ClosedRange<Double>) -> [Knock] {
            var t = first
            var out: [Knock] = []
            while t < first + duration {
                let burst = Int(uniform(5, 30))
                for _ in 0..<burst where t < first + duration {
                    out.append(Knock(tc: t, amplitude: uniform(amplitude.lowerBound, amplitude.upperBound),
                                     sigma: uniform(0.002, 0.006),
                                     direction: unitVector(around: SIMD3(0.05, 0.05, 1), spread: 0.3)))
                    t += uniform(0.08, 0.25)
                }
                t += uniform(0.3, 1.5)
            }
            return out
        }
    }

    // MARK: - Composition

    /// Sum of signals as an `extra` closure plus the matching `active` predicate. Each element is non-zero only on
    /// [start, end); lookups binary-search the starts and look back by the longest duration.
    static func compose<S>(_ items: [S], start: (S) -> Double, end: (S) -> Double,
                           value: @escaping (S, Double) -> SIMD3<Double>)
        -> (extra: (Double) -> SIMD3<Double>, active: (Double) -> Bool) {
        let sorted = items.sorted { start($0) < start($1) }
        let starts = sorted.map(start)
        let ends = sorted.map(end)
        let longest = zip(starts, ends).map { $1 - $0 }.max() ?? 0
        func firstIndex(after t: Double) -> Int {
            var lo = 0, hi = starts.count
            while lo < hi { let mid = (lo + hi) / 2; if starts[mid] <= t { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        func overlapping(_ t: Double) -> [Int] {
            let hi = firstIndex(after: t)
            let lo = firstIndex(after: t - longest - 1e-9)
            return (lo..<hi).filter { ends[$0] > t }
        }
        return ({ t in overlapping(t).reduce(SIMD3<Double>.zero) { $0 + value(sorted[$1], t) } },
                { t in !overlapping(t).isEmpty })
    }

    static func signal(_ hits: [Hit]) -> (extra: (Double) -> SIMD3<Double>, active: (Double) -> Bool) {
        compose(hits, start: \.t0, end: \.end) { $0.value(at: $1) }
    }

    static func signal(_ knocks: [Knock]) -> (extra: (Double) -> SIMD3<Double>, active: (Double) -> Bool) {
        compose(knocks, start: \.start, end: \.end) { $0.value(at: $1) }
    }

    /// Gravity rotated about the x axis by `degrees(t)`.
    static func tilted(_ degrees: @escaping (Double) -> Double) -> (Double) -> SIMD3<Double> {
        { t in
            let th = degrees(t) * .pi / 180
            let g = restGravity
            return SIMD3(g.x, g.y * cos(th) - g.z * sin(th), g.y * sin(th) + g.z * cos(th))
        }
    }

    /// Smoothstep ramp 0 → `degrees` between `from` and `from + seconds`.
    static func ramp(_ degrees: Double, from: Double, seconds: Double) -> (Double) -> Double {
        { t in
            let u = min(max((t - from) / seconds, 0), 1)
            return degrees * u * u * (3 - 2 * u)
        }
    }

    /// Peak HPF magnitude (the detector's own filter) in [t0, t0 + 80 ms] of each hit, as sampled.
    static func sampledPeaks(_ samples: [IMUSample], hits: [Hit], start: Double,
                             tau: Double = VoteHighPass.timeConstant(alpha100Hz: 0.95)) -> [Double] {
        var hpf = VoteHighPass()
        var m: [Double] = []
        m.reserveCapacity(samples.count)
        for (i, x) in samples.enumerated() {
            let a = SIMD3(x.x, x.y, x.z)
            if i == 0 { hpf.start(a); m.append(0); continue }
            let y = hpf.step(a, dt: x.t - samples[i - 1].t, tau: tau)
            m.append((y * y).sum().squareRoot())
        }
        let times = samples.map(\.t)
        return hits.map { h in
            let lo = start + h.t0, hi = lo + 0.08
            var best = 0.0
            var i = firstIndex(sorted: times, atLeast: lo)
            while i < times.count, times[i] <= hi { best = max(best, m[i]); i += 1 }
            return best
        }
    }

    /// First index of a sorted array whose value is ≥ `v`.
    static func firstIndex(sorted a: [Double], atLeast v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let mid = (lo + hi) / 2; if a[mid] >= v { hi = mid } else { lo = mid + 1 } }
        return lo
    }

    // MARK: - Running detectors

    static func run(_ d: any ImpactDetecting, _ samples: [IMUSample]) -> [ImpactEvent] {
        var out = samples.compactMap { d.process($0) }
        if let e = d.flush() { out.append(e) }
        return out
    }

    static func vote(_ samples: [IMUSample], slider: Double = 0.25,
                     configure: (inout VotingConfig) -> Void = { _ in }) -> [ImpactEvent] {
        var c = SensitivityScale.votingConfig(slider: slider)
        configure(&c)
        return run(VotingImpactDetector(config: c), samples)
    }

    /// Hits found: a hit counts when an unused event lies in [t0 − 5 ms, t0 + 60 ms] (trace time `start` + t0).
    /// Returns (found, extra) where extra = events not attributable to any hit.
    static func score(_ events: [ImpactEvent], hits: [Hit], start: Double) -> (found: Int, extra: Int) {
        var used = Set<Int>()
        var found = 0
        for h in hits {
            let lo = start + h.t0 - 0.005, hi = start + h.t0 + 0.06
            if let i = events.indices.first(where: { !used.contains($0) && events[$0].time >= lo && events[$0].time <= hi }) {
                used.insert(i)
                found += 1
            }
        }
        return (found, events.count - used.count)
    }
}
