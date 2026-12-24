// EventArbiter.swift — cross-mode arbitration (docs/ARCHITECTURE.md §4.1).
// Pure value type; the app wraps it in a lock so the accelerometer queue (impacts) and the events queue
// (everything else) share one instance. All times are MonotonicClock seconds.
import Foundation

public struct ArbiterConfig: Sendable, Equatable {
    /// Inside one window only the highest-priority discrete sound plays (later, lower or equal ones drop;
    /// a later higher one still plays — "upgrade").
    public var window: Double = 1.5
    /// Impacts within this many seconds AFTER a usb/power event are suppressed (plug jolt).
    public var plugImpactSuppression: Double = 1.5
    /// Minimum spacing between two discrete event sounds (s), regardless of priority.
    public var minEventSpacing: Double = 0.25
    /// After launch, USB/power edges are absorbed for this long (devices still enumerating at login).
    public var startupGrace: Double = 2
    /// After didWake, USB/power/lid edges are absorbed for this long; willSleep → didWake absorbs everything.
    public var wakeGrace: Double = 4
    /// Impacts up to this long BEFORE a usb/power event also count as its jolt (advanced.impactLookahead: the
    /// slap pipeline may hold a hit this long so a plug that enumerates meanwhile can still suppress it).
    public var impactLookahead: Double = 0
    /// willSleep without a didWake for this long is treated as a missed wake (the asleep rule lifts and the wake
    /// grace runs from that moment), so a lost notification cannot mute the app for good. MonotonicClock stops
    /// during real sleep, so a genuine sleep never comes close. Non-positive or infinite disables it.
    public var missedWakeTimeout: Double = 120

    public init() {}
    public init(settings: AdvancedSettings) {
        self.init()
        window = settings.arbiterWindow
        plugImpactSuppression = settings.plugImpactSuppression
        impactLookahead = settings.impactLookahead
    }
}

public enum ArbiterVerdict: Sendable, Equatable {
    case play
    case suppress(reason: String)
}

/// The `ArbiterVerdict.suppress` reasons (short English phrases; the app's L10n.rejectReason maps them).
public enum ArbiterReason {
    public static let alarm = "alarm"
    public static let asleep = "asleep"
    public static let startupGrace = "startup grace"
    public static let wakeGrace = "wake grace"
    public static let plugJolt = "plug jolt"
    public static let spacing = "spacing"
    public static let window = "arbiter window"
}

/// Rules, in order:
///   1. alarm active → everything except priority .alarm/.preview is suppressed ("alarm")
///   2. asleep (willSleep … didWake) → suppress ("asleep"); within startupGrace / wakeGrace → suppress usb/power/lid
///   3. impact within plugImpactSuppression after a usb/power event → suppress ("plug jolt")
///   4. discrete sound within minEventSpacing of the previous one → suppress ("spacing")
///   5. inside the current window: priority > window max → play (upgrade); else suppress ("arbiter window")
///   6. otherwise open a new window and play
/// Impacts take part in windows like any other sound (priority .impact), so a USB rule sound that arrives
/// right after a slap still plays (upgrade), but a slap right after a USB sound does not (rule 3).
///
/// Details (the parts §4.1 leaves open):
///   - .alarm / .preview are exclusive: only "asleep" can hold them back (no grace, spacing or window), but once
///     played they hold back other sounds like any sound.
///   - Each played sound opens its own window: for `window` s it holds back same-or-lower priorities, so an
///     upgrade starts a fresh window at the higher priority.
///   - Impact ↔ impact is the slap cooldown's business (0.1–3 s, user set): impacts never hold back impacts.
///   - An impact never holds back a usb/power sound and never applies spacing: a hit right before a plug is
///     usually that plug's own jolt (it lands before USB enumeration), so the plug sound still plays — this is
///     what makes `impact@3, usb.attach@3.4` play both even for a default (.usbDefault) sound.
///   - Grace applies to the edge's own time (`event.time`, capped at `now`), so a USB burst that started inside
///     the grace but was delivered after it is still absorbed. A lid *open* after wake is not absorbed: opening
///     the lid is what wakes a clamshell-sleeping Mac, and that open sound must play (dark wakes are filtered
///     upstream). The startup grace absorbs both lid directions.
///   - Sleep separates sounds in real time even though MonotonicClock stops: windows, spacing and plug jolts
///     recorded before the last wake are ignored.
///   - Plug jolts are recorded for every usb/power edge seen (admitted or noted, played or not): the cable moved
///     either way. An impact counts as the jolt from slightly before the edge (impactLookahead + 0.1 s, the
///     trigger-vs-emit slack) to plugImpactSuppression after it was routed.
///   - A non-finite `now` only gets rules 1–2 and records nothing. Non-finite config values act as their
///     defaults, negative ones as 0.
///
/// `impactSuppression(at: t)` is exactly the verdict `admit` returns for a `.impact` event at priority .impact
/// with `now: t` (both evaluate the same state through one function; impacts have no other bookkeeping).
public struct EventArbiter: Sendable, Equatable {
    public var config: ArbiterConfig

