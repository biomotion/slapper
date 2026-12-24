// ImpactDetector.swift — gravity removal + amplitude/jerk impact detector. The design and the starting
// thresholds follow AbdullahFID/MacSlapApp (THIRD_PARTY_NOTICES.md).
import Foundation

/// Gravity-removal + amplitude/jerk detector with adaptive noise floor, peak hold and refractory period.
/// Not thread-safe: feed it from a single queue (the accelerometer queue).
///
/// Per sample, with dt taken from the sample timestamps (never the callback arrival time: after a
/// restart the SPU may deliver 8-sample batches every 10 ms):
///
///     g   ← α·g + (1 − α)·a,  α = exp(−dt / gravityTau)    frozen while a peak-hold window is open or m ≥ thr
///     lin = a − g,  m = |lin|,  j = (|Δlin.x| + |Δlin.y| + |Δlin.z|) / dt
///     thr = max(ampThreshold, floor + noiseK·dev)           floor/dev: EMAs of m (τ = noiseTau) while idle
///     trigger: (m ≥ thr AND j ≥ jerkThreshold) OR m ≥ hardThreshold   (not during warm-up/refractory)
///
/// An m ≥ thr episode longer than `sustainedLimit` (a tilt or handling) unfreezes gravity and cannot
/// trigger; dt > `maxGap` is a discontinuity (no jerk across it) and dt > `restartGap` restarts warm-up.
/// An episode triggers at most once: after a trigger, m must drop below thr before the next one (a quick
/// tilt reaches hardThreshold late in its episode, so the refractory period can end before it is sustained).
///
/// After a trigger the peak m and j are held for `peakHold` seconds; the call that closes the window
/// returns the event, and further triggers are ignored until trigger + peakHold + refractory.
///
/// Jerk is in g/s and therefore depends on the sample rate: the thresholds assume ≈800 Hz input. The same
/// hit sampled at 100–400 Hz yields a smaller Σ|Δlin|/dt, so presets tuned at 800 Hz under-trigger there.
public final class ImpactDetector {
    public var config: DetectorConfig

    /// dt above this (s) is a gap/stall: no jerk and no EMA update across it; the gravity estimate is kept.
    public var maxGap: Double = 0.05
    /// dt above this (s), e.g. after system sleep, restarts the detector: gravity is re-initialised from the
    /// next sample and warm-up starts again (the Mac may have been moved while no samples arrived).
    public var restartGap: Double = 1.0
    /// m ≥ threshold lasting longer than this (s) is treated as an orientation change or handling, not an
    /// impact: gravity tracking resumes and that episode can no longer trigger. Without it, a quick tilt
    /// freezes the estimate for good, |lin| stays at the tilt's chord and fires hardThreshold every
    /// peakHold + refractory (a permanent lock-up). Real impacts trigger at their onset, well within it.
    public var sustainedLimit: Double = 0.25

    /// Smallest dt (s) used for jerk, so a near-duplicate timestamp cannot explode Σ|Δlin|/dt.
    private static let minJerkDT = 0.000_25
    /// Tolerance for the peak-hold window edge (timestamps are regularised to 1250 µs steps).
    private static let windowEpsilon = 1e-6

    // Stream state
    private var started = false
    private var t0 = 0.0                       // first sample after start/reset/restart (warm-up origin)
    private var lastT = 0.0
    private var g = SIMD3<Double>(repeating: 0)
    private var prevLin: SIMD3<Double>?        // reference for jerk (re-anchored after a gap)
    private var aboveSince: Double?            // start of the current m ≥ threshold episode
    private var episodeFired = false           // a trigger happened since m was last below the threshold

    // Adaptive noise floor
    private var floor = 0.0
    private var dev = 0.0

    // Peak hold / refractory
    private var inWindow = false
    private var triggerT = 0.0
    private var peakM = 0.0
    private var peakJ = 0.0
    private var refractoryUntil = -Double.infinity

    // Meters
    private var lastM = 0.0
    private var lastJ = 0.0

    public init(config: DetectorConfig) { self.config = config }

