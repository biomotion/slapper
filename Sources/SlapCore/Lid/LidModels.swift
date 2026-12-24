// LidModels.swift — pure lid logic fed by LidAngleService readings:
// motion estimation, discrete open/close detection (user extra) and the creak mapping (Lid Creak).
// See docs/ARCHITECTURE.md §5.4 and probe-kit/lid/README.md.
// All three are value types driven by injected MonotonicClock times, so they are tested with synthetic angle
// sequences (Tests/SlapCoreTests/Lid). They live on the las queue in the app.
import Foundation

// MARK: - Motion

public struct LidMotionConfig: Sendable, Equatable {
    /// |Δangle| below this (°) between two distinct readings counts as no movement (report 7 noise ±0.05°).
    /// Measured against the reading of the last movement, so a slow push accumulates until it crosses this.
    public var stillThreshold: Double = 0.5
    /// Velocity from a least-squares slope over readings inside this window (s); falls back to the 2-point
    /// difference with fewer than 3 readings. (LidAngleSensor's 0.05 EMA is too slow for triggering.)
    public var slopeWindow: Double = 0.25
    /// The velocity holds (no decay) after the last movement reading, then drops to 0: after this long (s) …
    public var stillTimeout: Double = 0.3
    /// … or, for a slow push, after stillHoldFactor × the time it needs to cross stillThreshold again
    /// (stillThreshold / |velocity|; ×2 covers the noise and the 10 Hz refresh), at most maxStillTimeout (s).
    /// So a steady 1.5–5 °/s push reads as a steady velocity between threshold crossings (a per-reading decay
    /// made the creak drop out on every crossing).
    public var stillHoldFactor: Double = 2
    public var maxStillTimeout: Double = 0.8
    /// No longer applied (the velocity holds until the timeout above); kept for source compatibility.
    public var stillDecay: Double = 0.5
    /// isMoving: |velocity| above this (°/s) …
    public var movingVelocity: Double = 2
    /// … or an angle range above `movingDelta` (°) within the last `movingWindow` (s).
    public var movingDelta: Double = 2
    public var movingWindow: Double = 0.3
    /// Nominal las refresh interval (s, 10 Hz measured at rest). Bounds the Δt of the 2-point fallback after one
    /// value was held for long (whole-degree report 1, or a pause): the change happened after the last poll that
    /// still saw the old value, so Δt ≤ max(time since that poll, refreshInterval).
    public var refreshInterval: Double = 0.1
    /// A gap longer than this between two readings (s; polling paused, sleep) or a clock step backwards restarts
    /// the estimation: old readings say nothing about the current motion. Shorter gaps keep the 2-point average,
    /// so sparse scripted readings (SLAPPER_DEBUG_EVENTS lid.angle=…@t, checkpoint B) still read as motion.
    public var maxGap: Double = 3.0
    public init() {}
}

/// Readings → LidReading with velocity. Only value CHANGES carry timing information (las refreshes at
/// ≈10 Hz at rest whatever the poll rate), so repeated identical values do not shorten the slope window.
public struct LidMotionEstimator: Sendable {
    public var config: LidMotionConfig

    private struct Point: Sendable, Equatable {
        var t: Double
        var angle: Double
    }

    /// Change points (distinct values), oldest first. `points[0]` may lie before the windows: it is the value
    /// held at their start. `points.last` is always the last ingested value.
    private var points: [Point] = []
    /// Time of the last ingested reading, repeats included.
    private var lastSeen: Double?
    /// Angle of the last movement reading (stillThreshold reference).
    private var anchor: Double = 0
    private var lastMovement: Double?
    private var velocity: Double = 0

    /// How much history is kept (s); covers both windows with margin.
    private static let historySpan = 1.0

    public init(config: LidMotionConfig = LidMotionConfig()) {
        self.config = config
    }