    private let launchedAt: Double
    private var alarmActive = false
    /// willSleep time while asleep (nil when awake).
    private var asleepSince: Double?
    /// Time of the last didWake.
    private var wokeAt: Double?
    /// The latest played sound per (impact?, priority): enough for spacing (latest overall) and windows (latest
    /// at each priority), and bounded.
    private var played: [Played] = []
    /// Recent usb/power edges for the plug-jolt rule, oldest first.
    private var plugs: [PlugSpan] = []

    private struct Played: Sendable, Equatable {
        var time: Double
        var priority: SoundPriority
        var isImpact: Bool
    }

    private struct PlugSpan: Sendable, Equatable {
        /// When the edge happened (event.time, capped at the time it was routed).
        var start: Double
        /// When the arbiter learned about it (≥ start).
        var end: Double
    }

    private enum Kind: Equatable {
        case impact, plug, lidOpened, lidClosed, other
    }

    /// Entries this far "in the future" of `now` are stale (a clock that jumps backwards re-arms, as Cooldown
    /// does); smaller offsets are cross-queue ordering and count as simultaneous.
    static let clockSlack: Double = 1.0
    /// An impact whose trigger time is this much before a known plug edge still counts as its jolt (the hit is
    /// emitted after the detector's peak hold, so its trigger time can precede an edge routed meanwhile).
    static let plugLeadSlack: Double = 0.1
    static let maxPlugSpans = 8

    public init(config: ArbiterConfig = ArbiterConfig(), launchedAt: Double) {
        self.config = config
        self.launchedAt = launchedAt.isFinite ? launchedAt : 0
    }

    /// Decide whether `event`'s sound (at `priority`) may play now. Records it when the verdict is .play.
    public mutating func admit(_ event: SlapEvent, priority: SoundPriority, now: Double) -> ArbiterVerdict {
        prune(now: now)
        bookkeep(event, now: now)
        let kind = Self.kind(of: event.kind)
        if let reason = suppression(kind: kind, priority: priority, happenedAt: Self.happened(event, now: now), now: now) {
            return .suppress(reason: reason)
        }
        if now.isFinite { record(Played(time: now, priority: priority, isImpact: kind == .impact)) }
        return .play
    }

    /// Bookkeeping for events that never produce a sound themselves (sleep/wake, usb/power edges whose sound
    /// is disabled — the plug jolt still has to suppress impacts).
    public mutating func note(_ event: SlapEvent, now: Double) {
        prune(now: now)
        bookkeep(event, now: now)
    }

    /// Non-mutating pre-check for the accelerometer queue hot path: the reason an impact at `t` would be
    /// suppressed, or nil.
    public func impactSuppression(at t: Double) -> String? {
        suppression(kind: .impact, priority: .impact, happenedAt: t, now: t)
    }

    public mutating func setAlarmActive(_ active: Bool, now: Double) {
        prune(now: now)
        alarmActive = active
    }

    public var isAlarmActive: Bool { alarmActive }

    // MARK: - Rules

    private func suppression(kind: Kind, priority: SoundPriority, happenedAt: Double, now: Double) -> String? {
        let exclusive = priority >= .preview
        // 1. Alarm exclusivity.
        if alarmActive && !exclusive { return ArbiterReason.alarm }
        // 2. Sleep, then the startup / wake grace for hardware edges.
        let sleep = sleepState(at: now)
        if sleep.asleep { return ArbiterReason.asleep }
        if exclusive || !now.isFinite { return nil }
        if let reason = graceReason(kind: kind, at: happenedAt, wake: sleep.wake) { return reason }
        // Entries from before the last wake are separated by the sleep in real time.
        let since = sleep.wake ?? -Double.infinity
        // 3. Plug jolt.
        if kind == .impact && isPlugJolt(at: now, since: since) { return ArbiterReason.plugJolt }
        // 4. Spacing: only non-impact sounds space later ones (an impact never holds back an event sound).
        let spacing = Self.finiteNonNegative(config.minEventSpacing, fallback: ArbiterConfig().minEventSpacing)
        for p in played where !p.isImpact && p.time >= since && Self.inside(now - p.time, spacing) {
            return ArbiterReason.spacing
        }
        // 5. Window: a same-or-higher priority played inside the window holds this one back.
        let window = Self.finiteNonNegative(config.window, fallback: ArbiterConfig().window)
        for p in played where p.time >= since && p.priority >= priority && Self.inside(now - p.time, window) {
            if p.isImpact && (kind == .impact || kind == .plug) { continue }
            return ArbiterReason.window
        }
        // 6. Play (the caller records it).
        return nil
    }