    /// Feed samples in timestamp order. Returns an event when a peak-hold window closes.
    public func process(_ sample: IMUSample) -> ImpactEvent? {
        guard sample.t.isFinite, sample.x.isFinite, sample.y.isFinite, sample.z.isFinite else { return nil }
        let t = sample.t
        let a = SIMD3(sample.x, sample.y, sample.z)
        guard started else { begin(at: t, a); return nil }

        let dt = t - lastT
        if dt > restartGap {
            // Long stall: report what was pending (peak samples are all before the gap), then start over.
            let pending = closeWindow()
            begin(at: t, a)
            return pending
        }
        let continuous = dt > 0 && dt <= maxGap
        if dt > 0 { lastT = t }

        // Gravity estimate, frozen during impacts: while a window is open, or m ≥ threshold for at most
        // sustainedLimit (a longer episode is a tilt/handling, so tracking resumes).
        let thr = currentThreshold
        var lin = a - g
        var m = Self.norm(lin)
        if m >= thr {
            if aboveSince == nil { aboveSince = t }
        } else {
            aboveSince = nil
            episodeFired = false
        }
        let sustained = aboveSince.map { t - $0 > sustainedLimit } ?? false
        let frozen = inWindow || (aboveSince != nil && !sustained)
        if continuous && !frozen {
            let k = exp(-dt / config.gravityTau)
            g = k * g + (1 - k) * a
            lin = a - g
            m = Self.norm(lin)
        }

        // Jerk of the gravity-removed signal; undefined across a gap or a non-increasing timestamp.
        // A non-increasing timestamp keeps the previous reference, so the next dt and Δlin stay paired.
        var j = 0.0
        if continuous, let p = prevLin {
            let d = lin - p
            j = (abs(d.x) + abs(d.y) + abs(d.z)) / max(dt, Self.minJerkDT)
        }
        if dt > 0 { prevLin = lin }
        lastM = m
        lastJ = j

        // Peak-hold window.
        var event: ImpactEvent?
        if inWindow {
            let age = t - triggerT
            if age <= config.peakHold + Self.windowEpsilon {
                peakM = max(peakM, m)
                peakJ = max(peakJ, j)
            }
            if age >= config.peakHold - Self.windowEpsilon { event = closeWindow() }
            if inWindow { return nil }
        }

        let idle = t >= refractoryUntil
        if idle && continuous && m < thr {
            let k = exp(-dt / config.noiseTau)
            floor = k * floor + (1 - k) * m
            dev = k * dev + (1 - k) * abs(m - floor)
        }

        let warm = t - t0 >= config.warmup
        if idle && warm && !sustained && !episodeFired {
            let thrNow = currentThreshold
            if (m >= thrNow && j >= config.jerkThreshold) || m >= config.hardThreshold {
                inWindow = true
                episodeFired = true
                triggerT = t
                peakM = m
                peakJ = j
                if config.peakHold <= 0 { event = closeWindow() }
            }
        }
        return event
    }

    /// Forget all state (gravity estimate, noise floor, pending peak) and restart warm-up.
    public func reset() {
        started = false
        prevLin = nil
        aboveSince = nil
        episodeFired = false
        floor = 0
        dev = 0
        inWindow = false
        peakM = 0
        peakJ = 0
        refractoryUntil = -.infinity
        lastM = 0
        lastJ = 0
    }

    /// Closes a pending peak-hold window now (e.g. at the end of a recorded trace). Nil if none is open.
    public func flush() -> ImpactEvent? { closeWindow() }

    /// Most recent gravity-removed |a| in g (for a live meter).
    public var lastLinearG: Double { lastM }

    /// Current effective amplitude threshold in g (adaptive floor or config, whichever is higher).
    public var currentThreshold: Double { max(config.ampThreshold, floor + config.noiseK * dev) }

    /// Most recent jerk Σ|Δlin|/dt in g/s (0 right after a gap).
    public var lastJerk: Double { lastJ }

    /// Adaptive noise floor (EMA of m while idle), in g.
    public var noiseFloor: Double { floor }

    /// True during the warm-up after start/reset/restart, when no trigger is possible.
    public var isWarmingUp: Bool { !started || lastT - t0 < config.warmup }

    /// True while a peak-hold window is open (an event is pending).
    public var isImpactPending: Bool { inWindow }

    // MARK: - Private

    private func begin(at t: Double, _ a: SIMD3<Double>) {
        reset()
        started = true
        t0 = t
        lastT = t
        g = a
        prevLin = SIMD3(repeating: 0)
    }

    private func closeWindow() -> ImpactEvent? {
        guard inWindow else { return nil }
        inWindow = false
        refractoryUntil = triggerT + max(0, config.peakHold) + max(0, config.refractory)
        let c = config
        let tier: ImpactTier = peakM < c.tapMax ? .tap : (peakM < c.slapMax ? .slap : .punch)
        let span = c.intensityCeiling - c.ampThreshold
        let raw = span > 0 ? (peakM - c.ampThreshold) / span : (peakM >= c.ampThreshold ? 1 : 0)
        let intensity = min(max(raw, 0), 1)
        return ImpactEvent(time: triggerT, peakG: peakM, peakJerk: peakJ, tier: tier, intensity: intensity)
    }

    private static func norm(_ v: SIMD3<Double>) -> Double { (v * v).sum().squareRoot() }
}

// Documented single-queue use; lets Swift 6 callers hop to the accelerometer queue with the detector.
extension ImpactDetector: @unchecked Sendable {}