    public mutating func ingest(angle: Double, at t: Double) -> LidReading {
        guard angle.isFinite, t.isFinite else {
            // Garbage in (should not happen: LidAngleReport filters implausible values): state unchanged.
            let when = t.isFinite ? t : (lastSeen ?? 0)
            return LidReading(t: when, angle: points.last?.angle ?? 0, velocity: velocity(at: when))
        }
        if let seen = lastSeen, t < seen || t - seen > config.maxGap { reset() }
        guard let previous = points.last else {
            points = [Point(t: t, angle: angle)]
            lastSeen = t
            anchor = angle
            return LidReading(t: t, angle: angle, velocity: 0)
        }
        let previousSeen = lastSeen ?? previous.t
        lastSeen = t
        if angle == previous.angle {
            // Polling faster than the sensor refreshes: no new information, the velocity holds (until the timeout).
            expireVelocity(at: t)
            return LidReading(t: t, angle: angle, velocity: velocity)
        }
        points.append(Point(t: t, angle: angle))
        prune(now: t)
        if abs(angle - anchor) >= config.stillThreshold {
            anchor = angle
            lastMovement = t
            if let v = slope(now: t, previous: previous, previousSeen: previousSeen) { velocity = v }
        } else {
            // Below the threshold: noise at rest, or a slow push still on its way to the next crossing. The
            // velocity holds until the (speed-dependent) timeout.
            expireVelocity(at: t)
        }
        return LidReading(t: t, angle: angle, velocity: velocity)
    }

    /// |velocity| > 2°/s now, or a > 2° change within the last 300 ms (slap gate "lid moving").
    public func isMoving(at t: Double) -> Bool {
        guard !points.isEmpty, t.isFinite else { return false }
        if abs(velocity(at: t)) > config.movingVelocity { return true }
        // Range over the value held at the window start (newest point at or before it) and every change after.
        let start = t - config.movingWindow
        var first = 0
        for (i, p) in points.enumerated() where p.t <= start { first = i }
        var lo = Double.infinity, hi = -Double.infinity
        for p in points[first...] {
            lo = min(lo, p.angle)
            hi = max(hi, p.angle)
        }
        return hi - lo > config.movingDelta
    }

    /// The last velocity (°/s, negative = closing), or 0 once the still timeout (`stillTimeout`, longer for a
    /// slow push) has passed without movement.
    public func velocity(at t: Double) -> Double {
        guard let m = lastMovement, t - m <= holdTime else { return 0 }
        return velocity
    }

    public mutating func reset() {
        points.removeAll(keepingCapacity: true)
        lastSeen = nil
        anchor = 0
        lastMovement = nil
        velocity = 0
    }

    // MARK: Private

    private mutating func expireVelocity(at t: Double) {
        if let m = lastMovement, t - m <= holdTime { return }
        velocity = 0
    }

    /// How long the current velocity holds after the last movement reading (see `stillHoldFactor`).
    private var holdTime: Double {
        let base = config.stillTimeout.isFinite ? max(0, config.stillTimeout) : 0.3
        let speed = abs(velocity)
        let factor = config.stillHoldFactor, cap = config.maxStillTimeout
        guard speed > 0, factor.isFinite, factor > 0, cap.isFinite, config.stillThreshold.isFinite else { return base }
        return max(base, min(cap, factor * max(0, config.stillThreshold) / speed))
    }

    /// Least-squares slope over the change points inside the window (≥ 3), else the 2-point difference to the
    /// previous change. Nil when no time has passed (keep the old velocity).
    private func slope(now t: Double, previous: Point, previousSeen: Double) -> Double? {
        let start = t - config.slopeWindow - 1e-9
        var n = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
        for p in points where p.t >= start {
            let x = p.t - t          // relative to now: MonotonicClock seconds are large
            let y = p.angle - previous.angle
            n += 1; sx += x; sy += y; sxx += x * x; sxy += x * y
        }
        if n >= 3 {
            let den = n * sxx - sx * sx
            if den > 1e-12 { return (n * sxy - sx * sy) / den }
        }
        guard let current = points.last else { return nil }
        let dt = min(t - previous.t, max(t - previousSeen, config.refreshInterval))
        guard dt > 1e-6 else { return nil }
        return (current.angle - previous.angle) / dt
    }

    /// Drops points older than the history span, keeping the newest one before it (held value) and at least 2.
    private mutating func prune(now t: Double) {
        let horizon = t - max(Self.historySpan, config.slopeWindow, config.movingWindow)
        var drop = 0
        while drop + 1 < points.count - 1 && points[drop + 1].t <= horizon { drop += 1 }
        if drop > 0 { points.removeFirst(drop) }
    }
}

// MARK: - Open / close (user extra)

