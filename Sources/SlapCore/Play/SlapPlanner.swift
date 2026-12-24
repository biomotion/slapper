// SlapPlanner.swift — accepted impact → sounds (+ flash) for the slap mode.
// Replaces M1's direct SoundSelector use in SlapPipeline (the selector's shuffle bag is reused inside).
import Foundation

public struct SlapPlannerOptions: Sendable, Equatable {
    public var playMode: PlayMode
    public var masterVolume: Double
    /// False → every hit plays at masterVolume × group gain (no Loudness curve).
    public var dynamicVolume: Bool
    /// The slap cooldown (escalation scale depends on it).
    public var cooldown: Double
    /// User pack gain override (PackOverride.gain), 1 = none.
    public var packGain: Double
    public var announcer: Bool
    public var flash: Bool

    public init(playMode: PlayMode, masterVolume: Double, dynamicVolume: Bool = true, cooldown: Double,
                packGain: Double = 1, announcer: Bool = true, flash: Bool = false) {
        self.playMode = playMode; self.masterVolume = masterVolume; self.dynamicVolume = dynamicVolume
        self.cooldown = cooldown; self.packGain = packGain; self.announcer = announcer; self.flash = flash
    }
}

/// The slap mode's reaction to one hit (or to a combo chain end).
public struct SlapPlan: Sendable, Equatable {
    /// In play order; announcer lines carry their delay. Requests with volume 0 are omitted.
    public var sounds: [PlannedSound]
    public var flash: FlashIntent?
    public var combo: ComboStep?

    public init(sounds: [PlannedSound], flash: FlashIntent? = nil, combo: ComboStep? = nil) {
        self.sounds = sounds; self.flash = flash; self.combo = combo
    }
}

/// Per play mode (docs/ARCHITECTURE.md §7.2):
///   .random       shuffle bag over "slap"
///   .tiered       "slap.<tier>" (fallback "slap"), shuffle bag per resolved group — M1 behaviour
///   .forceOrdered index = round(intensity·(N−1)) ± 1 (random inside the window, no immediate repeat)
///   .escalation   EscalationTracker level → bucket of the ordered "slap" group
///   .combo        combo.hit.<light|medium|heavy> (heavy forced from heavyFromTier) at +0 s;
///                 combo.tier<k> at +announcerDelay on a new tier (if announcer); combo.ko when due;
///                 flash intent on every hit when options.flash && config.flash (strength grows with tier)
/// Volume: (dynamicVolume ? Loudness.volume(intensity) : 1) × group gain × packGain × masterVolume (clamped).
/// Announcer lines (combo.tier*, combo.ko) do not follow the hit's force: announcerGain × group gain × packGain ×
/// masterVolume (a fighting-game announcer speaks at one level; SlapMac's is ≈ 0.7 × master).
/// Seeded RNG → deterministic plans in tests.
///
/// Details:
/// - Fallbacks (`resolvedPlayMode`, `PlayMode.resolved`): .random/.forceOrdered/.escalation need a non-empty
///   "slap" group and .combo needs a combo.hit* group; otherwise the pack plays .tiered. A tiered pack without
///   any slap group still plays its combo.hit* clips (no combo counting).
/// - Shuffle bags (random, tiered, combo hits and lines) come from one M1 `SoundSelector` built with the
///   same seed, so .tiered reproduces M1's clips, rates and (packGain 1, dynamic volume) volumes exactly.
///   The ordered modes draw from a second RNG derived from the seed.
/// - Hit sounds use channel .slap; announcer lines (combo.tier*, combo.ko) use .announcer; all .impact
///   priority. A missing combo.hit.<x> group falls back to its sibling hit groups; a missing tier line
///   uses the highest lower tier line the pack has.
/// - K.O.: .maxTier plays it on the hit at +announcerDelay; .chainEnd plays it from `tick` (delay 0).
///   `tick` must be called periodically (also without sensor samples), or the chain-end K.O. never plays.
///   From a detector stream pass `chainClock(latestSample:detectionLatency:)`, not the newest sample time.
/// - The trackers keep counting when the computed volume is 0 (the sound is just omitted).
public struct SlapPlanner: Sendable {
    public private(set) var pack: SoundPack
    public var options: SlapPlannerOptions

    private var selector: SoundSelector
    private var rng: SplitMix64
    private var escalation: EscalationTracker
    private var combo: ComboTracker
    /// Last index drawn by the ordered modes (no immediate repeat).
    private var lastOrderedIndex: Int?
    private let hasSlapGroup: Bool
    private let hasComboHits: Bool

