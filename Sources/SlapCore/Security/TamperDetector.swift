// TamperDetector.swift — motion detection while armed, at ≈100 Hz
// (deliberately not the 800 Hz slap detector: Anti-Theft can stay armed for hours).
// See docs/ARCHITECTURE.md §5.7. Tested with synthetic traces in
// Tests/SlapCoreTests/Security.
import Foundation

public struct TamperConfig: Sendable, Equatable {
    /// Linear-acceleration threshold (g) after gravity removal: sensitivity 1 → 0.02 g, 0 → 0.25 g (geometric).
    public var linearG: Double
    /// Tilt of the gravity vector away from the armed baseline (°): sensitivity 1 → 3°, 0 → 20°.
    public var tiltDegrees: Double
    /// Lid angle change from the armed baseline (°) that counts as tamper.
    public var lidDegrees: Double = 5
    /// Baseline settling time after (re)arming (s).
    public var settle: Double = 2
    /// At most one reason per this many seconds (s), accelerometer and lid together.
    public var minInterval: Double = 0.5
    /// Lid readings count (AntiTheftSettings.lidTriggers); off → ingestLid always returns nil.
    public var lidEnabled: Bool = true
    /// Gravity estimate: one-pole low-pass of the 100 Hz steps (s). Long enough that a push or a lift is not
    /// absorbed; slow drift (temperature, a very slow rotation) is, and the tilt check catches the rotation.
    public var gravityTau: Double = 1.0
    /// Smoothing of the linear acceleration (s): body motion (pushes, lifting, carrying: below ≈5 Hz) passes,
    /// chassis vibration (fans, the siren through the speakers) and single-sample spikes are damped.
    public var linearTau: Double = 0.03
    /// Fast gravity estimate (s) that seeds the slow one and both baselines when the settle window ends, so a
    /// Mac moved late in the window is not compared against a lagging estimate.
    public var settleTau: Double = 0.1

    /// Threshold ends: (sensitivity 0, sensitivity 1).
    public static let linearGRange = (least: 0.25, most: 0.02)
    public static let tiltRange = (least: 20.0, most: 3.0)

    public init(sensitivity: Double) {
        let s = sensitivity.isFinite ? min(max(sensitivity, 0), 1) : AntiTheftSettings().sensitivity
        linearG = Self.geometric(Self.linearGRange.least, Self.linearGRange.most, s)
        tiltDegrees = Self.geometric(Self.tiltRange.least, Self.tiltRange.most, s)
    }

    /// Sensitivity and the lid switch of the Anti-Theft settings.
    public init(settings: AntiTheftSettings) {
        self.init(sensitivity: settings.sensitivity)
        lidEnabled = settings.lidTriggers
    }

    /// Log-linear between the ends, exact at both.
    static func geometric(_ least: Double, _ most: Double, _ s: Double) -> Double {
        if s <= 0 { return least }
        if s >= 1 { return most }
        return least * pow(most / least, s)
    }

    // Effective values: a NaN or negative threshold in a hand-built config must not switch detection off
    // silently (NaN compares false), so those fall back to the default sensitivity's values.
    var effectiveLinearG: Double { linearG.isFinite && linearG > 0 ? linearG : TamperConfig(sensitivity: 0.5).linearG }
    var effectiveTilt: Double {
        tiltDegrees.isFinite && tiltDegrees > 0 ? tiltDegrees : TamperConfig(sensitivity: 0.5).tiltDegrees
    }
    var effectiveLidDegrees: Double { lidDegrees.isFinite && lidDegrees > 0 ? lidDegrees : 5 }
    var effectiveSettle: Double { settle.isFinite ? max(0, settle) : 2 }
    var effectiveMinInterval: Double { minInterval.isFinite ? max(0, minInterval) : 0.5 }
}

/// Accelerometer and hinge → TamperReason, at most once per `minInterval`.
///
/// - 100 Hz steps: samples are averaged until ≥ 9 ms have passed since the last step, so 50–800 Hz input
///   behaves the same (800 Hz while Slap Mode runs too, 100 Hz otherwise; docs/ARCHITECTURE.md §5.1).
/// - Gravity: low-pass (`gravityTau`), the running mean during the first 10 steps after a (re)start.
///   Linear acceleration: step − gravity, smoothed (`linearTau`). A gap > 0.25 s (sensor paused, sleep) or a
///   clock step restarts the filters; the baselines stay, so a Mac turned over while the sensor was off still
///   triggers on the tilt once the filter has warmed up again.
/// - Session: `rebaseline(at:)` (or the first input) opens the settle window; nothing fires inside it. Its end
///   takes the baselines: the fast gravity estimate (`settleTau`, which also re-seeds the slow one and clears
///   the linear part), and the last lid angle seen inside the window.
/// - Fires on |linear| ≥ linearG, tilt from the baseline ≥ tiltDegrees, or |lid − baseline| ≥ lidDegrees.
///   A tilt or lid trigger moves that baseline to the current value: a Mac left in a new position is reported
///   once (then again for every further threshold step), not every 0.5 s forever — so the alarm can time out.
/// - Not thread-safe (value type): the app feeds accelerometer samples and lid readings from one queue.
///   All times are MonotonicClock seconds (IMUSample.t, LidReading.t, rebaseline(at:)).
public struct TamperDetector: Sendable {
    public var config: TamperConfig