public struct LidOpenCloseConfig: Sendable, Equatable {
    /// Close fires when the angle falls through this while velocity < closeVelocity.
    public var closeAngle: Double = 30
    /// Open fires when the angle rises through this after a close (velocity > openVelocity).
    public var openAngle: Double = 20
    /// At or below: closed (a close is complete).
    public var closedAngle: Double = 5
    /// After a close, the detector re-arms for the next close only above this.
    public var rearmAngle: Double = 45
    public var closeVelocity: Double = -15
    public var openVelocity: Double = 10
    /// Minimum seconds between two transitions of the same kind.
    public var cooldown: Double = 1.0
    /// Predictive close: also fire when the angle extrapolated this far ahead (angle + v·leadTime, s) reaches
    /// closeAngle. A fast close (≈0.3 s, only ≈3 readings at 10 Hz) then fires one reading before the lid shuts
    /// instead of on the reading that is already closed. 0 = fire only on the crossing itself.
    public var leadTime: Double = 0.1
    /// The predictive branch fires only at or below this angle (a fast swing that stops high up is no close).
    public var maxPredictAngle: Double = 45
    /// An open lid that stays at or below closedAngle this long (s) is taken as closed without a sound: a close
    /// slower than closeVelocity whose clamshell message never came would otherwise leave the detector .open and
    /// the next opening silent. A clamshell close that arrives after it still plays the close sound once.
    /// Non-positive or non-finite disables it.
    public var closedSettle: Double = 1.0
    public init() {}
    public init(settings: LidModeSettings) {
        self.init()
        closeAngle = settings.closeTriggerAngle
        openAngle = settings.openTriggerAngle
    }
}

public enum LidPhase: String, Sendable, Equatable {
    case open, closing, closed
}

/// Hysteresis state machine (docs/ARCHITECTURE.md §5.4):
///   open    --angle ≤ closeAngle && v < closeVelocity-->  emit .closed (source .angle)  → closing
///   closing --angle ≤ closedAngle-->                       closed
///   closing --angle > rearmAngle-->                        open (aborted close, no sound)
///   closing/closed --angle ≥ openAngle && v > openVelocity--> emit .opened             → open
/// Clamshell fallback: a closed edge while phase == .open emits .closed (source .clamshell); an open edge
/// while phase != .open emits .opened. Edges equal to the last clamshell state are ignored.
///
/// Details beyond the diagram:
/// - The close also fires predictively (`leadTime`, `maxPredictAngle`), see LidOpenCloseConfig.
/// - "Rises through": from .closing the open needs the lid to have gone below openAngle after the close fired;
///   a close that stopped between openAngle and closeAngle and went back up is an aborted close (silent).
/// - From .closed (or a .closing that went below openAngle) a reading above rearmAngle that is not closing (v ≥ 0)
///   also emits .opened: a slow open, or the first readings after wake when the lid is already up (velocity
///   restarts at 0). Otherwise the detector would stay closed and also swallow the later clamshell open edge.
///   v ≥ 0 keeps a slam safe: the clamshell message can arrive while the las (up to ≈130 ms behind) still reads
///   > 45° on the way down.
/// - rearmAngle is effectively at least closeAngle/openAngle + 15° (trigger angles are user settings, 5…90°).
/// - A transition within `cooldown` of the previous one of its kind still updates the phase but emits nothing.
/// - .open → .closed silently after `closedSettle` s at or below closedAngle (a slow close without its clamshell
///   message); a later clamshell close then still emits .closed once.
/// - A caller that may not play an open yet (dark wake, asleep) evaluates the step on a copy and keeps the
///   detector as it was, so the lid stays armed for the open; `noteClamshell` records such a held clamshell
///   edge and `reopen` emits the held open later.
public struct LidOpenCloseDetector: Sendable {
    public var config: LidOpenCloseConfig
    public private(set) var phase: LidPhase

    /// Lowest angle since the close fired (or since .closed was entered).
    private var lowest: Double = .infinity
    private var lastClamshellClosed: Bool?
    private var lastClosedAt: Double?
    private var lastOpenedAt: Double?
    /// In .open: since when the angle has been at or below closedAngle.
    private var shutSince: Double?
    /// .closed was entered by the closedSettle rule (no close emitted yet).
    private var settledSilently = false

    /// Minimum gap between a trigger angle and the effective re-arm angle.
    private static let rearmGap = 15.0

