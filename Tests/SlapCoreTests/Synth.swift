// Synth.swift — synthetic 800 Hz accelerometer traces with a seeded RNG (no recorded data needed).
import Foundation
@testable import SlapCore

/// Resting orientation measured on the Air lying flat (probe-kit/accel/README.md).
let restGravity = SIMD3<Double>(0.075, 0.004, -1.006)

/// A damped sinusoid starting at `t0` (cosine phase, so the sample on t0 carries the full amplitude).
/// With `rise` > 0 the hit first ramps up (quarter sine) and peaks at t0 + rise, as real slaps do: the
/// detector then triggers on the rising edge and only the peak hold finds the true peak.
struct Impulse {
    var t0: Double
    var amplitude: Double          // g
    var frequency: Double = 150    // Hz
    var decay: Double = 0.020      // s (e-folding time)
    var rise: Double = 0           // s, onset-to-peak time
    var direction = SIMD3<Double>(0.2, 0.1, 0.975)

    func value(at t: Double) -> SIMD3<Double> {
        let d = t - t0
        guard d >= -1e-9, d < rise + decay * 12 else { return .zero }
        let u = direction / (direction * direction).sum().squareRoot()
        if rise > 0, d < rise { return u * (amplitude * sin(.pi / 2 * max(d, 0) / rise)) }
        let r = max(d - rise, 0)
        return u * (amplitude * exp(-r / decay) * cos(2 * .pi * frequency * r))
    }
}

/// A Gaussian bump (typing-like knock): peak `amplitude` at `tc`, width sigma, with a small rebound.
struct Bump {
    var tc: Double
    var amplitude: Double
    var sigma: Double = 0.007
    var direction = SIMD3<Double>(0.1, 0.05, 1)

    func value(at t: Double) -> SIMD3<Double> {
        let d = t - tc
        guard abs(d) < sigma * 10 else { return .zero }
        let u = direction / (direction * direction).sum().squareRoot()
        let main = exp(-d * d / (2 * sigma * sigma))
        let reb = -0.3 * exp(-(d - 3 * sigma) * (d - 3 * sigma) / (2 * sigma * sigma))
        return u * (amplitude * (main + reb))
    }
}

struct Synth {
    var rng: SplitMix64
    var rate = 800.0
    var noise = 0.001              // g, σ per axis
    var start = 1000.0             // MonotonicClock-like origin (s)
    var timestampJitter = 0.0      // s, σ of per-sample timestamp jitter

    init(seed: UInt64) { rng = SplitMix64(seed: seed) }

    mutating func uniform() -> Double { Double(rng.next() >> 11) * 0x1.0p-53 }

    mutating func gaussian() -> Double {
        let u1 = max(uniform(), 1e-300), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }

    /// Samples on the grid start + k/rate for `duration` seconds; acceleration = gravity(t) + extra(t) + noise.
    mutating func trace(duration: Double,
                        gravity: (Double) -> SIMD3<Double> = { _ in restGravity },
                        extra: (Double) -> SIMD3<Double> = { _ in .zero }) -> [IMUSample] {
        let n = Int((duration * rate).rounded())
        var out: [IMUSample] = []
        out.reserveCapacity(n)
        for k in 0..<n {
            let rel = Double(k) / rate
            let a = gravity(rel) + extra(rel) + SIMD3(gaussian(), gaussian(), gaussian()) * noise
            let jitter = timestampJitter > 0 ? gaussian() * timestampJitter : 0
            out.append(IMUSample(t: start + rel + jitter, x: a.x, y: a.y, z: a.z, seq: UInt16(truncatingIfNeeded: k)))
        }
        return out
    }
}

/// Sum of impulses as an `extra` closure.
func impulses(_ list: [Impulse]) -> (Double) -> SIMD3<Double> {
    { t in list.reduce(SIMD3<Double>.zero) { $0 + $1.value(at: t) } }
}

/// Gravity rotated about the x axis by `degrees(t)`.
func tilted(_ degrees: @escaping (Double) -> Double) -> (Double) -> SIMD3<Double> {
    { t in
        let th = degrees(t) * .pi / 180
        let g = restGravity
        return SIMD3(g.x, g.y * cos(th) - g.z * sin(th), g.y * sin(th) + g.z * cos(th))
    }
}

/// Runs a fresh detector over the samples and flushes a pending window at the end.
func detect(_ samples: [IMUSample], _ config: DetectorConfig) -> [ImpactEvent] {
    let d = ImpactDetector(config: config)
    var out = samples.compactMap { d.process($0) }
    if let e = d.flush() { out.append(e) }
    return out
}

func detect(_ samples: [IMUSample], _ preset: SensitivityPreset) -> [ImpactEvent] {
    detect(samples, DetectorConfig.preset(preset))
}
