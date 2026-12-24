// VoteFamilies.swift — the high-pass filter and the four voting families of VotingImpactDetector, after
// taigrr/apple-silicon-accelerometer detector.go (100 Hz), re-timed in seconds so they behave the same at
// 100, 400 or 800 Hz. All signals are the HPF magnitude m (g) or its energy m² (g²).
import Foundation

/// detector.go works in 100 Hz samples; its per-sample constants are converted with this step.
let voteReferenceDT = 0.01

// MARK: - Parameters

/// VotingConfig with every value made usable: NaN or out-of-range entries fall back to the defaults (a threshold
/// may be +∞ = "this family never votes"; windows and time constants must be finite and positive), STA/LTA scales
/// with an invalid entry are dropped (the four arrays are zipped to the shortest).
struct VoteParameters: Sendable, Equatable {
    struct Scale: Sendable, Equatable {
        var sta: Double, lta: Double, on: Double, off: Double
    }

    var hpfTau: Double
    var scales: [Scale]
    var cusumK: Double
    var cusumH: Double
    var kurtosisWindow: Double
    var kurtosisThreshold: Double
    var madZ: Double
    var votesNeeded: Int
    var minAmplitude: Double
    var majorShockG: Double
    var peakHold: Double
    var refractory: Double
    var intensityCeiling: Double

    init(_ c: VotingConfig) {
        let d = VotingConfig()
        func threshold(_ v: Double, _ fallback: Double) -> Double { v.isNaN ? fallback : v }
        func positive(_ v: Double, _ fallback: Double) -> Double { v.isFinite && v > 0 ? v : fallback }
        func nonNegative(_ v: Double, _ fallback: Double) -> Double { v.isFinite && v >= 0 ? v : fallback }

        hpfTau = VoteHighPass.timeConstant(alpha100Hz: c.hpfAlpha100Hz)
        let n = min(c.staSeconds.count, c.ltaSeconds.count, c.staLtaOn.count, c.staLtaOff.count)
        scales = (0..<n).compactMap { i in
            let s = Scale(sta: c.staSeconds[i], lta: c.ltaSeconds[i], on: c.staLtaOn[i], off: c.staLtaOff[i])
            guard s.sta.isFinite, s.sta > 0, s.lta.isFinite, s.lta > 0, !s.on.isNaN, !s.off.isNaN else { return nil }
            return s
        }
        cusumK = c.cusumK.isFinite ? c.cusumK : d.cusumK
        cusumH = c.cusumH >= 0 ? c.cusumH : d.cusumH                      // NaN fails the comparison
        kurtosisWindow = positive(c.kurtosisWindowSeconds, d.kurtosisWindowSeconds)
        kurtosisThreshold = threshold(c.kurtosisThreshold, d.kurtosisThreshold)
        madZ = threshold(c.madZ, d.madZ)
        votesNeeded = c.votesNeeded
        minAmplitude = c.minAmplitude >= 0 ? c.minAmplitude : d.minAmplitude
        majorShockG = threshold(c.majorShockG, d.majorShockG)
        peakHold = nonNegative(c.peakHold, d.peakHold)
        refractory = nonNegative(c.refractory, d.refractory)
        intensityCeiling = c.intensityCeiling.isFinite ? c.intensityCeiling : d.intensityCeiling
    }
}

// MARK: - High-pass filter

/// detector.go's first-order high-pass filter y ← α·(y + x − x_prev), re-timed: α at 100 Hz defines the time
/// constant τ = α·10 ms/(1 − α) (0.95 → 0.19 s, corner ≈ 0.84 Hz) and each step uses α(dt) = τ/(τ + dt),
/// which is exactly α at dt = 10 ms. The first sample outputs 0, so there is no gravity step at start.
struct VoteHighPass: Sendable {
    private(set) var output = SIMD3<Double>(repeating: 0)
    private var previousInput = SIMD3<Double>(repeating: 0)

    /// α outside (0, 1) is clamped to 0.01...0.9999; non-finite α means detector.go's 0.95.
    static func timeConstant(alpha100Hz a: Double) -> Double {
        let a = a.isFinite ? min(max(a, 0.01), 0.9999) : 0.95
        return a * voteReferenceDT / (1 - a)
    }

    static func gain(dt: Double, tau: Double) -> Double { tau / (tau + max(dt, 0)) }

    mutating func start(_ x: SIMD3<Double>) {
        previousInput = x
        output = SIMD3(repeating: 0)
    }

    mutating func step(_ x: SIMD3<Double>, dt: Double, tau: Double) -> SIMD3<Double> {
        output = Self.gain(dt: dt, tau: tau) * (output + x - previousInput)
        previousInput = x
        return output
    }

