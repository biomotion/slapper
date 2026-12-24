// Combo.swift — fighting-game combo counter (ComboConfig semantics, docs/ARCHITECTURE.md §7.4).
import Foundation

/// What one hit (or a chain end) means for the combo pack.
public struct ComboStep: Sendable, Equatable {
    /// Hits in the current chain including this one (0 for a chain-end step).
    public var count: Int
    /// Tier reached so far in this chain (0 = below the first threshold).
    public var tier: Int
    /// This hit unlocked `tier` (play combo.tier<tier>).
    public var newTier: Bool
    /// This hit must use combo.hit.heavy (heavyFromTier reached).
    public var heavy: Bool
    /// Play combo.ko now (ko == .maxTier on this hit, or .chainEnd when the chain timed out).
    public var ko: Bool

    public init(count: Int, tier: Int, newTier: Bool, heavy: Bool, ko: Bool) {
        self.count = count; self.tier = tier; self.newTier = newTier; self.heavy = heavy; self.ko = ko
    }
}

/// Counts chained hits. A hit more than chainWindow after the previous one starts a new chain at count 1.
/// Cooldown-rejected hits never reach it (they neither play nor count).
///
/// - A gap of exactly chainWindow still continues the chain; `chainEnded` fires once now − lastHit > chainWindow.
/// - tier = number of tierThresholds ≤ count (so it never decreases inside a chain); `newTier` marks the hit
///   where it went up.
/// - ko == .maxTier: the hit whose count first exceeds the last threshold reports ko and the chain restarts
///   (the next hit counts 1). ko == .chainEnd: the chain-end step reports ko if tier ≥ koMinTier.
/// - heavyFromTier / koMinTier outside 1...tierCount (validated packs never have it) are clamped into it, so
///   "heavy at max combo" and the K.O. stay reachable.
/// - A hit that arrives after the chain timed out without `chainEnded` having been called starts a new chain
///   silently (a stale K.O. is never reported late).
public struct ComboTracker: Sendable, Equatable {
    public var config: ComboConfig
    public private(set) var count: Int
    public private(set) var tier: Int
    public private(set) var lastHit: Double?

    public init(config: ComboConfig = ComboConfig()) {
        self.config = config
        self.count = 0
        self.tier = 0
        self.lastHit = nil
    }

    public mutating func registerHit(at t: Double) -> ComboStep {
        if let last = lastHit, count > 0, t - last <= config.chainWindow {
            count += 1
            lastHit = max(last, t)
        } else {
            count = 1
            tier = 0
            lastHit = t
        }
        let reached = config.tierThresholds.reduce(0) { $0 + (count >= $1 ? 1 : 0) }
        let newTier = reached > tier
        tier = max(tier, reached)
        let heavy = heavyFromTier.map { tier >= $0 } ?? false
        var ko = false
        if config.ko == .maxTier, let lastThreshold = config.tierThresholds.max(), count > lastThreshold {
            ko = true
        }
        let step = ComboStep(count: count, tier: tier, newTier: newTier, heavy: heavy, ko: ko)
        if ko {
            // The K.O. closes the chain: the next hit starts over at 1.
            count = 0
            tier = 0
        }
        return step
    }

    /// Call periodically (the slap pipeline calls it per sample batch). When the chain has timed out at `now`
    /// it resets and returns a step with ko = true if ko == .chainEnd and tier ≥ koMinTier (else ko = false);
    /// returns nil while the chain is alive or already reset.
    public mutating func chainEnded(at now: Double) -> ComboStep? {
        guard count > 0, let last = lastHit, now - last > config.chainWindow else { return nil }
        let reached = tier
        let ko = config.ko == .chainEnd && config.tierCount > 0 && reached >= koMinTier
        reset()
        return ComboStep(count: 0, tier: reached, newTier: false, heavy: false, ko: ko)
    }

    public mutating func reset() {
        count = 0
        tier = 0
        lastHit = nil
    }

    // MARK: - Private

    private var heavyFromTier: Int? {
        config.heavyFromTier.map { min(max($0, 1), max(config.tierCount, 1)) }
    }

    private var koMinTier: Int { min(max(config.koMinTier, 1), max(config.tierCount, 1)) }
}
