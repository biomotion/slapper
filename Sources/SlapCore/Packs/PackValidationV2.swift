// PackValidationV2.swift — v2 rules on top of SoundPack's v1 validation (called at the end of
// SoundPack.init(directory:manifest:)), plus the v2 accessors the play modes and pickers use.
import Foundation

extension SoundPack {
    /// Largest number of announcer tiers a combo pack may define.
    public static let maxComboTiers = 16
    public static let comboChainWindowRange = 0.2...10.0
    public static let comboAnnouncerDelayRange = 0.0...2.0
    public static let comboAnnouncerGainRange = 0.0...2.0

    /// v2 checks (throws SoundPackError.manifestInvalid with a JSON path):
    ///   - combo.tierThresholds strictly increasing, first ≥ 2, ≤ 16 tiers; chainWindow 0.2...10;
    ///     announcerDelay 0...2; announcerGain 0...2; heavyFromTier/koMinTier within 1...tierCount
    ///   - escalation.halfLife > 0, resetAfter ≥ halfLife, levels ≥ 1, scale > 0
    ///   - playMode .escalation/.forceOrdered need a non-empty "slap" group; .combo needs a combo.hit* group
    ///   - a loop group (isLoop) must list at least one file
    ///   - credits (if set) must be a contained relative path (existence not required)
    /// The combo / escalation blocks are checked whenever present; the play-mode rule only applies to an
    /// explicit manifest `playMode` (an inferred mode always has the groups it was inferred from).
    public func validateV2() throws {
        func invalid(_ why: String) -> SoundPackError { .manifestInvalid(why) }

        if let combo = manifest.combo {
            let t = combo.tierThresholds
            guard (1...Self.maxComboTiers).contains(t.count) else {
                throw invalid("combo.tierThresholds must list 1...\(Self.maxComboTiers) tiers (got \(t.count))")
            }
            guard t[0] >= 2 else { throw invalid("combo.tierThresholds[0] must be ≥ 2 (got \(t[0]))") }
            for i in 1..<t.count where t[i] <= t[i - 1] {
                throw invalid("combo.tierThresholds must be strictly increasing (tierThresholds[\(i)] = \(t[i]))")
            }
            guard Self.comboChainWindowRange.contains(combo.chainWindow) else {
                throw invalid("combo.chainWindow must be within 0.2...10 (got \(combo.chainWindow))")
            }
            guard Self.comboAnnouncerDelayRange.contains(combo.announcerDelay) else {
                throw invalid("combo.announcerDelay must be within 0...2 (got \(combo.announcerDelay))")
            }
            guard Self.comboAnnouncerGainRange.contains(combo.announcerGain) else {
                throw invalid("combo.announcerGain must be within 0...2 (got \(combo.announcerGain))")
            }
            let tiers = 1...combo.tierCount
            if let heavy = combo.heavyFromTier, !tiers.contains(heavy) {
                throw invalid("combo.heavyFromTier must be within 1...\(combo.tierCount) (got \(heavy))")
            }
            guard tiers.contains(combo.koMinTier) else {
                throw invalid("combo.koMinTier must be within 1...\(combo.tierCount) (got \(combo.koMinTier))")
            }
        }

        if let esc = manifest.escalation {
            guard esc.halfLife > 0, esc.halfLife.isFinite else {
                throw invalid("escalation.halfLife must be > 0 (got \(esc.halfLife))")
            }
            guard esc.resetAfter >= esc.halfLife, esc.resetAfter.isFinite else {
                throw invalid("escalation.resetAfter must be ≥ halfLife (got \(esc.resetAfter))")
            }
            if let levels = esc.levels, levels < 1 {
                throw invalid("escalation.levels must be ≥ 1 (got \(levels))")
            }
            if let scale = esc.scale, !(scale > 0 && scale.isFinite) {
                throw invalid("escalation.scale must be > 0 (got \(scale))")
            }
        }

        switch manifest.playMode {
        case .escalation?, .forceOrdered?:
            guard hasFiles(EventKey.slap) else {
                throw invalid("playMode \"\(manifest.playMode!.rawValue)\" needs a non-empty \"slap\" group")
            }
        case .combo?:
            guard manifest.groups.contains(where: { Self.isComboHitKey($0.key) && !$0.value.files.isEmpty }) else {
                throw invalid("playMode \"combo\" needs a non-empty combo.hit group")
            }
        case .random?, .tiered?, nil:
            break
        }

        for key in manifest.groups.keys.sorted() where isLoop(key) && manifest.groups[key]!.files.isEmpty {
            throw invalid("groups.\(key) is a loop group and must list at least one file")
        }

        if let credits = manifest.credits, !Self.isContained(credits) {
            throw invalid("credits: \"\(credits)\" must be a relative path inside the pack folder")
        }
    }

    /// manifest.playMode ?? PlayMode.inferred(for: manifest).
    public var effectivePlayMode: PlayMode {
        manifest.playMode ?? PlayMode.inferred(for: manifest)
    }

    /// manifest.formatVersion ?? 1.
    public var formatVersion: Int {
        manifest.formatVersion ?? 1
    }

    /// The group's explicit `loop`, else true for keys starting with PackFormat.loopKeyPrefixes.
    public func isLoop(_ key: String) -> Bool {
        if let explicit = manifest.groups[key]?.loop { return explicit }
        return PackFormat.isLoopKey(key)
    }

    /// Non-empty group keys, sorted.
    public var keys: [String] {
        manifest.groups.filter { !$0.value.files.isEmpty }.keys.sorted()
    }

    /// "combo.hit" or any "combo.hit.*" key.
    public static func isComboHitKey(_ key: String) -> Bool {
        key == "combo.hit" || key.hasPrefix("combo.hit.")
    }

    private func hasFiles(_ key: String) -> Bool {
        !(manifest.groups[key]?.files.isEmpty ?? true)
    }
}

extension PackFormat {
    /// True for keys whose groups are loops unless the group says otherwise ("lid.creak", "alarm.siren1" …).
    /// Referenced by SoundGroup.loop's documentation.
    public static func isLoopKey(_ key: String) -> Bool {
        loopKeyPrefixes.contains { key.hasPrefix($0) }
    }
}
