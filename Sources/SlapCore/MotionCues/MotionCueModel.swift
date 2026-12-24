// MotionCueModel.swift — Vehicle Motion Cues physics, independent of rendering (SlapVisual draws the frames).
// See docs/ARCHITECTURE.md §5.8.
//
// Per accelerometer sample (any rate; times are IMUSample.t):
//   gravity baseline — mean of one steady second at start / Recenter (at most 3 s of waiting in a bumpy vehicle),
//   then a very slow follower (τ 20 s) so road grades and small posture changes fade out; a sustained re-tilt of
//   more than 30° with an unchanged |g| (the Mac was put down differently, not a vehicle acceleration, which
//   would raise |g|) re-settles on its own
//   → physical acceleration a = −(reading − baseline) (Apple's sign: a resting Mac reads gravity, (0, 0, −1) g,
//     so the reading moves against the acceleration)
//   → horizontal part (perpendicular to the baseline gravity), split into lateral (device x, right) and forward
//     (device y, towards the hinge) components
//   → τ = 100 ms follower.
// Per display refresh (step): velocity = gain × multiplier (1.0 / 1.7 / 3.0) × deadband(acceleration), pointing
// along the felt (inertial) force: accelerate → dots flow down, brake → up, turn left → right. The reverse
// switches invert either axis (also the fix if a Mac model's axes differ). Dots wrap inside their bands and fade
// near the band edges, so wrapping is invisible. Deterministic for a given seed and sample sequence.
import Foundation

public enum MotionCueSide: String, Sendable, Equatable {
    case left, right
}

public struct MotionCueDot: Sendable, Equatable {
    public var side: MotionCueSide
    /// 0...1 across the band (0 = screen edge, 1 = inner band edge).
    public var x: Double
    /// 0...1 top → bottom of the usable height (3.5 %…96.5 % of the screen).
    public var y: Double
    /// 0...1, fades near the band edges and with `visibility`.
    public var opacity: Double

    public init(side: MotionCueSide, x: Double, y: Double, opacity: Double) {
        self.side = side; self.x = x; self.y = y; self.opacity = opacity
    }
}

public struct MotionCueFrame: Sendable, Equatable {
    public var dots: [MotionCueDot]
    /// Direction of the cue flow (radians, screen coordinates) — Beacon points along it.
    public var heading: Double
    /// Cue speed (band heights per second).
    public var speed: Double
    public init(dots: [MotionCueDot], heading: Double, speed: Double) {
        self.dots = dots; self.heading = heading; self.speed = speed
    }
}

/// Where the bands sit on the display, as fractions of the screen (shared by the model and the overlay).
public struct MotionCueBandLayout: Sendable, Equatable {
    /// Distance of a band's outer dot centre line from its screen edge (fraction of the screen width).
    public var edge: Double
    /// Distance of the band's inner edge from the screen edge (fraction of the screen width).
    public var inner: Double
    /// Top and bottom of the usable height (fractions of the screen height from the top).
    public var top: Double
    public var bottom: Double

    public init(edge: Double, inner: Double, top: Double, bottom: Double) {
        self.edge = edge; self.inner = inner; self.top = top; self.bottom = bottom
    }

    /// SlapMac demo band: 1.2 %…15 % of the width at the default spread 0.5; spread scales the band width
    /// ×0.5 (spread 0, inner edge 8.1 %) … ×1.5 (spread 1, 21.9 %). Vertically 3.5 %…96.5 % of the height.
    public static func forSpread(_ spread: Double) -> MotionCueBandLayout {
        let s = spread.isFinite ? min(max(spread, 0), 1) : MotionCuesSettings().spread
        let edge = MotionCueModel.bandEdgeFraction
        let inner = edge + (MotionCueModel.bandInnerFraction - edge) * (0.5 + s)
        return MotionCueBandLayout(edge: edge, inner: inner,
                                   top: MotionCueModel.usableTop, bottom: MotionCueModel.usableBottom)
    }

    /// Band width (fraction of the screen width).
    public var width: Double { inner - edge }
    /// Usable height (fraction of the screen height).
    public var height: Double { bottom - top }
}

