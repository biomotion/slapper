// PackFormat.swift — v2 contract: pack categories, play modes, escalation/combo configuration and the
// v2 event keys. See docs/ARCHITECTURE.md §7. Implementers may ADD members; changing or removing anything
// here breaks existing packs and settings.
//
// Data plumbing (Codable with per-field defaults) is real code; behaviour lives in SlapCore/Packs and
// SlapCore/Play.
import Foundation

// MARK: - Category and play mode

/// What a pack is for. Pickers filter by it (the slap pack picker shows .voice/.effect/.combo/.custom).
public enum PackCategory: String, Codable, Sendable, CaseIterable {
    /// Voice reactions (man, whiny, scream, gentleman …).
    case voice
    /// Non-voice reactions (metal, fart, cartoon, goat, animals …).
    case effect
    /// Event-only packs (lid, creak, usb): no slap clips.
    case event
    /// Fighting-game combo pack (combo.* keys).
    case combo
    /// Anti-theft sirens (alarm.* keys).
    case alarm
    /// Imported by the user.
    case custom
}

/// How the slap mode chooses a clip for an accepted impact.
///
/// Group order matters for `.forceOrdered` and `.escalation`: `files` are listed mildest → most intense.
public enum PlayMode: String, Codable, Sendable, CaseIterable {
    /// Shuffle bag over the "slap" group (no immediate repeats). Force only changes the volume.
    case random
    /// M1 behaviour: force tier picks "slap.tap" / "slap.slap" / "slap.punch" (each falling back to "slap").
    case tiered
    /// Force picks a position in the ordered "slap" group (± a small random window): light hit → mild clip.
    case forceOrdered
    /// Recent-hit "heat" (half-life 30 s) walks up the ordered "slap" group; it cools down when you stop.
    case escalation
    /// Fighting-game combo: hit sounds (combo.hit.*), announcer tiers (combo.tier1…8), K.O. (combo.ko),
    /// screen flash. Falls back to .tiered on packs without combo.* groups.
    case combo
}

extension PlayMode {
    /// The play mode used when neither the manifest nor the user override names one:
    /// any "combo." group → .combo; any of "slap.tap"/"slap.slap"/"slap.punch" → .tiered; otherwise .random.
    public static func inferred(for manifest: SoundPackManifest) -> PlayMode {
        let keys = manifest.groups.filter { !$0.value.files.isEmpty }.keys
        if keys.contains(where: { $0.hasPrefix("combo.") }) { return .combo }
        if keys.contains(where: { $0 == EventKey.slap(.tap) || $0 == EventKey.slap(.slap) || $0 == EventKey.slap(.punch) }) {
            return .tiered
        }
        return .random
    }
}

// MARK: - Escalation

/// spank-style escalation (docs/ARCHITECTURE.md §7.3). Each accepted hit: score = score·0.5^(Δt/halfLife) + 1,
/// reset to 1 after `resetAfter` seconds without hits. index = min(⌊N·(1 − e^(−(score−1)/scale))⌋, N−1) with
/// scale = (ssMax − 1)/ln(N+1), ssMax = 1/(1 − 0.5^(cooldown/halfLife)) unless `scale` is given.
public struct EscalationConfig: Codable, Sendable, Equatable {
    /// Seconds for the heat score to halve (spank: 30).
    public var halfLife: Double = 30
    /// Seconds without hits after which the heat starts from scratch (5 min).
    public var resetAfter: Double = 300
    /// Number of escalation levels; nil = one level per clip. With fewer levels than clips the ordered list is
    /// split into `levels` contiguous buckets and a clip is drawn at random inside the bucket.
    public var levels: Int? = nil
    /// Explicit scale; nil = derived from the cooldown so the last level needs sustained max-rate slapping.
    public var scale: Double? = nil

    public init() {}

    private enum CodingKeys: String, CodingKey { case halfLife, resetAfter, levels, scale }

    /// Missing keys keep their defaults (so `"escalation": {}` is valid).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = EscalationConfig()
        halfLife = try c.decodeIfPresent(Double.self, forKey: .halfLife) ?? d.halfLife
        resetAfter = try c.decodeIfPresent(Double.self, forKey: .resetAfter) ?? d.resetAfter
        levels = try c.decodeIfPresent(Int.self, forKey: .levels)
        scale = try c.decodeIfPresent(Double.self, forKey: .scale)
    }
}

// MARK: - Combo

/// When the combo pack's "K.O." callout plays.
public enum ComboKO: String, Codable, Sendable, CaseIterable {
    /// Never.
    case none
    /// When a chain ends (no hit for `chainWindow`) after it reached `koMinTier`. Default.
    case chainEnd
    /// On the hit that first exceeds the last tier threshold (the chain then restarts).
    case maxTier
}