    public init(pack: SoundPack, options: SlapPlannerOptions, seed: UInt64? = nil) {
        self.pack = pack
        self.options = options
        self.selector = SoundSelector(pack: pack, seed: seed)
        var system = SystemRandomNumberGenerator()
        self.rng = SplitMix64(seed: seed.map { $0 ^ Self.orderedSeedSalt } ?? system.next())
        self.escalation = EscalationTracker(config: pack.manifest.escalation ?? EscalationConfig())
        self.combo = ComboTracker(config: pack.manifest.combo ?? ComboConfig())
        self.hasSlapGroup = pack.resolve(EventKey.slap) != nil
        self.hasComboHits = PlayMode.comboHitKeys.contains { pack.resolve($0) != nil }
    }

    /// Plan for an accepted (gate + cooldown passed) impact.
    public mutating func plan(for event: ImpactEvent) -> SlapPlan {
        let intensity = Self.unit(event.intensity)
        switch resolvedPlayMode {
        case .random:
            return SlapPlan(sounds: Self.compact(selectorSound(EventKey.slap, intensity: intensity)))
        case .tiered:
            return SlapPlan(sounds: Self.compact(tieredSound(event.tier, intensity: intensity)))
        case .forceOrdered:
            return SlapPlan(sounds: Self.compact(orderedSound(intensity: intensity) { n in
                let centre = Int((intensity * Double(n - 1)).rounded())
                return max(0, centre - 1)..<min(n, centre + 2)
            }))
        case .escalation:
            escalation.registerHit(at: event.time)
            let tracker = escalation
            let cooldown = options.cooldown
            return SlapPlan(sounds: Self.compact(orderedSound(intensity: intensity) { n in
                Self.bucket(level: tracker.level(count: n, cooldown: cooldown), levels: tracker.levels(count: n), count: n)
            }))
        case .combo:
            return comboPlan(event, intensity: intensity)
        }
    }

    /// Combo chain end / escalation decay housekeeping; returns a plan only when something must play (K.O.).
    /// (Escalation decays lazily from hit timestamps, so only the combo chain needs the clock.)
    public mutating func tick(now: Double) -> SlapPlan? {
        guard let step = combo.chainEnded(at: now) else { return nil }
        guard step.ko, resolvedPlayMode == .combo, options.announcer,
              let ko = announcerSound(EventKey.comboKO, channel: .announcer)
        else { return nil }
        return SlapPlan(sounds: [ko], combo: step)
    }

    /// The `now` to pass to `tick` from a detector-driven sample stream. A detector reports a hit
    /// `detectionLatency` (its peak-hold window) after the trigger time the combo counts with, so up to the
    /// newest sample time a hit just inside chainWindow may still be on its way: judging the chain end at the
    /// sample time would end the chain (and play a K.O.) first and count that hit as 1.
    public static func chainClock(latestSample t: Double, detectionLatency: Double) -> Double {
        t - (detectionLatency.isFinite ? max(0, detectionLatency) : 0)
    }

    /// A preview for the pack picker: one mid-intensity clip (combo: hit + tier-1 line).
    /// Uses channel/priority .preview, honours the announcer option and leaves heat and combo state alone.
    public mutating func preview() -> SlapPlan {
        let mid = 0.5
        switch resolvedPlayMode {
        case .random:
            return SlapPlan(sounds: Self.compact(selectorSound(EventKey.slap, intensity: mid, channel: .preview, priority: .preview)))
        case .tiered:
            return SlapPlan(sounds: Self.compact(tieredSound(.slap, intensity: mid, channel: .preview, priority: .preview)))
        case .forceOrdered, .escalation:
            return SlapPlan(sounds: Self.compact(orderedSound(intensity: mid, channel: .preview, priority: .preview) { n in
                let centre = Int((mid * Double(n - 1)).rounded())
                return max(0, centre - 1)..<min(n, centre + 2)
            }))
        case .combo:
            var sounds = Self.compact(comboHitSound(.slap, intensity: mid, channel: .preview, priority: .preview))
            if options.announcer, let key = announcerKey(forTier: 1),
               let line = announcerSound(key, delay: announcerDelay, channel: .preview, priority: .preview) {
                sounds.append(line)
            }
            return SlapPlan(sounds: sounds)
        }
    }

    /// Forget bags, heat and combo state (pack switch, sensor restart).
    public mutating func reset() {
        selector.resetBags()
        escalation.reset()
        combo.reset()
        lastOrderedIndex = nil
    }

    // MARK: - State for the UI and logs

    /// The mode actually played for `options.playMode` after the pack fallbacks (see the type comment).
    public var resolvedPlayMode: PlayMode {
        options.playMode.resolved(hasSlapGroup: hasSlapGroup, hasComboHits: hasComboHits)
    }

    /// The combo counter (count/tier for the menu; idle unless the resolved mode is .combo).
    public var comboState: ComboTracker { combo }

    /// The escalation heat score (idle unless the resolved mode is .escalation).
    public var escalationState: EscalationTracker { escalation }

