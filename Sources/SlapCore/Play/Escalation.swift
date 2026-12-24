// Escalation.swift — heat score for escalation packs (spank formula, docs/ARCHITECTURE.md §7.3).
import Foundation

/// score ← score·0.5^(Δt/halfLife) + 1 per accepted hit; a gap > resetAfter restarts at 1.
/// level(N) = min(⌊N·(1 − e^(−(score−1)/scale))⌋, N−1), scale = config.scale ?? (ssMax − 1)/ln(N+1),
/// ssMax = 1/(1 − 0.5^(cooldown/halfLife)). Example: cooldown 1 s, N = 60 → ssMax ≈ 43.8, scale ≈ 10.4.
///
/// N is the number of levels (`config.levels ?? count`). ssMax is the score that sustained slapping at the
/// fastest allowed rate (one hit per cooldown) converges to, so only that reaches the last level.
/// Out-of-range configuration (validated packs never have it) falls back to the defaults instead of trapping:
/// halfLife ≤ 0 → 30 s, scale ≤ 0 → derived, levels < 1 → 1, cooldown ≤ 0 → 0.1 s.
public struct EscalationTracker: Sendable, Equatable {
    public var config: EscalationConfig
    public private(set) var score: Double
    public private(set) var lastHit: Double?

    public init(config: EscalationConfig = EscalationConfig()) {
        self.config = config
        self.score = 0
        self.lastHit = nil
    }

    /// Registers an accepted hit at `t` (MonotonicClock s) and returns the new score.
    @discardableResult
    public mutating func registerHit(at t: Double) -> Double {
        if let last = lastHit, !(t - last > resetAfter) {
            // A timestamp that went backwards counts as "no time passed" (no decay).
            score = score * decay(over: max(0, t - last)) + 1
            lastHit = max(last, t)
        } else {
            score = 1
            lastHit = t
        }
        return score
    }

    /// Level index 0..<levels for a group of `count` clips (levels = config.levels ?? count).
    public func level(count: Int, cooldown: Double) -> Int {
        Self.level(score: score, levels: levels(count: count), cooldown: cooldown,
                   halfLife: halfLife, scale: config.scale)
    }

    /// The score decayed to `t` without registering a hit (menu meter). 0 before the first hit and once the
    /// gap exceeds resetAfter (the next hit starts from scratch).
    public func score(at t: Double) -> Double {
        guard let last = lastHit else { return 0 }
        let dt = max(0, t - last)
        if dt > resetAfter { return 0 }
        return score * decay(over: dt)
    }

    public mutating func reset() {
        score = 0
        lastHit = nil
    }

    // MARK: - Formula (public for the UI meter and tests)

    /// The number of levels used for a group of `count` clips: config.levels ?? count, at least 1.
    public func levels(count: Int) -> Int { max(1, config.levels ?? count) }

    /// ssMax = 1/(1 − 0.5^(cooldown/halfLife)): the score reached by hitting once per cooldown forever.
    public static func steadyStateMax(cooldown: Double, halfLife: Double) -> Double {
        let cd = validCooldown(cooldown)
        let hl = validHalfLife(halfLife)
        return 1 / (1 - pow(0.5, cd / hl))
    }

    /// scale = (ssMax − 1)/ln(levels + 1).
    public static func derivedScale(levels: Int, cooldown: Double, halfLife: Double) -> Double {
        let n = Double(max(1, levels))
        return (steadyStateMax(cooldown: cooldown, halfLife: halfLife) - 1) / log(n + 1)
    }

    /// min(⌊N·(1 − e^(−(score−1)/scale))⌋, N−1), clamped to 0...N−1. `scale` nil (or not > 0) = derived.
    public static func level(score: Double, levels: Int, cooldown: Double, halfLife: Double, scale: Double?) -> Int {
        let n = max(1, levels)
        guard n > 1, score.isFinite else { return 0 }
        let s = effectiveScale(scale, levels: n, cooldown: cooldown, halfLife: halfLife)
        let raw = Double(n) * (1 - exp(-(score - 1) / s))
        guard raw.isFinite, raw > 0 else { return 0 }
        return min(Int(raw.rounded(.down)), n - 1)
    }

    /// Continuous heat 0...1 for a meter: (1 − e^(−(score−1)/scale))·(N+1)/N, so 1 at the steady-state maximum
    /// (where the level formula gives N²/(N+1), i.e. the last level).
    public static func heat(score: Double, levels: Int, cooldown: Double, halfLife: Double, scale: Double?) -> Double {
        let n = max(1, levels)
        guard score.isFinite, score > 1 else { return 0 }
        let s = effectiveScale(scale, levels: n, cooldown: cooldown, halfLife: halfLife)
        let h = (1 - exp(-(score - 1) / s)) * Double(n + 1) / Double(n)
        return h.isFinite ? min(max(h, 0), 1) : 0
    }

    // MARK: - Private

    private var halfLife: Double { Self.validHalfLife(config.halfLife) }

    private var resetAfter: Double {
        let r = config.resetAfter
        return r.isNaN ? EscalationConfig().resetAfter : r
    }

    private func decay(over dt: Double) -> Double { pow(0.5, dt / halfLife) }

    private static func effectiveScale(_ scale: Double?, levels: Int, cooldown: Double, halfLife: Double) -> Double {
        if let s = scale, s.isFinite, s > 0 { return s }
        return derivedScale(levels: levels, cooldown: cooldown, halfLife: halfLife)
    }

    private static func validHalfLife(_ h: Double) -> Double {
        h.isFinite && h > 0 ? h : EscalationConfig().halfLife
    }

    /// The settings range is 0.1...3 s; anything non-positive would make ssMax infinite.
    private static func validCooldown(_ c: Double) -> Double {
        c.isFinite && c > 0 ? max(c, 0.01) : 0.1
    }
}