/// Fighting-game combo configuration (docs/ARCHITECTURE.md §7.4).
///
/// count = hits whose spacing is ≤ chainWindow (a longer gap starts a new chain at 1). The announcer line
/// combo.tier<k> plays (after `announcerDelay`) on the hit where count reaches tierThresholds[k-1]. Each hit
/// plays combo.hit.light/medium/heavy by force tier; from `heavyFromTier` on, every hit is heavy.
public struct ComboConfig: Codable, Sendable, Equatable {
    /// Max seconds between hits that still continue the chain (iOS SlapMac Go: 2 s).
    public var chainWindow: Double = 2.0
    /// Hit counts that unlock tier 1…n (strictly increasing, first ≥ 2). Default: tier k at k+1 hits, 8 tiers.
    public var tierThresholds: [Int] = [2, 3, 4, 5, 6, 7, 8, 9]
    /// From this tier on every hit uses combo.hit.heavy ("heavy punches at max combo"). Nil = never forced.
    public var heavyFromTier: Int? = 8
    public var ko: ComboKO = .chainEnd
    /// Minimum tier reached before a chain end plays combo.ko (ko == .chainEnd).
    public var koMinTier: Int = 8
    /// Seconds between the hit sound and the announcer line (SlapMac demo: 200 ms).
    public var announcerDelay: Double = 0.2
    /// Announcer volume relative to the hit volume (default ≈ 0.7).
    public var announcerGain: Double = 0.7
    /// The pack wants the screen flash (the user setting and the photosensitivity rules still apply).
    public var flash: Bool = true

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case chainWindow, tierThresholds, heavyFromTier, ko, koMinTier, announcerDelay, announcerGain, flash
    }

    /// Missing keys keep their defaults. `"heavyFromTier": null` disables forced heavy hits.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ComboConfig()
        chainWindow = try c.decodeIfPresent(Double.self, forKey: .chainWindow) ?? d.chainWindow
        tierThresholds = try c.decodeIfPresent([Int].self, forKey: .tierThresholds) ?? d.tierThresholds
        heavyFromTier = try c.contains(.heavyFromTier) ? c.decodeIfPresent(Int.self, forKey: .heavyFromTier) : d.heavyFromTier
        ko = try c.decodeIfPresent(ComboKO.self, forKey: .ko) ?? d.ko
        koMinTier = try c.decodeIfPresent(Int.self, forKey: .koMinTier) ?? d.koMinTier
        announcerDelay = try c.decodeIfPresent(Double.self, forKey: .announcerDelay) ?? d.announcerDelay
        announcerGain = try c.decodeIfPresent(Double.self, forKey: .announcerGain) ?? d.announcerGain
        flash = try c.decodeIfPresent(Bool.self, forKey: .flash) ?? d.flash
    }

    /// Number of announcer tiers (combo.tier1 … combo.tier<n>).
    public var tierCount: Int { tierThresholds.count }
}

// MARK: - v2 event keys

/// v2 keys used by the built-in packs (Resources/Packs). Lookups still fall back along the prefix
/// chain ("combo.hit.heavy" → "combo.hit" → "combo"), and non-slap modes may fall back to voice clips
/// (`SoundResolver.fallbackKeys`).
extension EventKey {
    public static let comboHitLight = "combo.hit.light"
    public static let comboHitMedium = "combo.hit.medium"
    public static let comboHitHeavy = "combo.hit.heavy"
    /// combo.hit.light / .medium / .heavy for the M1 force tiers tap / slap / punch.
    public static func comboHit(_ tier: ImpactTier) -> String {
        switch tier {
        case .tap: comboHitLight
        case .slap: comboHitMedium
        case .punch: comboHitHeavy
        }
    }
    /// Announcer line for tier `n` (1-based): "combo.tier1" … "combo.tier8".
    public static func comboTier(_ n: Int) -> String { "combo.tier\(n)" }
    public static let comboKO = "combo.ko"

    /// Seamless creak loop (Lid Creak).
    public static let lidCreak = "lid.creak"

    public static let powerConnect = "power.connect"
    public static let powerDisconnect = "power.disconnect"

    /// Siren loop `n` (1…3): "alarm.siren1" … "alarm.siren3".
    public static func alarmSiren(_ n: Int) -> String { "alarm.siren\(n)" }
    public static let alarmArmed = "alarm.armed"
    public static let alarmDisarmed = "alarm.disarmed"
}

// MARK: - Constants

public enum PackFormat {
    /// The format version this build writes into imported manifests.
    public static let currentVersion = 2
    /// Audio file extensions accepted in packs and by the importer (AVAudioFile-readable on macOS 27;
    /// Opus must be in CAF or Ogg, not MP4 — probe-kit/toolchain/audio).
    public static let audioExtensions: Set<String> = ["caf", "wav", "aif", "aiff", "m4a", "mp3", "flac", "ogg", "opus"]
    /// Group keys whose files are seamless loops unless the group says `"loop": false`.
    public static let loopKeyPrefixes: [String] = ["lid.creak", "alarm.siren"]
    /// Built-in event packs searched (in this order) when the selected pack lacks an event key.
    public static let eventPackFallback: [String] = ["usb", "lid", "creak", "combo", "alarm"]
    /// The slap pack used by fresh installs and by v1 users whose pack was the removed TTS "default" pack.
    public static let defaultSlapPackID = "whiny"
}