    /// The output `step` would give, without committing it (non-increasing timestamp: the next step's Δx then
    /// spans both samples, so nothing is lost).
    func peek(_ x: SIMD3<Double>, dt: Double, tau: Double) -> SIMD3<Double> {
        Self.gain(dt: dt, tau: tau) * (output + x - previousInput)
    }

    /// Across a gap the output decays for dt and the input is re-anchored: an orientation change while no samples
    /// arrived must not look like a step.
    mutating func reanchor(_ x: SIMD3<Double>, dt: Double, tau: Double) -> SIMD3<Double> {
        output = Self.gain(dt: dt, tau: tau) * output
        previousInput = x
        return output
    }
}

// MARK: - STA/LTA (one family, three timescales)

/// STA/LTA of the energy e = m² (detector.go: STA 3/15/50 and LTA 100/500/2000 samples at 100 Hz →
/// 0.03/0.15/0.5 s and 1/5/20 s). EMAs in seconds: avg += (1 − e^(−dt/τ))·(e − avg). A scale turns on when
/// STA/LTA > on and off when it drops below off; like detector.go, only the off → on transition is a detection,
/// so the family votes for `hold` seconds after an onset of any scale (a slow energy rise or a steady vibration
/// does not keep voting).
struct StaLtaBank: Sendable {
    /// g²: floor of the LTA in the ratio (≈ 0.1 mg rms; resting noise is ≈ 1 mg) — keeps a noise-free signal finite.
    static let energyFloor = 1e-8

    private(set) var sta: [Double] = []
    private(set) var lta: [Double] = []
    private(set) var active: [Bool] = []
    private(set) var lastOnset = -Double.infinity

    var count: Int { sta.count }

    /// Matches the number of scales, keeping existing state (new scales copy the last one, or the floor).
    mutating func resize(_ n: Int) {
        while sta.count > n { sta.removeLast(); lta.removeLast(); active.removeLast() }
        while sta.count < n {
            sta.append(sta.last ?? Self.energyFloor)
            lta.append(lta.last ?? Self.energyFloor)
            active.append(false)
        }
    }

    /// Start from a steady state at energy `e` (detector.go starts the LTA at 1e-10, which makes every scale fire
    /// at start-up and the 20 s scale stay on for half a minute).
    mutating func seed(energy e: Double) {
        let v = max(e.isFinite ? e : 0, Self.energyFloor)
        for i in sta.indices { sta[i] = v; lta[i] = v; active[i] = false }
        lastOnset = -.infinity
    }

    mutating func update(energy e: Double, dt: Double, at t: Double, scales: [VoteParameters.Scale]) {
        for i in sta.indices where i < scales.count {
            let s = scales[i]
            sta[i] += -expm1(-dt / s.sta) * (e - sta[i])
            lta[i] += -expm1(-dt / s.lta) * (e - lta[i])
            let r = ratio(i)
            if !active[i], r > s.on {
                active[i] = true
                lastOnset = t
            } else if active[i], r < s.off {
                active[i] = false
            }
        }
    }

    func ratio(_ i: Int) -> Double { sta[i] / max(lta[i], Self.energyFloor) }

    func voted(at t: Double, hold: Double) -> Bool { t - lastOnset <= hold }

    mutating func clear() {
        for i in sta.indices { sta[i] = Self.energyFloor; lta[i] = Self.energyFloor; active[i] = false }
        lastOnset = -.infinity
    }
}

// MARK: - CUSUM

/// detector.go CUSUM on m: μ ← μ + 0.0001·(m − μ) per 100 Hz sample (τ = 100 s), then S⁺ ← max(0, S⁺ + m − μ − k);
/// S⁺ > h is a detection and resets S⁺. Re-timed: μ uses its time constant in seconds and every increment is
/// weighted by dt/10 ms, so k and h keep their per-100-Hz-sample meaning at any rate. Only the upward side
/// votes: an impact raises m, while detector.go's S⁻ detects a sudden drop below the mean.
///
/// Fires closer than `hold` apart form a run. The family votes for a sudden shift only: within `hold` of a fire
/// whose run is at most `runLimit` old. With μ adapting over 100 s, a steady vibration or a slow tilt makes S⁺
/// fire on nearly every sample for as long as it lasts; that is a level change, and voting through it would hand
/// every vibration peak a free vote.
struct CusumDetector: Sendable {
    private(set) var mean = 0.0
    private(set) var positive = 0.0
    private(set) var lastFire = -Double.infinity
    private(set) var runStart = -Double.infinity

    mutating func seed(mean m: Double) {
        mean = m.isFinite ? m : 0
        positive = 0
        lastFire = -.infinity
        runStart = -.infinity
    }

    mutating func update(_ m: Double, dt: Double, at t: Double, k: Double, h: Double, meanTau: Double, hold: Double) {
        mean += -expm1(-dt / meanTau) * (m - mean)
        positive = max(0, positive + dt / voteReferenceDT * (m - mean - k))
        if positive > h {
            positive = 0
            if t - lastFire > hold { runStart = t }
            lastFire = t
        }
    }

