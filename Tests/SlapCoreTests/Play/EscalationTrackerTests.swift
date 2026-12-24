import Foundation
import Testing
@testable import SlapCore

/// Levels after each of `hits` hits spaced `spacing` s apart (fresh tracker).
private func levels(hits: Int, spacing: Double, count: Int, cooldown: Double,
                    config: EscalationConfig = EscalationConfig()) -> [Int] {
    var e = EscalationTracker(config: config)
    return (0..<hits).map { i in
        e.registerHit(at: 100 + Double(i) * spacing)
        return e.level(count: count, cooldown: cooldown)
    }
}

@Suite("EscalationTracker")
struct EscalationTrackerTests {
    @Test("numeric example: cooldown 1 s, N = 60 → ssMax ≈ 43.8, scale ≈ 10.4")
    func numericExample() {
        let ssMax = EscalationTracker.steadyStateMax(cooldown: 1, halfLife: 30)
        let scale = EscalationTracker.derivedScale(levels: 60, cooldown: 1, halfLife: 30)
        #expect(abs(ssMax - 43.7828) < 0.001)
        #expect(abs(scale - 10.4072) < 0.001)
        // Hand-computed (spank formula) levels for one hit per second, N = 60.
        let seq = levels(hits: 260, spacing: 1, count: 60, cooldown: 1)
        #expect(Array(seq.prefix(12)) == [0, 5, 10, 14, 18, 21, 24, 27, 30, 32, 34, 36])
        // Only sustained max-rate slapping reaches the last level: first on hit 240.
        #expect(seq.firstIndex(of: 59).map { $0 + 1 } == 240)
        #expect(seq.max() == 59)
    }

    @Test("score: +1 per hit, halves every halfLife; score(at:) decays without registering")
    func scoreUpdate() {
        var e = EscalationTracker()
        #expect(e.score == 0 && e.lastHit == nil && e.score(at: 5) == 0)
        #expect(e.registerHit(at: 10) == 1)
        #expect(abs(e.registerHit(at: 40) - 1.5) < 1e-12)       // 1·0.5 + 1
        #expect(abs(e.registerHit(at: 70) - 1.75) < 1e-12)      // 1.5·0.5 + 1
        #expect(e.lastHit == 70)
        #expect(abs(e.score(at: 130) - 1.75 / 4) < 1e-12)       // two half-lives
        #expect(abs(e.score(at: 70) - 1.75) < 1e-12)
        #expect(e.score == 1.75)                                 // score(at:) did not register anything
        #expect(e.score(at: 60) == 1.75)                         // earlier than the last hit: no decay
    }

    @Test("monotonic under sustained max-rate hits and reaches the last level")
    func monotonicToTop() {
        for (cooldown, count) in [(1.0, 19), (0.5, 19), (3.0, 5), (0.1, 60), (1.0, 1)] {
            let seq = levels(hits: 4_000, spacing: cooldown, count: count, cooldown: cooldown)
            #expect(seq.first == 0)
            #expect(zip(seq, seq.dropFirst()).allSatisfy { $0 <= $1 }, "cooldown \(cooldown) N \(count)")
            #expect(seq.last == count - 1, "cooldown \(cooldown) N \(count)")
            #expect(seq.allSatisfy { (0..<count).contains($0) })
        }
        // N = 19 at 1 s: the last level first appears on hit 178 (hand-computed).
        #expect(levels(hits: 300, spacing: 1, count: 19, cooldown: 1).firstIndex(of: 18).map { $0 + 1 } == 178)
    }

