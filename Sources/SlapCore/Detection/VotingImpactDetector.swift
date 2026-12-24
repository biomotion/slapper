// VotingImpactDetector.swift — SlapMac's "5 algorithms vote" detector, after spank / taigrr detector.go,
// re-timed for ≈800 Hz input. See docs/ARCHITECTURE.md §5.2.
import Foundation

/// Parameters of the voting detector. Window lengths are in SECONDS (detector.go counts samples at 100 Hz:
/// STA 3/15/50 and LTA 100/500/2000 samples → 0.03/0.15/0.5 s and 1/5/20 s), so the detector works at any rate.
public struct VotingConfig: Sendable, Equatable, Codable {
    /// High-pass filter α at 100 Hz (detector.go 0.95); converted to a time constant internally.
    public var hpfAlpha100Hz: Double = 0.95
    public var staSeconds: [Double] = [0.03, 0.15, 0.5]
    public var ltaSeconds: [Double] = [1, 5, 20]
    public var staLtaOn: [Double] = [3.0, 2.5, 2.0]
    public var staLtaOff: [Double] = [1.5, 1.3, 1.2]
    public var cusumK: Double = 0.0005
    public var cusumH: Double = 0.01
    public var kurtosisWindowSeconds: Double = 1.0
    public var kurtosisThreshold: Double = 6
    public var madZ: Double = 2.0
    /// Votes needed (of 4 detector families after the HPF; the 3 STA/LTA timescales count as one family).
    public var votesNeeded: Int = 2
    /// Minimum HPF peak (g) for any vote to count — the user's sensitivity threshold (spank default 0.05 g).
    public var minAmplitude: Double = 0.05
    /// ≥ 4 votes and above this (g) → .punch (detector.go "major shock").
    public var majorShockG: Double = 0.05
    /// Peak-hold and refractory as in DetectorConfig.
    public var peakHold: Double = 0.05
    public var refractory: Double = 0.14
    public var intensityCeiling: Double = 0.8

    public init() {}
}

/// HPF → {STA/LTA at 3 timescales, CUSUM, kurtosis, peak/MAD} vote. Emits ImpactEvent with the same
/// semantics as ImpactDetector (trigger time, peak g, tier, intensity) so the gate, cooldown and play modes
/// do not care which engine runs. Not thread-safe (single queue).
///
/// Per sample, with dt from the sample timestamps (Voting/VoteFamilies.swift has the per-family details):
///
///     y   ← α(dt)·(y + a − a_prev),  α(dt) = τ/(τ + dt),  τ = α₁₀₀·10 ms/(1 − α₁₀₀) = 0.19 s   (gravity removal)
///     m   = |y|   (g, "lastLinearG"),  j = Σ|Δy|/dt (g/s, reported as peakJerk)
///     votes: STA/LTA onset (any of 3 scales) within voteHold · CUSUM fire within voteHold, run ≤ 0.1 s old ·
///            kurtosis(m, 1 s) > 6 · |m − median|/(1.4826·MAD) > 2 over 2 s
///     trigger: m ≥ minAmplitude AND votes ≥ votesNeeded   (not during warm-up/refractory, once per episode)
///
/// Every window and time constant is in seconds (from the timestamps), so 100, 400 and 800 Hz input give the
/// same decisions for the same physical hit; the time-based windows hold seconds × the actual rate samples.
/// The STA/LTA and CUSUM baselines are seeded with the warm-up median (detector.go's cold start makes every
/// scale fire at start-up). Votes only count while m ≥ minAmplitude ("minimum HPF peak for any vote to count").
///
/// Peak hold, refractory, episodes and discontinuities follow ImpactDetector: after a trigger the peak m and j and
/// the union of the families that voted are held for `peakHold`; the call that closes the window returns the
/// event, and no trigger is possible until trigger + peakHold + refractory. An m ≥ minAmplitude episode (ending
/// when m < episodeRelease·minAmplitude) triggers at most once and cannot trigger once it lasted longer than
/// `sustainedLimit` (a tilt or handling). dt > maxGap re-anchors the filter (no step across the gap),
/// |dt| > restartGap restarts warm-up, and a non-increasing timestamp is scored without being committed to the
/// filter or the families.
///
/// Tier: by peak g like ImpactDetector (tap < tapMax ≤ slap < slapMax ≤ punch), and .punch additionally needs
/// detector.go's "major shock" (all 4 families voted in the hold window and peak > majorShockG), otherwise it is
/// reported as .slap. Intensity: (peak − minAmplitude)/(ceiling − minAmplitude), clamped to 0...1, with
/// ceiling = max(intensityCeiling, minIntensityCeilingRatio × minAmplitude): toward 「全力一擊」 the slider's
/// threshold (up to 1 g) passes the fixed 0.8 g ceiling, and the ceiling then follows the threshold so the
/// volume still grows with force instead of every hit playing at full volume.
///
/// Unlike the jerk engine there is no onset-sharpness test: like spank, a fast tilt or picking the Mac up can
/// trigger once at its onset when its high-passed amplitude exceeds minAmplitude (tools/CALIBRATION.md).
public final class VotingImpactDetector: ImpactDetecting {
    public var config: VotingConfig {
        didSet {
            params = VoteParameters(config)
            staLta.resize(params.scales.count)
        }
    }