/// Device-frame linear acceleration (gravity removed against a recentred baseline, τ = 100 ms follower,
/// × sensitivity multiplier) drives the dots: accelerate → flow down, brake → flow up, turn → sideways
/// (reverse flags invert either axis). Dots live in two bands 1.2 %…15 % of the width from each edge
/// (scaled by `spread`), wrap vertically, and fade near the band edges. Deterministic for a given seed.
public struct MotionCueModel: Sendable {
    public var settings: MotionCuesSettings
    /// Display width ÷ height in points; converts sideways speed into band widths. The coordinator sets it from
    /// the built-in display (MacBook panels are ≈ 1.54).
    public var screenAspect: Double = MotionCueModel.defaultScreenAspect

    // MARK: Constants

    /// Follower time constant on the horizontal acceleration (SlapMac demo: τ = 100 ms).
    public static let followerTau: Double = 0.1
    /// Length of the gravity window used by start-up settling and Recenter.
    public static let baselineWindow: Double = 1.0
    /// RMS deviation (g) under which one window counts as steady.
    public static let steadyTolerance: Double = 0.02
    /// Longest wait for a steady window before taking whatever the last second averaged.
    public static let maxSettleSeconds: Double = 3.0
    /// Slow baseline follower once settled (road grades, slow posture changes).
    public static let baselineAdaptTau: Double = 20
    /// Usable heights per second per g of horizontal acceleration, before the sensitivity multiplier.
    public static let gain: Double = 1.6
    /// Horizontal acceleration (g) ignored as noise / vibration (radial soft deadband).
    public static let deadband: Double = 0.012
    /// Speed cap (usable heights per second).
    public static let maxSpeed: Double = 2.0
    /// Speed above which the dots count as moving (`isActive`).
    public static let activeSpeed: Double = 0.01
    /// Without samples for this long the acceleration decays to 0 (sensor stopped or paused).
    public static let staleAfter: Double = 0.2
    /// A sustained re-tilt above this angle with an unchanged |g| re-settles the baseline …
    public static let reorientAngleDegrees: Double = 30
    public static let reorientMagnitudeTolerance: Double = 0.05
    /// … after holding for this long.
    public static let reorientHold: Double = 1.5
    /// Band geometry (fractions of the screen; see MotionCueBandLayout.forSpread).
    public static let bandEdgeFraction: Double = 0.012
    public static let bandInnerFraction: Double = 0.15
    public static let usableTop: Double = 0.035
    public static let usableBottom: Double = 0.965
    public static let defaultScreenAspect: Double = 1.54
    /// Fade margins (fractions of the band width / usable height).
    public static let edgeFadeX: Double = 0.18
    public static let edgeFadeY: Double = 0.06
    /// Beacon heading at rest: pointing up (forward).
    public static let restingHeading: Double = -Double.pi / 2

    /// Longest sample gap (s) still integrated; longer gaps (or time going backwards) restart the window.
    static let maxSampleGap: Double = 0.5
    /// Longest step the dots advance in one refresh.
    static let maxStep: Double = 0.1
    /// Gravity low-pass for the re-tilt check.
    static let gravityLowPassTau: Double = 0.5

    // MARK: State

    struct Dot: Sendable, Equatable {
        var x: Double
        var y: Double
    }

    private var rng: SplitMix64
    private(set) var leftDots: [Dot] = []
    private(set) var rightDots: [Dot] = []

    private var window = MotionCueGravityWindow()
    /// Baseline gravity reading (device frame, g); nil before the first settle.
    private(set) var baseline: SIMD3<Double>?
    private var settling = true
    private var settleStart: Double?
    private var lastSampleTime: Double?
    private var gravityLowPass: SIMD3<Double>?
    private var reorientHeldFor: Double = 0
    /// Followed horizontal acceleration (g): lateral (+ = right) and forward (+ = towards the hinge).
    private(set) var filteredLateral: Double = 0
    private(set) var filteredForward: Double = 0
    private var sinceSample: Double = .infinity
    /// Current dot velocity in screen terms (usable heights per second; x right, y down).
    private(set) var velocityX: Double = 0
    private(set) var velocityY: Double = 0
    private var heading: Double = MotionCueModel.restingHeading

    public init(settings: MotionCuesSettings, seed: UInt64 = 1) {
        self.settings = settings
        rng = SplitMix64(seed: seed)
        layOutDots(count: Self.dotsPerSide(settings))
    }

    /// The dots' current velocity (usable heights per second; x right, y down), for the app's decision log.
    public var flowVelocity: (x: Double, y: Double) { (velocityX, velocityY) }

