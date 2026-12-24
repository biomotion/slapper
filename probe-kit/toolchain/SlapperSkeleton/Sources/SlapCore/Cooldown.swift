/// Rate limiter: allows at most one event per `interval` seconds.
///
/// Time is injected (seconds on any monotonic clock, e.g. mach/continuous time or a sensor
/// timestamp), so the type is pure and deterministic under test with a fake clock.
public struct Cooldown: Sendable, Equatable {
    /// Minimum spacing between accepted events, in seconds.
    public var interval: Double
    /// Timestamp of the last accepted event, or nil if none yet.
    public private(set) var lastFired: Double?

    public init(interval: Double) {
        precondition(interval >= 0, "interval must be >= 0")
        self.interval = interval
    }

    /// True if an event at `now` would be accepted (does not change state).
    public func isReady(at now: Double) -> Bool {
        guard let last = lastFired else { return true }
        // A clock that jumps backwards (e.g. a different timebase) re-arms rather than blocking forever.
        if now < last { return true }
        return now - last >= interval
    }

    /// Accepts the event and records `now` if the cooldown has elapsed; returns whether it fired.
    @discardableResult
    public mutating func tryFire(at now: Double) -> Bool {
        guard isReady(at: now) else { return false }
        lastFired = now
        return true
    }

    /// Seconds until the next event would be accepted (0 if ready).
    public func remaining(at now: Double) -> Double {
        guard let last = lastFired, now >= last else { return 0 }
        return max(0, interval - (now - last))
    }

    public mutating func reset() { lastFired = nil }
}