    /// No trigger for this long (s) after start/reset/restart. At its end the STA/LTA and CUSUM baselines are
    /// seeded from the median of m so far, and the 1 s kurtosis window is half full (detector.go: 50 of 100).
    public var warmup: Double = 0.5
    /// dt above this (s) is a gap: the filter is re-anchored and the EMAs skip it (ImpactDetector.maxGap).
    public var maxGap: Double = 0.05
    /// |dt| above this (s), e.g. after system sleep or a clock jump, restarts the detector and its warm-up.
    public var restartGap: Double = 1.0
    /// m ≥ minAmplitude lasting longer than this (s) is a tilt/handling, not an impact (ImpactDetector).
    public var sustainedLimit: Double = 0.25
    /// An episode ends when m drops below this fraction of minAmplitude (hysteresis: a slow rise through the
    /// threshold flickers with the noise and would otherwise start a new episode after the refractory period).
    public var episodeRelease: Double = 0.5
    /// An STA/LTA onset or a CUSUM fire keeps its family's vote for this long (s), so families that react a few
    /// samples apart still coincide (detector.go only counts detections on the same 100 Hz sample).
    public var voteHold: Double = 0.03
    /// Peak/MAD window (detector.go: 200 samples at 100 Hz) and baseline refresh interval (every 10 samples).
    public var madWindowSeconds: Double = 2.0
    public var madRefreshInterval: Double = 0.1
    /// CUSUM mean time constant (detector.go: 0.0001 per 100 Hz sample).
    public var cusumMeanSeconds: Double = 100
    /// CUSUM votes only while its run of fires (≤ voteHold apart) is at most this old (s): a sudden shift, not the
    /// level change of a steady vibration or a slow tilt (Voting/VoteFamilies.swift).
    public var cusumRunLimit: Double = 0.1
    /// Peak-g tier bands, the same as the jerk engine's (DetectorConfig.tapMax / slapMax).
    public var tapMax: Double = DetectorConfig.preset(.high).tapMax
    public var slapMax: Double = DetectorConfig.preset(.high).slapMax

    /// Family order in `lastVotes` / `lastEventVotes`.
    public static let familyNames = ["STA/LTA", "CUSUM", "kurtosis", "peak/MAD"]

    private static let minJerkDT = 0.000_25
    private static let windowEpsilon = 1e-6
    /// Family votes as bits 0...3 in `familyNames` order (no per-sample array allocation on the hot path).
    private static let familyCount = 4

    private var params: VoteParameters

    // Stream state
    private var started = false
    private var seeded = false
    private var t0 = 0.0
    private var lastT = 0.0
    private var nominalDT = 0.0                 // EMA of continuous dt (rate estimate)
    private var hpf = VoteHighPass()
    private var prevY = SIMD3<Double>(repeating: 0)
    private var aboveSince: Double?
    private var episodeFired = false

    // Families
    private var staLta = StaLtaBank()
    private var cusum = CusumDetector()
    private var kurtosis = RunningKurtosis()
    private var mad = PeakMAD()

    // Peak hold / refractory
    private var inWindow = false
    private var triggerT = 0.0
    private var peakM = 0.0
    private var peakJ = 0.0
    private var windowVotes: UInt8 = 0
    private var refractoryUntil = -Double.infinity