    // MARK: Input

    public mutating func ingest(_ sample: IMUSample) {
        guard sample.x.isFinite, sample.y.isFinite, sample.z.isFinite, sample.t.isFinite else { return }
        let reading = SIMD3(sample.x, sample.y, sample.z)
        let t = sample.t
        var dt = 0.0
        if let last = lastSampleTime {
            let gap = t - last
            if gap >= 0, gap <= Self.maxSampleGap {
                dt = gap
            } else {
                // Gap or a clock jump: the window's bins no longer describe "the last second".
                window.reset()
                if settling { settleStart = t }
                reorientHeldFor = 0
            }
        }
        lastSampleTime = t
        sinceSample = 0
        window.add(t: t, reading)
        if let lp = gravityLowPass {
            gravityLowPass = lp + (reading - lp) * Self.alpha(dt, tau: Self.gravityLowPassTau)
        } else {
            gravityLowPass = reading
        }

        if settling {
            if settleStart == nil { settleStart = t }
            trySettle(at: t)
            return
        }
        guard var base = baseline else { return }

        // Horizontal physical acceleration along the device's right / forward axes.
        let (right, forward) = Self.horizontalAxes(gravity: base)
        let up = -Self.normalized(base)
        let a = -(reading - base)
        let horizontal = a - up * Self.dot(a, up)
        let k = Self.alpha(dt, tau: Self.followerTau)
        filteredLateral += (Self.dot(horizontal, right) - filteredLateral) * k
        filteredForward += (Self.dot(horizontal, forward) - filteredForward) * k

        base += (reading - base) * Self.alpha(dt, tau: Self.baselineAdaptTau)
        baseline = base
        checkReorientation(dt: dt, at: t)
    }

    /// Advances the simulation by `dt` (display refresh) and returns the frame to draw.
    public mutating func step(dt: Double) -> MotionCueFrame {
        let step = dt.isFinite ? min(max(dt, 0), Self.maxStep) : 0
        if sinceSample.isFinite { sinceSample += step }
        if sinceSample > Self.staleAfter {
            // No input: let the follower run out instead of streaming forever on the last value.
            let decay = 1 - Self.alpha(step, tau: Self.followerTau)
            filteredLateral *= decay
            filteredForward *= decay
        }
        let count = Self.dotsPerSide(settings)
        if leftDots.count != count || rightDots.count != count { layOutDots(count: count) }

        let target = settling ? (x: 0.0, y: 0.0) : targetVelocity()
        velocityX = target.x
        velocityY = target.y
        let speed = hypot(velocityX, velocityY)
        if speed > 1e-3 { heading = atan2(velocityY, velocityX) }

        if step > 0, speed > 0 {
            let layout = MotionCueBandLayout.forSpread(settings.spread)
            let aspect = screenAspect.isFinite && screenAspect > 0.2 ? min(screenAspect, 5) : Self.defaultScreenAspect
            // Band widths per usable height: converts the screen-space x speed into band units.
            let bandAspect = max(1e-3, layout.width * aspect / layout.height)
            let dy = velocityY * step
            let dxBand = velocityX / bandAspect * step
            for i in leftDots.indices {
                leftDots[i].y = Self.wrap(leftDots[i].y + dy)
                leftDots[i].x = Self.wrap(leftDots[i].x + dxBand)        // band x grows to the right
            }
            for i in rightDots.indices {
                rightDots[i].y = Self.wrap(rightDots[i].y + dy)
                rightDots[i].x = Self.wrap(rightDots[i].x - dxBand)      // band x grows to the left
            }
        }
        return frame(speed: speed)
    }

    /// "Recenter": take the current mean gravity (last 1 s) as the new baseline.
    public mutating func recenter() {
        filteredLateral = 0
        filteredForward = 0
        velocityX = 0
        velocityY = 0
        reorientHeldFor = 0
        if window.span >= Self.baselineWindow * 0.95, window.rms <= Self.steadyTolerance,
           let mean = window.mean {
            // The Mac was already steady: done.
            finishSettling(mean)
            return
        }
        // Provisional baseline from whatever the last second holds; refined by the next steady second.
        if let mean = window.mean { baseline = mean }
        window.reset()
        settling = true
        settleStart = lastSampleTime
    }

