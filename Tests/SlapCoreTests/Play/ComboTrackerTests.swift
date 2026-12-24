import Foundation
import Testing
@testable import SlapCore

private func config(_ edit: (inout ComboConfig) -> Void) -> ComboConfig {
    var c = ComboConfig()
    edit(&c)
    return c
}

/// Steps for `n` hits spaced `spacing` s apart, starting at `start`.
private func run(_ c: inout ComboTracker, _ n: Int, start: Double = 0, spacing: Double = 0.5) -> [ComboStep] {
    (0..<n).map { c.registerHit(at: start + Double($0) * spacing) }
}

@Suite("ComboTracker")
struct ComboTrackerTests {
    @Test("hits within chainWindow chain; a 2.1 s gap restarts at 1")
    func chaining() {
        var c = ComboTracker()
        #expect(c.count == 0 && c.tier == 0 && c.lastHit == nil)
        #expect(run(&c, 4).map(\.count) == [1, 2, 3, 4])
        #expect(c.count == 4 && c.lastHit == 1.5)
        let restart = c.registerHit(at: 3.6)                      // 2.1 s after 1.5
        #expect(restart == ComboStep(count: 1, tier: 0, newTier: false, heavy: false, ko: false))
        #expect(c.registerHit(at: 5.5).count == 2)               // 1.9 s
        #expect(c.registerHit(at: 7.5).count == 3)               // exactly chainWindow (2.0 s) still chains
        #expect(c.registerHit(at: 9.5 + 1e-9).count == 1)        // just over it does not
    }

    @Test("tier k unlocks on the hit where count reaches tierThresholds[k-1]")
    func tiers() {
        var c = ComboTracker()
        let steps = run(&c, 12)
        #expect(steps.map(\.tier) == [0, 1, 2, 3, 4, 5, 6, 7, 8, 8, 8, 8])
        #expect(steps.map(\.newTier) == [false, true, true, true, true, true, true, true, true, false, false, false])
        #expect(steps.allSatisfy { !$0.ko })                     // default ko is .chainEnd
        // A new chain starts below the first tier again.
        #expect(c.registerHit(at: 100).tier == 0)
        #expect(c.registerHit(at: 100.5) == ComboStep(count: 2, tier: 1, newTier: true, heavy: false, ko: false))
    }

    @Test("heavy from heavyFromTier (8): the 9th hit onwards")
    func heavy() {
        var c = ComboTracker()
        let steps = run(&c, 14)
        #expect(steps.map(\.heavy) == Array(repeating: false, count: 8) + Array(repeating: true, count: 6))
        var never = ComboTracker(config: config { $0.heavyFromTier = nil })
        #expect(run(&never, 14).allSatisfy { !$0.heavy })
        var early = ComboTracker(config: config { $0.heavyFromTier = 3 })
        #expect(run(&early, 6).map(\.heavy) == [false, false, false, true, true, true])
    }

    @Test("K.O. chainEnd: after the window, only if koMinTier was reached, once")
    func koChainEnd() {
        var c = ComboTracker()
        _ = run(&c, 9)                                           // last hit at 4.0, tier 8
        #expect(c.chainEnded(at: 4.0 + 1.0) == nil)
        #expect(c.chainEnded(at: 4.0 + 2.0) == nil)              // gap == chainWindow: still alive
        #expect(c.chainEnded(at: 4.0 + 2.01) == ComboStep(count: 0, tier: 8, newTier: false, heavy: false, ko: true))
        #expect(c.chainEnded(at: 4.0 + 3) == nil)                // already reset
        #expect(c.count == 0 && c.tier == 0 && c.lastHit == nil)
        #expect(c.registerHit(at: 4.5).count == 1)               // a new chain after the end

        var short = ComboTracker()
        _ = run(&short, 5)                                       // tier 4 < koMinTier 8
        #expect(short.chainEnded(at: 2.0 + 2.5) == ComboStep(count: 0, tier: 4, newTier: false, heavy: false, ko: false))

        var low = ComboTracker(config: config { $0.koMinTier = 3 })
        _ = run(&low, 4)
        #expect(low.chainEnded(at: 10)?.ko == true)
        var fresh = ComboTracker()
        #expect(fresh.chainEnded(at: 100) == nil)                // never hit
    }

