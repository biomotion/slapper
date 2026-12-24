// DelayQueue.swift — pending delayed one-shots in due order (pure value type).
//
// SoundEngine keeps one DelayQueue under its lock, so a cancel takes effect for the caller immediately: a play
// counts as started once popDue() has returned it. The queue also carries the busyUntil each pending play will
// cause (when the clip length is known), so the impact gate is covered from schedule time and a cancelled
// announcement is retracted.
import Foundation
import SlapCore

struct DelayedPlay: Equatable {
    let id: UInt64
    /// SoundEngine.cacheKey of the request URL.
    let url: URL
    /// Sanitized volume and rate.
    let volume: Float
    let rate: Float
    let channel: SoundChannel
    /// Clock seconds at which the play is due.
    let due: Double
    /// busyUntil this play will cause (due + length / rate + playback tail), nil while the length is unknown.
    var busyEnd: Double?
}

struct DelayQueue {
    struct Counters: Equatable {
        var scheduled = 0, fired = 0, cancelled = 0, dropped = 0
    }

    /// Ascending by due time; equal due times keep scheduling order.
    private(set) var items: [DelayedPlay] = []
    /// Max busyEnd over the pending items (-infinity if none is known).
    private(set) var announcedBusy = -Double.infinity
    private(set) var counters = Counters()
    private var nextID: UInt64 = 1

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }
    var nextDue: Double? { items.first?.due }

    func contains(_ id: UInt64) -> Bool { items.contains { $0.id == id } }

    /// Inserts a play and returns its id.
    @discardableResult
    mutating func add(url: URL, volume: Float, rate: Float, channel: SoundChannel, due: Double,
                      busyEnd: Double? = nil) -> UInt64 {
        let id = nextID
        nextID &+= 1
        let play = DelayedPlay(id: id, url: url, volume: volume, rate: rate, channel: channel, due: due, busyEnd: busyEnd)
        let index = items.firstIndex { $0.due > due } ?? items.endIndex
        items.insert(play, at: index)
        if let busyEnd { announcedBusy = max(announcedBusy, busyEnd) }
        counters.scheduled += 1
        return id
    }

    /// Records the busyUntil of a pending play once its length is known. False if it is no longer pending.
    @discardableResult
    mutating func announce(_ id: UInt64, busyEnd: Double) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        items[i].busyEnd = busyEnd
        announcedBusy = max(announcedBusy, busyEnd)
        return true
    }

    /// Removes a pending play that can never start (its file failed to decode). False if it was not pending.
    @discardableResult
    mutating func drop(_ id: UInt64) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        items.remove(at: i)
        counters.dropped += 1
        recomputeAnnouncedBusy()
        return true
    }

    /// Removes the pending plays of `channel` (nil = all). Returns how many were removed.
    @discardableResult
    mutating func cancel(channel: SoundChannel?) -> Int {
        let before = items.count
        if let channel { items.removeAll { $0.channel == channel } } else { items.removeAll() }
        let removed = before - items.count
        if removed > 0 {
            counters.cancelled += removed
            recomputeAnnouncedBusy()
        }
        return removed
    }

    /// Removes and returns, in due order, the plays due at `now` (due ≤ now + tolerance).
    mutating func popDue(now: Double, tolerance: Double) -> [DelayedPlay] {
        let limit = now + max(tolerance, 0)
        let n = items.firstIndex { $0.due > limit } ?? items.endIndex
        guard n > 0 else { return [] }
        let due = Array(items[..<n])
        items.removeFirst(n)
        counters.fired += n
        recomputeAnnouncedBusy()
        return due
    }

    private mutating func recomputeAnnouncedBusy() {
        announcedBusy = items.reduce(-Double.infinity) { max($0, $1.busyEnd ?? -.infinity) }
    }
}