    /// False until the baseline has settled after start/recenter ("Keep your Mac steady").
    public var isSettled: Bool { !settling && baseline != nil }

    /// True while the dots move noticeably (the overlay may drop to a low frame rate otherwise).
    /// Also true right after a sample asks for motion that the next step will show.
    public var isActive: Bool {
        guard isSettled else { return false }
        if hypot(velocityX, velocityY) >= Self.activeSpeed { return true }
        let target = targetVelocity()
        return hypot(target.x, target.y) >= Self.activeSpeed
    }

    // MARK: Pure helpers

    /// Clamped dots per side (2...16).
    public static func dotsPerSide(_ settings: MotionCuesSettings) -> Int {
        SettingsLimits.clamp(settings.dotsPerSide, SettingsLimits.motionCueDotsPerSide)
    }

    /// Edge fade of one dot: smoothstep over edgeFadeX of the band width and edgeFadeY of the height.
    public static func edgeFade(x: Double, y: Double) -> Double {
        smoothstep(x / edgeFadeX) * smoothstep((1 - x) / edgeFadeX)
            * smoothstep(y / edgeFadeY) * smoothstep((1 - y) / edgeFadeY)
    }

    /// Screen-space velocity (usable heights per second; x right, y down) for a horizontal acceleration (g):
    /// lateral + = right, forward + = towards the hinge.
    public static func velocity(lateral: Double, forward: Double,
                                settings: MotionCuesSettings) -> (x: Double, y: Double) {
        guard lateral.isFinite, forward.isFinite else { return (0, 0) }
        let magnitude = hypot(lateral, forward)
        guard magnitude > deadband else { return (0, 0) }
        let scale = (magnitude - deadband) / magnitude * gain * settings.sensitivity.multiplier
        // Along the felt force: opposite to the lateral acceleration, backwards (down) when speeding up.
        var vx = -lateral * scale
        var vy = forward * scale
        if settings.reverseHorizontal { vx = -vx }
        if settings.reverseVertical { vy = -vy }
        let speed = hypot(vx, vy)
        if speed > maxSpeed {
            vx *= maxSpeed / speed
            vy *= maxSpeed / speed
        }
        return (vx, vy)
    }

    // MARK: Private

    private func targetVelocity() -> (x: Double, y: Double) {
        Self.velocity(lateral: filteredLateral, forward: filteredForward, settings: settings)
    }

    private func frame(speed: Double) -> MotionCueFrame {
        let visibility = SettingsLimits.clamp(settings.visibility, SettingsLimits.unit,
                                              fallback: MotionCuesSettings().visibility)
        var dots: [MotionCueDot] = []
        dots.reserveCapacity(leftDots.count + rightDots.count)
        for d in leftDots {
            dots.append(MotionCueDot(side: .left, x: d.x, y: d.y, opacity: visibility * Self.edgeFade(x: d.x, y: d.y)))
        }
        for d in rightDots {
            dots.append(MotionCueDot(side: .right, x: d.x, y: d.y, opacity: visibility * Self.edgeFade(x: d.x, y: d.y)))
        }
        return MotionCueFrame(dots: dots, heading: heading, speed: speed)
    }

    /// Evenly spread rows with a little seeded jitter, x inside the fully visible part of the band.
    private mutating func layOutDots(count: Int) {
        func side() -> [Dot] {
            (0..<count).map { i in
                let jitter = Double.random(in: -0.35...0.35, using: &rng)
                let x = Double.random(in: 0.25...0.75, using: &rng)
                return Dot(x: x, y: Self.wrap((Double(i) + 0.5 + jitter) / Double(count)))
            }
        }
        leftDots = side()
        rightDots = side()
    }

    private mutating func trySettle(at t: Double) {
        guard window.span >= Self.baselineWindow * 0.95, let mean = window.mean else { return }
        let waited = t - (settleStart ?? t)
        if window.rms <= Self.steadyTolerance || waited >= Self.maxSettleSeconds {
            finishSettling(mean)
        }
    }

    private mutating func finishSettling(_ gravity: SIMD3<Double>) {
        baseline = gravity
        settling = false
        settleStart = nil
        filteredLateral = 0
        filteredForward = 0
        reorientHeldFor = 0
    }

