// AnnouncerQueue.swift — one combo announcer line at a time (docs/ARCHITECTURE.md §7.4).
import Foundation

/// Keeps combo announcer lines (combo.tier*, combo.ko) from talking over each other.
///
/// With tierThresholds [2…9] every hit from the 2nd to the 9th reaches a new tier, but the lines last 1–2.5 s,
/// so at one hit per second three or more would overlap. The slap pipeline asks this queue when to start each
/// line it is about to schedule:
///   - a line never starts before the line in progress has ended (+ `gap`); it waits instead;
///   - a waiting line that has not started yet is superseded by a newer one (latest wins): the caller cancels
///     it (SoundEngine.cancelDelayed(channel: .announcer)), so after the current line only the newest tier
///     reached is announced and the tiers skipped meanwhile are dropped, never queued. A K.O. is a line like the
///     others, and being the last one of a chain it is never superseded.
/// Times are the caller's clock (MonotonicClock seconds); `duration` is the line's length at its playback rate.
public struct AnnouncerQueue: Sendable, Equatable {
    /// When the caller should start a line, and whether the waiting line must be cancelled first.
    public struct Decision: Sendable, Equatable {
        /// Seconds from `now` (≥ the requested delay).
        public var delay: Double
        /// A waiting, not yet started line is superseded: cancel it before scheduling this one.
        public var cancelsPending: Bool

        public init(delay: Double, cancelsPending: Bool) { self.delay = delay; self.cancelsPending = cancelsPending }
    }

    /// A scheduled line: start and end in clock seconds.
    public struct Line: Sendable, Equatable {
        public var start: Double
        public var end: Double

        public init(start: Double, end: Double) { self.start = start; self.end = end }
    }

    /// Silence between two lines (s).
    public var gap: Double
    /// A waiting line this close to its start (s) counts as started: the audio timer may already have fired, and
    /// a cancel would come too late.
    public var startMargin: Double
    /// The line in progress (or the last one that played).
    public private(set) var current: Line?
    /// The line waiting for `current` to end.
    public private(set) var pending: Line?

    public init(gap: Double = 0.05, startMargin: Double = 0.02) {
        self.gap = gap
        self.startMargin = startMargin
    }

    /// Plans a line requested at `now + requestedDelay` lasting `duration`. Non-finite or negative inputs count
    /// as 0. A line that starts later than `startMargin` from now waits (and can still be superseded).
    public mutating func schedule(requestedDelay: Double, duration: Double, now: Double) -> Decision {
        promote(now: now)
        let cancels = pending != nil
        pending = nil
        let requested = now + Self.nonNegative(requestedDelay)
        let start = max(requested, current.map { $0.end + Self.nonNegative(gap) } ?? requested)
        let line = Line(start: start, end: start + Self.nonNegative(duration))
        if start <= now + Self.nonNegative(startMargin) { current = line } else { pending = line }
        return Decision(delay: start - now, cancelsPending: cancels)
    }

    /// Forget every line (pack switch, Slap Mode off, sensor restart; the caller also cancels its delayed plays).
    public mutating func reset() {
        current = nil
        pending = nil
    }

    /// A waiting line whose start has come is the line in progress now.
    private mutating func promote(now: Double) {
        if let p = pending, p.start <= now + Self.nonNegative(startMargin) {
            current = p
            pending = nil
        }
    }

    private static func nonNegative(_ x: Double) -> Double { x.isFinite ? max(0, x) : 0 }
}