    @Test("K.O. maxTier: the hit that first exceeds the last threshold, then the chain restarts")
    func koMaxTier() {
        var c = ComboTracker(config: config { $0.ko = .maxTier })
        let steps = run(&c, 10)
        #expect(steps.prefix(9).allSatisfy { !$0.ko })
        #expect(steps[9] == ComboStep(count: 10, tier: 8, newTier: false, heavy: true, ko: true))
        #expect(c.count == 0 && c.tier == 0)
        #expect(c.chainEnded(at: 100) == nil)                    // nothing left to end
        #expect(c.registerHit(at: 5.0) == ComboStep(count: 1, tier: 0, newTier: false, heavy: false, ko: false))

        var custom = ComboTracker(config: config { $0.ko = .maxTier; $0.tierThresholds = [2, 4]; $0.heavyFromTier = 2 })
        let s = run(&custom, 6)
        #expect(s.map(\.count) == [1, 2, 3, 4, 5, 1])
        #expect(s.map(\.ko) == [false, false, false, false, true, false])
        #expect(s.map(\.heavy) == [false, false, false, true, true, false])
    }

    @Test("K.O. none: never, but the chain end is still reported")
    func koNone() {
        var c = ComboTracker(config: config { $0.ko = .none })
        #expect(run(&c, 12).allSatisfy { !$0.ko })
        #expect(c.chainEnded(at: 100) == ComboStep(count: 0, tier: 8, newTier: false, heavy: false, ko: false))
    }

    @Test("custom thresholds and chain window")
    func customThresholds() {
        var c = ComboTracker(config: config { $0.tierThresholds = [3, 6]; $0.heavyFromTier = nil; $0.chainWindow = 1 })
        let steps = run(&c, 7, spacing: 1)
        #expect(steps.map(\.tier) == [0, 0, 1, 1, 1, 2, 2])
        #expect(steps.map(\.newTier) == [false, false, true, false, false, true, false])
        #expect(c.registerHit(at: 6 + 1.01).count == 1)
    }

    @Test("a late hit after an un-ticked timeout starts a new chain silently")
    func lateHitNoStaleKO() {
        var c = ComboTracker()
        _ = run(&c, 9)
        let late = c.registerHit(at: 4.0 + 5)
        #expect(late == ComboStep(count: 1, tier: 0, newTier: false, heavy: false, ko: false))
    }

    @Test("out-of-range heavyFromTier / koMinTier are clamped into 1...tierCount")
    func clamped() {
        var c = ComboTracker(config: config { $0.heavyFromTier = 20; $0.koMinTier = 0 })
        let steps = run(&c, 9)
        #expect(steps.map(\.heavy) == Array(repeating: false, count: 8) + [true])
        var low = ComboTracker(config: config { $0.koMinTier = -5 })
        _ = run(&low, 2)                                         // tier 1
        #expect(low.chainEnded(at: 50)?.ko == true)
        var none = ComboTracker(config: config { $0.tierThresholds = [] })
        let s = run(&none, 5)
        #expect(s.allSatisfy { $0.tier == 0 && !$0.newTier && !$0.heavy })
        #expect(none.chainEnded(at: 50)?.ko == false)
    }

    @Test("timestamps going backwards keep the chain and the latest time")
    func backwards() {
        var c = ComboTracker()
        _ = c.registerHit(at: 10)
        #expect(c.registerHit(at: 9).count == 2)
        #expect(c.lastHit == 10)
    }

    @Test("reset")
    func reset() {
        var c = ComboTracker()
        _ = run(&c, 6)
        c.reset()
        #expect(c == ComboTracker())
        #expect(c.registerHit(at: 3.0).count == 1)
    }
}