    func voted(at t: Double, hold: Double, runLimit: Double) -> Bool {
        t - lastFire <= hold && lastFire - runStart <= runLimit
    }
}

// MARK: - Kurtosis

/// Kurtosis of m over the last `span` seconds (detector.go: 100 samples at 100 Hz, threshold 6):
/// K = m₄/m₂² (not excess — Gaussian ≈ 3, the magnitude of 3-axis noise ≈ 3.1). detector.go re-evaluates it
/// every 10 samples; here the power sums are running (rebuilt exactly once per window turnover against drift),
/// so K is current on every sample and the vote has no 100 ms latency at 800 Hz.
struct RunningKurtosis: Sendable {
    private var window = TimedWindow()
    private var s1 = 0.0, s2 = 0.0, s3 = 0.0, s4 = 0.0
    private var appendsSinceRebuild = 0

    var count: Int { window.count }

    mutating func add(_ v: Double, at t: Double, span: Double) {
        window.append(v, at: t)
        let v2 = v * v
        s1 += v; s2 += v2; s3 += v2 * v; s4 += v2 * v2
        while let r = window.removeOldest(ifAtOrBefore: t - span) {
            let r2 = r * r
            s1 -= r; s2 -= r2; s3 -= r2 * r; s4 -= r2 * r2
        }
        appendsSinceRebuild += 1
        if appendsSinceRebuild >= max(window.count, 256) { rebuild() }
    }

    /// 0 for fewer than 2 values or a (numerically) constant window.
    var value: Double {
        let n = Double(window.count)
        guard n >= 2 else { return 0 }
        let mean = s1 / n, e2 = s2 / n, e3 = s3 / n, e4 = s4 / n
        let m2 = e2 - mean * mean
        guard m2 > 0, m2 > e2 * 1e-9 else { return 0 }
        let mm = mean * mean
        let m4 = e4 - 4 * mean * e3 + 6 * mm * e2 - 3 * mm * mm
        return max(m4, 0) / (m2 * m2)
    }

    mutating func clear() {
        window.removeAll()
        s1 = 0; s2 = 0; s3 = 0; s4 = 0
        appendsSinceRebuild = 0
    }

    private mutating func rebuild() {
        s1 = 0; s2 = 0; s3 = 0; s4 = 0
        for v in window.current {
            let v2 = v * v
            s1 += v; s2 += v2; s3 += v2 * v; s4 += v2 * v2
        }
        appendsSinceRebuild = 0
    }
}

// MARK: - Peak / MAD

/// detector.go Peak/MAD: median and MAD of m over the last `span` seconds (200 samples at 100 Hz), σ = 1.4826·MAD;
/// a sample votes when |m − median|/σ > z. detector.go scores only every 10th sample; here the robust baseline is
/// refreshed every `interval` seconds (10 samples at 100 Hz) and every sample is scored against it. The baseline
/// needs a quarter of the window (detector.go: 50 of 200 samples).
struct PeakMAD: Sendable {
    private var window = TimedWindow()
    private var scratch: [Double] = []
    private(set) var median = 0.0
    private(set) var sigma = Double.infinity
    private(set) var hasBaseline = false
    private var lastRefresh = -Double.infinity

    var count: Int { window.count }

    mutating func add(_ v: Double, at t: Double, span: Double) {
        window.append(v, at: t)
        while window.removeOldest(ifAtOrBefore: t - span) != nil {}
    }

    /// Recomputes median and MAD when `interval` has passed and the window covers ≥ span/4 since `start`.
    mutating func refreshIfDue(at t: Double, interval: Double, span: Double, start: Double) {
        guard t - lastRefresh >= interval, t - start >= span / 4 - 1e-9, !window.isEmpty else { return }
        lastRefresh = t
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: window.current)
        let med = OrderStatistics.upperMedian(selecting: &scratch)
        for i in scratch.indices { scratch[i] = abs(scratch[i] - med) }
        let mad = OrderStatistics.upperMedian(selecting: &scratch)
        median = med
        sigma = 1.4826 * mad + 1e-30
        hasBaseline = true
    }

    /// Robust z-score of `v` against the last baseline (0 before the first one).
    func z(_ v: Double) -> Double { hasBaseline ? abs(v - median) / sigma : 0 }

    /// Upper median of the current window (seeding the STA/LTA and CUSUM baselines), nil when empty.
    mutating func windowMedian() -> Double? {
        guard !window.isEmpty else { return nil }
        scratch.removeAll(keepingCapacity: true)
        scratch.append(contentsOf: window.current)
        return OrderStatistics.upperMedian(selecting: &scratch)
    }

    mutating func clear() {
        window.removeAll()
        median = 0
        sigma = .infinity
        hasBaseline = false
        lastRefresh = -.infinity
    }
}