    /// Escalation heat 0...1 decayed to `t` (SlapperModel.escalationHeat); nil unless the pack escalates.
    public func escalationHeat(at t: Double) -> Double? {
        guard resolvedPlayMode == .escalation, let group = pack.manifest.groups[EventKey.slap] else { return nil }
        return EscalationTracker.heat(score: escalation.score(at: t), levels: escalation.levels(count: group.files.count),
                                      cooldown: options.cooldown, halfLife: escalation.config.halfLife,
                                      scale: escalation.config.scale)
    }

    // MARK: - Combo

    private mutating func comboPlan(_ event: ImpactEvent, intensity: Double) -> SlapPlan {
        let step = combo.registerHit(at: event.time)
        var sounds = Self.compact(comboHitSound(step.heavy ? .punch : event.tier, intensity: intensity))
        if options.announcer {
            if step.newTier, step.tier > 0, let key = announcerKey(forTier: step.tier),
               let line = announcerSound(key, delay: announcerDelay, channel: .announcer) {
                sounds.append(line)
            }
            if step.ko, let ko = announcerSound(EventKey.comboKO, delay: announcerDelay, channel: .announcer) {
                sounds.append(ko)
            }
        }
        let config = combo.config
        let flash = options.flash && config.flash
            ? FlashIntent(strength: Self.flashStrength(tier: step.tier, tierCount: config.tierCount), tier: step.tier)
            : nil
        return SlapPlan(sounds: sounds, flash: flash, combo: step)
    }

    /// combo.hit.<x> for the force tier, falling back to the sibling hit groups.
    private mutating func comboHitSound(_ tier: ImpactTier, intensity: Double, channel: SoundChannel = .slap,
                                        priority: SoundPriority = .impact) -> PlannedSound? {
        guard let key = Self.comboHitKeys(tier).first(where: { pack.resolve($0) != nil }) else { return nil }
        return selectorSound(key, intensity: intensity, channel: channel, priority: priority)
    }

    /// combo.tier<k>, else the highest lower tier the pack lists, else whatever the prefix chain finds.
    private func announcerKey(forTier tier: Int) -> String? {
        for k in stride(from: tier, through: 1, by: -1) where pack.manifest.groups[EventKey.comboTier(k)]?.files.isEmpty == false {
            return EventKey.comboTier(k)
        }
        return pack.resolve(EventKey.comboTier(tier)) != nil ? EventKey.comboTier(tier) : nil
    }

    private var announcerDelay: Double {
        let d = combo.config.announcerDelay
        return d.isFinite ? max(0, d) : ComboConfig().announcerDelay
    }

    private var announcerGain: Double {
        let g = combo.config.announcerGain
        return g.isFinite ? max(0, g) : ComboConfig().announcerGain
    }

    static func comboHitKeys(_ tier: ImpactTier) -> [String] {
        switch tier {
        case .tap: [EventKey.comboHitLight, EventKey.comboHitMedium, EventKey.comboHitHeavy]
        case .slap: [EventKey.comboHitMedium, EventKey.comboHitLight, EventKey.comboHitHeavy]
        case .punch: [EventKey.comboHitHeavy, EventKey.comboHitMedium, EventKey.comboHitLight]
        }
    }

    /// 0.5 on a plain hit up to 1 at the last tier (SlapVisual adds its own tier ramp and caps).
    static func flashStrength(tier: Int, tierCount: Int) -> Double {
        guard tierCount > 0 else { return 0.5 }
        return 0.5 + 0.5 * Double(min(max(tier, 0), tierCount)) / Double(tierCount)
    }

    // MARK: - Clip selection

    private mutating func tieredSound(_ tier: ImpactTier, intensity: Double, channel: SoundChannel = .slap,
                                      priority: SoundPriority = .impact) -> PlannedSound? {
        let key = EventKey.slap(tier)
        if pack.resolve(key) != nil {
            return selectorSound(key, intensity: intensity, channel: channel, priority: priority)
        }
        return comboHitSound(tier, intensity: intensity, channel: channel, priority: priority)
    }

    /// An announcer line: announcerGain × group gain × packGain × master, whatever the hit's force.
    private mutating func announcerSound(_ key: String, delay: Double = 0, channel: SoundChannel,
                                         priority: SoundPriority = .impact) -> PlannedSound? {
        selectorSound(key, intensity: 1, extra: announcerGain, delay: delay, channel: channel, priority: priority,
                      fixedLoudness: true)
    }

