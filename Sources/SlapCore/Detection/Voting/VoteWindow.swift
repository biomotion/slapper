// VoteWindow.swift — time-based sample window and order statistics for VotingImpactDetector.
import Foundation

/// FIFO of (time, value) pairs. Old entries are evicted by time, so a window covers the same number of
/// SECONDS at any sample rate (detector.go counts samples at 100 Hz). Amortised O(1) append and evict.
struct TimedWindow: Sendable {
    private var times: [Double] = []
    private var values: [Double] = []
    private var head = 0

    var count: Int { values.count - head }
    var isEmpty: Bool { head == values.count }
    var oldestTime: Double? { isEmpty ? nil : times[head] }
    /// The live values, oldest first.
    var current: ArraySlice<Double> { values[head...] }

    mutating func append(_ value: Double, at t: Double) {
        times.append(t)
        values.append(value)
    }

    /// Removes and returns the oldest value if its time is ≤ `cutoff`; nil otherwise. Call until nil to evict.
    mutating func removeOldest(ifAtOrBefore cutoff: Double) -> Double? {
        guard head < values.count, times[head] <= cutoff else {
            compactIfNeeded()
            return nil
        }
        let v = values[head]
        head += 1
        return v
    }

    mutating func removeAll() {
        times.removeAll(keepingCapacity: true)
        values.removeAll(keepingCapacity: true)
        head = 0
    }

    private mutating func compactIfNeeded() {
        if head == values.count {
            removeAll()
        } else if head >= 2048, head * 2 >= values.count {
            times.removeFirst(head)
            values.removeFirst(head)
            head = 0
        }
    }
}

enum OrderStatistics {
    /// detector.go's median: element n/2 of the sorted values (the upper median for even n). Reorders `values`.
    static func upperMedian(selecting values: inout [Double]) -> Double {
        precondition(!values.isEmpty)
        return select(&values, values.count / 2)
    }

    /// The k-th smallest value (0-based), as `values.sorted()[k]`, by Wirth's selection: average O(n) instead
    /// of a sort. Reorders `values`; the values must not be NaN.
    static func select(_ a: inout [Double], _ k: Int) -> Double {
        precondition(a.indices.contains(k))
        var l = 0, m = a.count - 1
        while l < m {
            let x = a[k]
            var i = l, j = m
            repeat {
                while a[i] < x { i += 1 }
                while x < a[j] { j -= 1 }
                if i <= j {
                    a.swapAt(i, j)
                    i += 1
                    j -= 1
                }
            } while i <= j
            if j < k { l = i }
            if k < i { m = j }
        }
        return a[k]
    }
}
