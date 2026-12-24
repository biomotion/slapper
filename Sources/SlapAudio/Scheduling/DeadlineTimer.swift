// DeadlineTimer.swift — one strict DispatchSourceTimer, re-armed to an absolute MonotonicClock deadline.
//
// SoundEngine arms it for the earliest pending delayed play. `.strict` plus a 1 ms leeway keeps the firing within
// a few ms of the deadline (asyncAfter can be ~5 % late on long delays, docs/ARCHITECTURE.md §13; measured here:
// the timer fires about one leeway late, 2.1 ms median with a 2 ms leeway). It never fires early because the
// DispatchTime deadline is computed after reading the clock.
import Foundation
import SlapCore

final class DeadlineTimer {
    /// ≤ 5 ms required (docs/ARCHITECTURE.md §5.3).
    static let leeway = DispatchTimeInterval.milliseconds(1)
    /// Deadlines further out are clamped (avoids DispatchTime overflow).
    static let maxDelay: Double = 1e6

    private let source: DispatchSourceTimer
    private var cancelled = false

    /// `handler` runs on `queue`. Arm, disarm and cancel must be called on `queue` as well.
    init(queue: DispatchQueue, handler: @escaping () -> Void) {
        source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        source.setEventHandler(handler: handler)
        source.schedule(deadline: .distantFuture, repeating: .never, leeway: Self.leeway)
        source.resume()
    }

    deinit { cancel() }

    /// Fires once at `deadline` (MonotonicClock seconds; a past deadline fires immediately). Replaces any
    /// earlier arming.
    func arm(at deadline: Double) {
        guard !cancelled else { return }
        let delay = min(max(0, deadline - MonotonicClock.now()), Self.maxDelay)
        source.schedule(deadline: .now() + delay, repeating: .never, leeway: Self.leeway)
    }

    func disarm() {
        guard !cancelled else { return }
        source.schedule(deadline: .distantFuture, repeating: .never, leeway: Self.leeway)
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        source.cancel()
    }
}