    // Meters
    private var lastM = 0.0
    private var lastJ = 0.0
    private var votes: UInt8 = 0
    private var eventVotes: UInt8 = 0

    public init(config: VotingConfig) {
        self.config = config
        params = VoteParameters(config)
        staLta.resize(params.scales.count)
    }

    public func process(_ sample: IMUSample) -> ImpactEvent? {
        guard sample.t.isFinite, sample.x.isFinite, sample.y.isFinite, sample.z.isFinite else { return nil }
        let t = sample.t
        let a = SIMD3(sample.x, sample.y, sample.z)
        guard started else { begin(at: t, a); return nil }

        let dt = t - lastT
        if dt > restartGap || dt < -restartGap {
            // Long stall or clock jump: report what was pending (its samples are all before the gap), start over.
            let pending = closeWindow()
            begin(at: t, a)
            return pending
        }

        let p = params
        let now: Double
        let m: Double
        var j = 0.0
        if dt <= 0 {
            // Non-increasing timestamp: score the sample at lastT without committing it to the filter or the
            // families; the next step's Δa then spans both samples (as ImpactDetector keeps its jerk reference).
            now = lastT
            m = Self.norm(hpf.peek(a, dt: nominalDT, tau: p.hpfTau))
        } else if dt > maxGap {
            now = t
            lastT = t
            let y = hpf.reanchor(a, dt: dt, tau: p.hpfTau)
            m = Self.norm(y)
            prevY = y
            addToWindows(m, at: t)
        } else {
            now = t
            lastT = t
            nominalDT = nominalDT > 0 ? nominalDT + 0.02 * (dt - nominalDT) : dt
            let y = hpf.step(a, dt: dt, tau: p.hpfTau)
            m = Self.norm(y)
            let d = y - prevY
            j = (abs(d.x) + abs(d.y) + abs(d.z)) / max(dt, Self.minJerkDT)
            prevY = y
            staLta.update(energy: m * m, dt: dt, at: t, scales: p.scales)
            cusum.update(m, dt: dt, at: t, k: p.cusumK, h: p.cusumH, meanTau: max(cusumMeanSeconds, 1e-3), hold: voteHold)
            addToWindows(m, at: t)
        }
        if !seeded, now - t0 >= warmup - Self.windowEpsilon { seed() }
        votes = seeded ? currentVotes(m, at: now) : 0
        lastM = m
        lastJ = j

        let thr = p.minAmplitude
        if m >= thr {
            if aboveSince == nil { aboveSince = now }
        } else if m < thr * episodeRelease {
            aboveSince = nil
            episodeFired = false
        }
        let sustained = aboveSince.map { now - $0 > sustainedLimit } ?? false
        let counted: UInt8 = m >= thr ? votes : 0

        // Peak-hold window.
        var event: ImpactEvent?
        if inWindow {
            let age = now - triggerT
            if age <= p.peakHold + Self.windowEpsilon {
                peakM = max(peakM, m)
                peakJ = max(peakJ, j)
                windowVotes |= counted
            }
            if age >= p.peakHold - Self.windowEpsilon { event = closeWindow() }
            if inWindow { return nil }
        }

        let idle = now >= refractoryUntil
        if idle && seeded && !sustained && !episodeFired && m >= thr && counted.nonzeroBitCount >= p.votesNeeded {
            inWindow = true
            episodeFired = true
            triggerT = now
            peakM = m
            peakJ = j
            windowVotes = counted
            if p.peakHold <= 0 { event = closeWindow() }
        }
        return event
    }

    /// Forget all state (filter, family baselines, windows, pending peak) and restart warm-up.
    public func reset() {
        started = false
        seeded = false
        nominalDT = 0
        hpf = VoteHighPass()
        prevY = SIMD3(repeating: 0)
        aboveSince = nil
        episodeFired = false
        staLta.clear()
        cusum.seed(mean: 0)
        kurtosis.clear()
        mad.clear()
        inWindow = false
        peakM = 0
        peakJ = 0
        windowVotes = 0
        refractoryUntil = -.infinity
        lastM = 0
        lastJ = 0
        votes = 0
    }

    /// Closes a pending peak-hold window now (e.g. at the end of a recorded trace). Nil if none is open.
    public func flush() -> ImpactEvent? { closeWindow() }

    /// Most recent HPF |a| in g (gravity removed; live meter, onboarding slap test).
    public var lastLinearG: Double { lastM }

