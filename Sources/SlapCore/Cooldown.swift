// Cooldown.swift — minimum interval between reactions (time injected, so it is testable with a fake clock).

/// Minimum interval between reactions.
public struct Cooldown: Sendable, Equatable {
    /// Minimum spacing between accepted events, in seconds (negative behaves as 0).
    public var interval: Double
    /// Time of the last accepted event, or nil if none since init/reset.
    public private(set) var lastFired: Double?

    public init(interval: Double) { self.interval = interval }

    /// True if an event at `t` would be accepted (does not change state).
    public func isReady(at t: Double) -> Bool {
        guard let last = lastFired else { return true }
        // A clock that jumps backwards re-arms instead of blocking until it catches up.
        if t < last { return true }
        return t - last >= interval
    }

    /// Returns true (and arms the cooldown) if `t` is at least `interval` after the last fire.
    /// Rejected attempts do not extend the cooldown.
    @discardableResult
    public mutating func tryFire(at t: Double) -> Bool {
        guard isReady(at: t) else { return false }
        lastFired = t
        return true
    }

    /// Seconds until the next event would be accepted (0 if ready).
    public func remaining(at t: Double) -> Double {
        guard let last = lastFired, t >= last else { return 0 }
        return max(0, interval - (t - last))
    }

    public mutating func reset() { lastFired = nil }
}