    @Test("slower than the cooldown never reaches the last level")
    func slowerStaysBelowTop() {
        // Steady state for 2 s spacing: 1/(1 − 0.5^(2/30)) ≈ 22.2 → level ⌊19·(1 − e^(−21.2/14.28))⌋ = 14.
        let seq = levels(hits: 2_000, spacing: 2, count: 19, cooldown: 1)
        #expect(seq.max() == 14)
        #expect(zip(seq, seq.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test("cooling down: a 60 s pause quarters the score and the next hit sits lower")
    func coolsDown() {
        var e = EscalationTracker()
        for i in 0..<20 { e.registerHit(at: Double(i)) }
        let before = e.level(count: 60, cooldown: 1)
        let score = e.score
        #expect(before == 46)
        #expect(abs(score - 16.2014) < 1e-3)
        #expect(abs(e.score(at: 19 + 60) - score / 4) < 1e-9)
        e.registerHit(at: 19 + 60)
        #expect(abs(e.score - (score / 4 + 1)) < 1e-9)
        #expect(e.level(count: 60, cooldown: 1) == 19)
        #expect(e.level(count: 60, cooldown: 1) < before)
        // A longer rest cools further, down to level 0 territory.
        e.registerHit(at: 79 + 290)
        #expect(e.level(count: 60, cooldown: 1) <= 1)
    }

    @Test("resetAfter: a gap longer than resetAfter restarts at 1")
    func resetAfter() {
        var e = EscalationTracker()
        for i in 0..<50 { e.registerHit(at: Double(i)) }
        #expect(e.registerHit(at: 49 + 299) > 1)                 // just inside: decayed, not reset
        #expect(e.score(at: 348 + 300.5) == 0)                   // meter shows a cold pack
        #expect(e.registerHit(at: 348 + 300.5) == 1)
        #expect(e.level(count: 19, cooldown: 1) == 0)

        var short = EscalationTracker(config: { var c = EscalationConfig(); c.resetAfter = 10; return c }())
        for i in 0..<10 { short.registerHit(at: Double(i)) }
        #expect(short.registerHit(at: 9 + 10) > 1)               // gap == resetAfter still decays
        #expect(short.registerHit(at: 19 + 10.01) == 1)
    }

    @Test("levels config: fewer levels than clips, explicit scale")
    func levelsAndScale() {
        var c = EscalationConfig()
        c.levels = 5
        let seq = levels(hits: 2_000, spacing: 1, count: 19, cooldown: 1, config: c)
        #expect(seq.allSatisfy { (0..<5).contains($0) })
        #expect(seq.last == 4 && seq.first == 0)
        #expect(EscalationTracker(config: c).levels(count: 19) == 5)
        #expect(EscalationTracker().levels(count: 19) == 19)

        // Explicit scale 2, score 2 (two simultaneous hits): ⌊10·(1 − e^(−0.5))⌋ = 3.
        c = EscalationConfig()
        c.scale = 2
        var e = EscalationTracker(config: c)
        e.registerHit(at: 0); e.registerHit(at: 0)
        #expect(e.score == 2)
        #expect(e.level(count: 10, cooldown: 1) == 3)
        #expect(e.level(count: 10, cooldown: 3) == 3)            // explicit scale ignores the cooldown
    }

    @Test("degenerate inputs stay in range and never trap")
    func degenerate() {
        var e = EscalationTracker()
        for i in 0..<100 { e.registerHit(at: Double(i) * 0.1) }
        #expect(e.level(count: 0, cooldown: 1) == 0)
        #expect(e.level(count: 1, cooldown: 1) == 0)
        for cd in [0.0, -1, .nan, .infinity, 1e-9] {
            #expect((0..<19).contains(e.level(count: 19, cooldown: cd)), "cooldown \(cd)")
        }
        var bad = EscalationConfig()
        bad.halfLife = 0; bad.levels = 0; bad.scale = -3
        var b = EscalationTracker(config: bad)
        b.registerHit(at: 0)
        #expect(abs(b.registerHit(at: 30) - 1.5) < 1e-12)       // halfLife falls back to 30 s
        #expect(b.levels(count: 19) == 1 && b.level(count: 19, cooldown: 1) == 0)
        // Timestamps going backwards: no decay, lastHit stays at the latest time.
        var back = EscalationTracker()
        back.registerHit(at: 50); back.registerHit(at: 40)
        #expect(back.score == 2 && back.lastHit == 50)
    }

    @Test("heat: 0 when cold, rises with sustained hits, 1 at the steady-state maximum")
    func heat() {
        #expect(EscalationTracker.heat(score: 0, levels: 19, cooldown: 1, halfLife: 30, scale: nil) == 0)
        #expect(EscalationTracker.heat(score: 1, levels: 19, cooldown: 1, halfLife: 30, scale: nil) == 0)
        let top = EscalationTracker.steadyStateMax(cooldown: 1, halfLife: 30)
        #expect(abs(EscalationTracker.heat(score: top, levels: 19, cooldown: 1, halfLife: 30, scale: nil) - 1) < 1e-9)
        var e = EscalationTracker()
        var last = -1.0
        for i in 0..<300 {
            e.registerHit(at: Double(i))
            let h = EscalationTracker.heat(score: e.score, levels: 19, cooldown: 1, halfLife: 30, scale: nil)
            #expect(h >= last && h <= 1)
            last = h
        }
        #expect(last > 0.99)
    }

    @Test("reset forgets the heat")
    func reset() {
        var e = EscalationTracker()
        for i in 0..<30 { e.registerHit(at: Double(i)) }
        e.reset()
        #expect(e.score == 0 && e.lastHit == nil && e == EscalationTracker())
        #expect(e.registerHit(at: 30) == 1)
    }
}