    public init(config: LidOpenCloseConfig = LidOpenCloseConfig(), initialAngle: Double?) {
        self.config = config
        if let a = initialAngle, a.isFinite, a <= config.closedAngle {
            phase = .closed
            lowest = a
        } else {
            phase = .open
        }
    }

    public mutating func ingest(_ reading: LidReading) -> (LidTransition, LidTriggerSource)? {
        guard reading.angle.isFinite, reading.t.isFinite else { return nil }
        let angle = reading.angle
        let v = reading.velocity.isFinite ? reading.velocity : 0
        let c = config
        let rearm = effectiveRearm
        switch phase {
        case .open:
            if angle <= c.closedAngle {
                let since = shutSince.map { min($0, reading.t) } ?? reading.t
                shutSince = since
                if c.closedSettle.isFinite, c.closedSettle > 0, reading.t - since >= c.closedSettle, v >= c.closeVelocity {
                    phase = .closed                 // a slow close: no sound, but armed for the next opening
                    lowest = angle
                    shutSince = nil
                    settledSilently = true
                    return nil
                }
            } else {
                shutSince = nil
            }
            guard v < c.closeVelocity else { return nil }
            let crossed = angle <= c.closeAngle
            let lead = c.leadTime.isFinite ? max(0, c.leadTime) : 0
            let predicted = lead > 0 && angle <= predictCap && angle + v * lead <= c.closeAngle
            guard crossed || predicted else { return nil }
            phase = angle <= c.closedAngle ? .closed : .closing
            lowest = angle
            shutSince = nil
            return fire(.closed, via: .angle, at: reading.t)
        case .closing:
            lowest = min(lowest, angle)
            if angle <= c.closedAngle {
                phase = .closed
                return nil
            }
            if lowest < c.openAngle && angle >= c.openAngle && (v > c.openVelocity || (angle > rearm && v >= 0)) {
                return open(via: .angle, at: reading.t)
            }
            if angle > rearm { phase = .open }      // aborted close: never got near closed
            return nil
        case .closed:
            lowest = min(lowest, angle)
            if angle >= c.openAngle && (v > c.openVelocity || (angle > rearm && v >= 0)) {
                return open(via: .angle, at: reading.t)
            }
            return nil
        }
    }

    public mutating func clamshell(closed: Bool, at t: Double) -> (LidTransition, LidTriggerSource)? {
        guard lastClamshellClosed != closed else { return nil }
        lastClamshellClosed = closed
        if closed {
            let wasOpen = phase == .open || settledSilently
            phase = .closed
            shutSince = nil
            settledSilently = false
            return wasOpen ? fire(.closed, via: .clamshell, at: t) : nil
        }
        guard phase != .open else { return nil }
        return open(via: .clamshell, at: t)
    }

    /// Records a clamshell edge without any transition: the caller held back the open it produced (see `reopen`),
    /// so a later clamshell close is still compared against it.
    public mutating func noteClamshell(closed: Bool) {
        lastClamshellClosed = closed
    }

    /// The open a caller held back earlier (dark wake, asleep), emitted now if the lid is not .open meanwhile
    /// (subject to the usual cooldown).
    public mutating func reopen(via source: LidTriggerSource, at t: Double) -> (LidTransition, LidTriggerSource)? {
        guard t.isFinite, phase != .open else { return nil }
        return open(via: source, at: t)
    }

    // MARK: Private

    private var effectiveRearm: Double {
        max(config.rearmAngle, config.closeAngle + Self.rearmGap, config.openAngle + Self.rearmGap)
    }

    private var predictCap: Double {
        min(max(config.maxPredictAngle, config.closeAngle), effectiveRearm)
    }

    private mutating func open(via source: LidTriggerSource, at t: Double) -> (LidTransition, LidTriggerSource)? {
        phase = .open
        lowest = .infinity
        shutSince = nil
        settledSilently = false
        return fire(.opened, via: source, at: t)
    }

    private mutating func fire(_ kind: LidTransition, via source: LidTriggerSource,
                               at t: Double) -> (LidTransition, LidTriggerSource)? {
        guard t.isFinite else { return (kind, source) }       // no usable time: emit, but do not arm
        let last = kind == .closed ? lastClosedAt : lastOpenedAt
        // A clock that jumps backwards re-arms (as Cooldown does).
        if let last, t >= last, t - last < config.cooldown { return nil }
        if kind == .closed { lastClosedAt = t } else { lastOpenedAt = t }
        return (kind, source)
    }
}