    /// A large re-tilt with |g| unchanged means the Mac was set down differently: settle again.
    private mutating func checkReorientation(dt: Double, at t: Double) {
        guard let base = baseline, let lp = gravityLowPass else { return }
        let lb = Self.length(base), ll = Self.length(lp)
        guard lb > 0.2, ll > 0.2 else { reorientHeldFor = 0; return }
        let cosine = min(1, max(-1, Self.dot(base, lp) / (lb * ll)))
        let angle = acos(cosine) * 180 / .pi
        if angle > Self.reorientAngleDegrees, abs(ll - lb) < Self.reorientMagnitudeTolerance {
            reorientHeldFor += dt
            if reorientHeldFor >= Self.reorientHold {
                reorientHeldFor = 0
                settling = true
                settleStart = t
                filteredLateral = 0
                filteredForward = 0
                trySettle(at: t)
            }
        } else {
            reorientHeldFor = 0
        }
    }

    /// Unit right / forward axes in the plane perpendicular to `gravity`: device x and (up × right).
    static func horizontalAxes(gravity: SIMD3<Double>) -> (right: SIMD3<Double>, forward: SIMD3<Double>) {
        let up = -normalized(gravity)
        func flatten(_ v: SIMD3<Double>) -> SIMD3<Double> { v - up * dot(v, up) }
        var right = flatten(SIMD3(1, 0, 0))
        if length(right) < 0.2 { right = flatten(SIMD3(0, 0, 1)) }     // x vertical: the Mac stands on its side
        right = normalized(right)
        let forward = normalized(cross(up, right))
        return (right, forward)
    }

    static func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { (a * b).sum() }
    static func length(_ v: SIMD3<Double>) -> Double { dot(v, v).squareRoot() }
    static func normalized(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let l = length(v)
        return l > 1e-9 ? v / l : SIMD3(0, 0, -1)
    }
    static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    static func wrap(_ v: Double) -> Double {
        guard v.isFinite else { return 0.5 }
        let w = v - v.rounded(.down)
        return w < 1 ? w : 0
    }

    static func smoothstep(_ x: Double) -> Double {
        let t = x.isFinite ? min(1, max(0, x)) : 0
        return t * t * (3 - 2 * t)
    }

    /// Exact one-pole step for `dt` (independent of the sample / refresh rate).
    static func alpha(_ dt: Double, tau: Double) -> Double {
        guard dt > 0 else { return 0 }
        guard tau > 0, tau.isFinite else { return 1 }
        return 1 - exp(-dt / tau)
    }
}

/// Last ~1 s of readings in 0.1 s bins: mean and RMS deviation in O(1) memory at any sample rate.
struct MotionCueGravityWindow: Sendable, Equatable {
    struct Bin: Sendable, Equatable {
        var start: Double
        var sum: SIMD3<Double>
        var sumSquares: Double
        var count: Int
    }

    static let binWidth: Double = 0.1
    private(set) var bins: [Bin] = []
    private var latest: Double?

    mutating func add(t: Double, _ v: SIMD3<Double>) {
        if let last = bins.last, t - last.start < Self.binWidth, t >= last.start {
            bins[bins.count - 1].sum += v
            bins[bins.count - 1].sumSquares += MotionCueModel.dot(v, v)
            bins[bins.count - 1].count += 1
        } else {
            bins.append(Bin(start: t, sum: v, sumSquares: MotionCueModel.dot(v, v), count: 1))
        }
        latest = t
        // Keep whole bins covering the last baselineWindow seconds.
        while bins.count > 1, t - bins[1].start >= MotionCueModel.baselineWindow { bins.removeFirst() }
    }

    mutating func reset() {
        bins.removeAll()
        latest = nil
    }

    /// Seconds covered (first bin start → latest sample).
    var span: Double {
        guard let first = bins.first, let latest else { return 0 }
        return latest - first.start
    }

    var count: Int { bins.reduce(0) { $0 + $1.count } }

    var mean: SIMD3<Double>? {
        let n = count
        guard n > 0 else { return nil }
        return bins.reduce(SIMD3<Double>(repeating: 0)) { $0 + $1.sum } / Double(n)
    }

    /// RMS distance of the readings from their mean (g).
    var rms: Double {
        let n = count
        guard n > 0, let mean else { return .infinity }
        let meanSquares = bins.reduce(0) { $0 + $1.sumSquares } / Double(n)
        return max(0, meanSquares - MotionCueModel.dot(mean, mean)).squareRoot()
    }
}