    // 100 Hz step accumulator.
    private var sum = SIMD3<Double>(0, 0, 0)
    private var count = 0
    private var lastStepT: Double?
    /// Gravity estimates (slow: linear removal and tilt; fast: settle baseline) and smoothed linear acceleration (g).
    private var gravity: SIMD3<Double>?
    private var fastGravity = SIMD3<Double>(0, 0, 0)
    private var linear = SIMD3<Double>(0, 0, 0)
    /// Steps since the filter (re)started, capped at `warmupSteps`.
    private var warm = 0
    /// Start of the settle window; nil until rebaseline(at:) or the first input.
    private var settleStart: Double?
    private var gravityBaseline: SIMD3<Double>?
    private var lidBaseline: Double?
    /// Last lid angle inside the settle window (becomes the baseline).
    private var lidSettled: Double?
    private var lastFire: Double?

    /// A step closes once this much time has passed (s): 90 % of 10 ms tolerates timestamp jitter at 100 Hz.
    static let minStep = 0.009
    static let maxGap = 0.25
    static let warmupSteps = 10
    /// A clock step back by more than this (s) forgets the last trigger time (rate limit).
    static let clockStepBack = 1.0

    public init(config: TamperConfig) {
        self.config = config
    }

    /// Accelerometer sample (any rate ≥ 50 Hz). Returns a reason at most once per 0.5 s.
    public mutating func ingest(_ sample: IMUSample) -> TamperReason? {
        let t = sample.t
        guard t.isFinite, sample.x.isFinite, sample.y.isFinite, sample.z.isFinite else { return nil }
        let a = SIMD3(sample.x, sample.y, sample.z)
        if settleStart == nil { settleStart = t }
        guard let last = lastStepT, gravity != nil, t - last <= Self.maxGap, t >= last - Self.maxGap else {
            restartFilter(at: t, with: a)
            return nil
        }
        sum += a
        count += 1
        let dt = t - last
        guard dt >= Self.minStep else { return nil }
        let mean = sum / Double(count)
        sum = SIMD3(0, 0, 0)
        count = 0
        lastStepT = t
        return step(mean, dt: dt, at: t)
    }

    public mutating func ingestLid(_ reading: LidReading) -> TamperReason? {
        let t = reading.t
        guard config.lidEnabled, t.isFinite, reading.angle.isFinite else { return nil }
        if settleStart == nil { settleStart = t }
        guard let start = settleStart, t >= start + settleSpan else {
            lidSettled = reading.angle
            return nil
        }
        let base: Double
        if let b = lidBaseline {
            base = b
        } else if let settled = lidSettled {
            lidBaseline = settled
            base = settled
        } else {
            lidBaseline = reading.angle                // no reading inside the window: this one is the baseline
            return nil
        }
        let delta = reading.angle - base
        guard abs(delta) >= config.effectiveLidDegrees, mayFire(at: t) else { return nil }
        lastFire = t
        lidBaseline = reading.angle
        return .lidMoved(degrees: delta)
    }

    /// New baseline (gravity vector, lid angle) — call when arming.
    public mutating func rebaseline(at t: Double) {
        settleStart = t.isFinite ? t : nil
        gravityBaseline = nil
        lidBaseline = nil
        lidSettled = nil
        lastFire = nil
    }

    // MARK: - Internals

    private var settleSpan: Double { config.effectiveSettle }

    private mutating func restartFilter(at t: Double, with a: SIMD3<Double>) {
        gravity = a
        fastGravity = a
        linear = SIMD3(0, 0, 0)
        warm = 1
        sum = SIMD3(0, 0, 0)
        count = 0
        lastStepT = t
    }

    private mutating func step(_ a: SIMD3<Double>, dt: Double, at t: Double) -> TamperReason? {
        guard var g = gravity else { return nil }
        let residual = a - g
        let warming = warm < Self.warmupSteps
        if warming { warm += 1 }
        let warmup = warming ? 1 / Double(warm) : 0
        g += residual * max(Self.alpha(dt, config.gravityTau, fallback: 1.0), warmup)
        gravity = g
        fastGravity += (a - fastGravity) * max(Self.alpha(dt, config.settleTau, fallback: 0.1), warmup)
        guard !warming else { return nil }
        linear += (residual - linear) * Self.alpha(dt, config.linearTau, fallback: 0.03)
        return evaluate(gravity: g, linearG: Self.length(linear), at: t)
    }

    private mutating func evaluate(gravity g: SIMD3<Double>, linearG: Double, at t: Double) -> TamperReason? {
        guard let start = settleStart, t >= start + settleSpan else { return nil }
        guard let base = gravityBaseline else {
            // End of the settle window: start from where the Mac rests now, not from the lagging slow estimate.
            gravity = fastGravity
            gravityBaseline = fastGravity
            linear = SIMD3(0, 0, 0)
            return nil
        }
        let tilt = Self.degrees(between: g, and: base)
        let linearHit = linearG >= config.effectiveLinearG
        let tiltHit = tilt >= config.effectiveTilt
        guard linearHit || tiltHit, mayFire(at: t) else { return nil }
        lastFire = t
        if tiltHit { gravityBaseline = g }
        return .motion(peakG: linearG, tiltDegrees: tilt)
    }

    private func mayFire(at t: Double) -> Bool {
        guard let last = lastFire else { return true }
        return t - last >= config.effectiveMinInterval || t < last - Self.clockStepBack
    }

    /// One-pole smoothing factor for a step of dt; a non-finite or non-positive τ uses the fallback.
    static func alpha(_ dt: Double, _ tau: Double, fallback: Double) -> Double {
        1 - exp(-dt / (tau.isFinite && tau > 0 ? max(tau, 1e-4) : fallback))
    }

    static func length(_ v: SIMD3<Double>) -> Double { (v * v).sum().squareRoot() }

    /// Angle between two vectors (°), stable for small angles.
    static func degrees(between a: SIMD3<Double>, and b: SIMD3<Double>) -> Double {
        let c = SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
        let s = length(c), d = (a * b).sum()
        guard s > 0 || d != 0 else { return 0 }
        return atan2(s, d) * 180 / .pi
    }
}