    private func graceReason(kind: Kind, at t: Double, wake: Double?) -> String? {
        guard kind == .plug || kind == .lidOpened || kind == .lidClosed, t.isFinite else { return nil }
        let startup = Self.finiteNonNegative(config.startupGrace, fallback: ArbiterConfig().startupGrace)
        if t - launchedAt < startup { return ArbiterReason.startupGrace }
        if let wake, kind != .lidOpened {
            let grace = Self.finiteNonNegative(config.wakeGrace, fallback: ArbiterConfig().wakeGrace)
            if t - wake < grace { return ArbiterReason.wakeGrace }
        }
        return nil
    }

    private func isPlugJolt(at t: Double, since: Double) -> Bool {
        let after = plugSuppression
        guard after > 0 else { return false }
        let lead = plugLead
        return plugs.contains { span in
            span.end >= since && t >= span.start - lead && t - span.end < after
        }
    }

    private var plugSuppression: Double {
        Self.finiteNonNegative(config.plugImpactSuppression, fallback: ArbiterConfig().plugImpactSuppression)
    }

    private var plugLead: Double {
        Self.finiteNonNegative(config.impactLookahead, fallback: 0) + Self.plugLeadSlack
    }

    /// Asleep at `now`, and the effective last wake (didWake, or the missed-wake recovery point).
    private func sleepState(at now: Double) -> (asleep: Bool, wake: Double?) {
        guard let since = asleepSince else { return (false, wokeAt) }
        let timeout = config.missedWakeTimeout
        if timeout > 0, timeout.isFinite, now.isFinite, now - since >= timeout {
            let recovered = since + timeout
            return (false, max(wokeAt ?? recovered, recovered))
        }
        return (true, wokeAt)
    }

    // MARK: - State

    private mutating func bookkeep(_ event: SlapEvent, now: Double) {
        let t = Self.happened(event, now: now)
        switch event.kind {
        case .sleep(.willSleep):
            guard t.isFinite else { return }
            asleepSince = t
        case .sleep(.didWake):
            guard t.isFinite else { return }
            asleepSince = nil
            wokeAt = max(wokeAt ?? t, t)
        case .usb, .power:
            guard t.isFinite else { return }
            let end = now.isFinite ? max(t, now) : t
            plugs.append(PlugSpan(start: t, end: end))
            if plugs.count > Self.maxPlugSpans { plugs.removeFirst(plugs.count - Self.maxPlugSpans) }
        case .impact, .lid, .screenLock, .tamper:
            break
        }
    }

    private mutating func record(_ p: Played) {
        played.removeAll { $0.isImpact == p.isImpact && $0.priority == p.priority }
        played.append(p)
    }

    /// Drops entries that can no longer affect a verdict at `now` (or later, unless the clock jumps back).
    private mutating func prune(now: Double) {
        guard now.isFinite else { return }
        let keep = max(Self.finiteNonNegative(config.window, fallback: ArbiterConfig().window),
                       Self.finiteNonNegative(config.minEventSpacing, fallback: ArbiterConfig().minEventSpacing))
        played.removeAll { now - $0.time >= keep || $0.time - now > Self.clockSlack }
        let after = plugSuppression, lead = plugLead
        plugs.removeAll { now - $0.end >= after || $0.start - now > Self.clockSlack + lead }
    }

    // MARK: - Helpers

    private static func kind(of kind: SlapEventKind) -> Kind {
        switch kind {
        case .impact: .impact
        case .usb, .power: .plug
        case .lid(.opened, _, _): .lidOpened
        case .lid(.closed, _, _): .lidClosed
        case .screenLock, .sleep, .tamper: .other
        }
    }

    /// When the event happened: its own time, never later than `now` (a late-delivered edge keeps its time).
    private static func happened(_ event: SlapEvent, now: Double) -> Double {
        guard event.time.isFinite else { return now }
        return now.isFinite ? min(event.time, now) : event.time
    }

    /// `dt = now − entry time` inside a span of `width` (small negative offsets count as simultaneous).
    private static func inside(_ dt: Double, _ width: Double) -> Bool {
        dt > -clockSlack && dt < width
    }

    private static func finiteNonNegative(_ v: Double, fallback: Double) -> Double {
        v.isFinite ? max(0, v) : fallback
    }
}