    /// Shuffle-bag draw (M1 SoundSelector) with the v2 volume formula. `extra` = announcerGain for lines.
    private mutating func selectorSound(_ key: String, intensity: Double, extra: Double = 1, delay: Double = 0,
                                        channel: SoundChannel = .slap, priority: SoundPriority = .impact,
                                        fixedLoudness: Bool = false) -> PlannedSound? {
        guard let (groupKey, group) = pack.resolve(key),
              let drawn = selector.request(for: key, intensity: intensity, masterVolume: options.masterVolume)
        else { return nil }
        let volume = mixVolume(intensity: intensity, groupGain: group.gain, extra: extra, fixedLoudness: fixedLoudness)
        guard volume > 0 else { return nil }
        return PlannedSound(request: SoundRequest(url: drawn.url, volume: volume, rate: drawn.rate),
                            delay: delay, channel: channel, priority: priority, key: groupKey)
    }

    /// Draws an index of the ordered "slap" group inside `window(count)`, avoiding an immediate repeat.
    private mutating func orderedSound(intensity: Double, channel: SoundChannel = .slap, priority: SoundPriority = .impact,
                                       window: (Int) -> Range<Int>) -> PlannedSound? {
        guard let group = pack.manifest.groups[EventKey.slap], !group.files.isEmpty else { return nil }
        let urls = pack.urls(of: group)
        let n = urls.count
        let w = window(n).clamped(to: 0..<n)
        var candidates = w.isEmpty ? [n - 1] : Array(w)
        if candidates.count > 1, let last = lastOrderedIndex { candidates.removeAll { $0 == last } }
        let index = candidates.count == 1 ? candidates[0] : candidates[Int.random(in: 0..<candidates.count, using: &rng)]
        lastOrderedIndex = index
        let jitter = min(max(group.rateJitter ?? 0, 0), SoundPack.maxRateJitter)
        let rate = jitter > 0 ? 1 + Double.random(in: -jitter...jitter, using: &rng) : 1
        let volume = mixVolume(intensity: intensity, groupGain: group.gain)
        guard volume > 0 else { return nil }
        return PlannedSound(request: SoundRequest(url: urls[index], volume: volume, rate: Float(rate)),
                            channel: channel, priority: priority, key: EventKey.slap)
    }

    /// Level `level` of `levels` → its contiguous slice of `count` ordered clips (never empty).
    static func bucket(level: Int, levels: Int, count: Int) -> Range<Int> {
        let l = max(1, levels)
        let k = min(max(level, 0), l - 1)
        let lo = min(k * count / l, max(count - 1, 0))
        let hi = min(max(lo + 1, (k + 1) * count / l), count)
        return lo..<max(hi, lo + 1)
    }

    // MARK: - Volume

    /// (dynamic ? Loudness : 1) × group gain × packGain × master × extra, clamped to 0...1. The product order
    /// matches SoundSelector, so packGain 1 / extra 1 gives bit-identical volumes. `fixedLoudness`: no Loudness
    /// curve (announcer lines).
    private func mixVolume(intensity: Double, groupGain: Double?, extra: Double = 1, fixedLoudness: Bool = false) -> Float {
        let loudness = options.dynamicVolume && !fixedLoudness ? Loudness.volume(intensity: intensity) : 1
        let v = loudness * (groupGain ?? 1) * options.packGain * options.masterVolume * extra
        return Float(v.isNaN ? 0 : min(max(v, 0), 1))
    }

    // MARK: - Helpers

    private static let orderedSeedSalt: UInt64 = 0x5EED_0FD0_E2ED_A7A0

    private static func unit(_ x: Double) -> Double { x.isNaN ? 0 : min(max(x, 0), 1) }

    private static func compact(_ sound: PlannedSound?) -> [PlannedSound] { sound.map { [$0] } ?? [] }
}

extension PlayMode {
    /// The groups that let a pack play .combo (any of them, prefix fallbacks included).
    public static let comboHitKeys = [EventKey.comboHitLight, EventKey.comboHitMedium, EventKey.comboHitHeavy]

    /// The mode a pack actually plays when `self` is requested (SlapPlanner.resolvedPlayMode): .random,
    /// .forceOrdered and .escalation need a non-empty "slap" group, .combo a combo.hit* group; otherwise .tiered.
    public func resolved(hasSlapGroup: Bool, hasComboHits: Bool) -> PlayMode {
        switch self {
        case .tiered: .tiered
        case .random, .forceOrdered, .escalation: hasSlapGroup ? self : .tiered
        case .combo: hasComboHits ? .combo : .tiered
        }
    }

    /// The same from a pack's non-empty group keys (PackSummary.keys, SoundPack.keys), with SoundPack.resolve's
    /// prefix fallbacks — what the pickers show without loading the pack.
    public func resolved(forKeys keys: [String]) -> PlayMode {
        let present = Set(keys)
        func has(_ key: String) -> Bool { SoundPack.fallbackChain(key).contains(where: present.contains) }
        return resolved(hasSlapGroup: has(EventKey.slap), hasComboHits: Self.comboHitKeys.contains(where: has))
    }
}