    /// True during the warm-up after start/reset/restart, when no trigger is possible.
    public var isWarmingUp: Bool { !started || !seeded }

    /// Votes cast by the last processed sample (debug meter / replay tool), one flag per family.
    /// Order: `familyNames` (STA/LTA, CUSUM, kurtosis, peak/MAD). Raw family states: the minAmplitude rule that
    /// decides whether they count for a trigger is not applied here. All false during warm-up.
    public var lastVotes: [Bool] { Self.flags(votes) }

    /// Families that voted (while m ≥ minAmplitude) inside the peak-hold window of the last emitted event.
    /// Kept across reset/restart, so the event a restart returns can still be inspected.
    public var lastEventVotes: [Bool] { Self.flags(eventVotes) }

    /// Most recent jerk Σ|Δy|/dt of the high-passed signal in g/s (0 across a gap).
    public var lastJerk: Double { lastJ }

    /// Sample rate estimated from the timestamps (Hz), 0 before two continuous samples.
    public var estimatedRateHz: Double { nominalDT > 0 ? 1 / nominalDT : 0 }

    /// True while a peak-hold window is open (an event is pending).
    public var isImpactPending: Bool { inWindow }

    // MARK: - Private

    private func begin(at t: Double, _ a: SIMD3<Double>) {
        reset()
        started = true
        t0 = t
        lastT = t
        hpf.start(a)
        addToWindows(0, at: t)
    }

    private func addToWindows(_ m: Double, at t: Double) {
        kurtosis.add(m, at: t, span: params.kurtosisWindow)
        mad.add(m, at: t, span: madWindowSeconds)
        mad.refreshIfDue(at: t, interval: madRefreshInterval, span: madWindowSeconds, start: t0)
    }

    /// End of warm-up: steady-state baselines from the warm-up median (robust to a hit during warm-up).
    private func seed() {
        let med = mad.windowMedian() ?? 0
        staLta.seed(energy: med * med)
        cusum.seed(mean: med)
        seeded = true
    }

    private func currentVotes(_ m: Double, at t: Double) -> UInt8 {
        let p = params
        var bits: UInt8 = 0
        if staLta.voted(at: t, hold: voteHold) { bits |= 1 }
        if cusum.voted(at: t, hold: voteHold, runLimit: cusumRunLimit) { bits |= 2 }
        if t - t0 >= p.kurtosisWindow / 2 - Self.windowEpsilon && kurtosis.value > p.kurtosisThreshold { bits |= 4 }
        if mad.hasBaseline && mad.z(m) > p.madZ { bits |= 8 }
        return bits
    }

    private static func flags(_ bits: UInt8) -> [Bool] { (0..<familyCount).map { bits & (1 << $0) != 0 } }

    private func closeWindow() -> ImpactEvent? {
        guard inWindow else { return nil }
        inWindow = false
        let p = params
        refractoryUntil = triggerT + p.peakHold + p.refractory
        eventVotes = windowVotes
        let voteCount = windowVotes.nonzeroBitCount
        var tier: ImpactTier = peakM < tapMax ? .tap : (peakM < slapMax ? .slap : .punch)
        if tier == .punch, !(voteCount >= 4 && peakM > p.majorShockG) { tier = .slap }
        let span = Self.intensityCeiling(p.intensityCeiling, minAmplitude: p.minAmplitude) - p.minAmplitude
        let raw = span > 0 ? (peakM - p.minAmplitude) / span : (peakM >= p.minAmplitude ? 1 : 0)
        let intensity = min(max(raw, 0), 1)
        return ImpactEvent(time: triggerT, peakG: peakM, peakJerk: peakJ, tier: tier, intensity: intensity)
    }

    private static func norm(_ v: SIMD3<Double>) -> Double { (v * v).sum().squareRoot() }

    /// The ceiling never sits closer than this factor above the threshold (see the type comment).
    public static let minIntensityCeilingRatio = 3.0

    /// Peak g that maps to intensity 1 for `minAmplitude`: max(ceiling, minIntensityCeilingRatio × minAmplitude).
    public static func intensityCeiling(_ ceiling: Double, minAmplitude: Double) -> Double {
        max(ceiling, minIntensityCeilingRatio * max(0, minAmplitude))
    }
}

extension VotingImpactDetector: @unchecked Sendable {}