// MARK: - Creak (Lid Creak)

/// LidAngleSensor CreakAudioEngine mapping (credited by SlapMac).
public struct CreakConfig: Sendable, Equatable {
    /// Below this |v| (°/s): silent.
    public var deadzone: Double = 1
    /// gain = 1 − smoothstep((|v| − velocityFull)/(velocityQuiet − velocityFull)): slow = loud, fast = quiet.
    public var velocityFull: Double = 9.5
    public var velocityQuiet: Double = 100.5
    /// rate = rateMin + rateSpan·min(1, |v|/rateVelocity).
    public var rateMin: Double = 0.80
    public var rateSpan: Double = 0.30
    public var rateVelocity: Double = 100
    /// One-pole smoothing time constants (s).
    public var gainTau: Double = 0.05
    public var rateTau: Double = 0.08
    /// LidAngleSensor plays at playerNode.volume = gain × 2; we clamp the product to 1 and scale by the user volume.
    public var outputGain: Double = 2
    /// Output gain below this counts as silent (−60 dB) …
    public var silenceLevel: Double = 0.001
    /// … and after this long silent (s) the target reports audible = false (the loop may stop).
    public var stopAfterSilence: Double = 0.5
    public init() {}
}

public struct CreakTarget: Sendable, Equatable {
    public var gain: Float
    public var rate: Float
    /// False when the loop can be stopped (silent for > 0.5 s).
    public var audible: Bool
    public init(gain: Float, rate: Float, audible: Bool) { self.gain = gain; self.rate = rate; self.audible = audible }
}

public struct CreakModel: Sendable {
    public var config: CreakConfig

    /// Smoothed gain before outputGain (0…1) and smoothed rate.
    private var gain: Double = 0
    private var rate: Double
    /// Seconds the output has been silent; starts "silent forever" so nothing plays before the first movement.
    private var silentFor: Double = .infinity

    public init(config: CreakConfig = CreakConfig()) {
        self.config = config
        rate = config.rateMin
    }

    /// Unsmoothed targets for one |velocity| (°/s): gain before outputGain (0…1) and playback rate.
    public func targets(forSpeed speed: Double) -> (gain: Double, rate: Double) {
        let c = config
        let s = speed.isFinite ? abs(speed) : 0
        let gain: Double
        if s < c.deadzone {
            gain = 0
        } else {
            let span = c.velocityQuiet - c.velocityFull
            let x = span > 0 ? (s - c.velocityFull) / span : (s < c.velocityFull ? 0 : 1)
            gain = min(1, max(0, 1 - Self.smoothstep(x)))
        }
        let norm = c.rateVelocity > 0 ? min(1, s / c.rateVelocity) : 1
        return (gain, c.rateMin + c.rateSpan * norm)
    }

    /// Advances the smoothing by `dt` and returns the loop's target (user volume applied by the caller).
    public mutating func update(_ reading: LidReading, dt: Double) -> CreakTarget {
        let target = targets(forSpeed: reading.velocity)
        let step = dt.isFinite ? max(0, dt) : 0
        gain += (target.gain - gain) * Self.alpha(step, tau: config.gainTau)
        rate += (target.rate - rate) * Self.alpha(step, tau: config.rateTau)
        var out = min(1, max(0, gain * config.outputGain))
        if out < config.silenceLevel {
            if silentFor.isFinite { silentFor += step }
        } else {
            silentFor = 0
        }
        let audible = silentFor <= config.stopAfterSilence
        if !audible {
            gain = 0                                    // no denormal tail while stopped
            out = 0
        }
        return CreakTarget(gain: Float(out), rate: Float(rate), audible: audible)
    }

    public mutating func reset() {
        gain = 0
        rate = config.rateMin
        silentFor = .infinity
    }

    // MARK: Private

    private static func smoothstep(_ x: Double) -> Double {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    /// Exact one-pole step for `dt` (independent of the update rate).
    private static func alpha(_ dt: Double, tau: Double) -> Double {
        guard dt > 0 else { return 0 }
        guard tau > 0, tau.isFinite else { return 1 }
        return 1 - exp(-dt / tau)
    }
}
