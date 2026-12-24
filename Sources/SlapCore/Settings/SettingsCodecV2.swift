// SettingsCodecV2.swift — persistence, sanitising and v1 → v2 migration of SlapperSettings.
// See docs/ARCHITECTURE.md §6. The JSON-tree merge and the
// leaf-by-leaf fallback live in SettingsTreeDecoder.swift, the ranges in SettingsLimits.swift.
import Foundation

/// JSON persistence of SlapperSettings in UserDefaults under `key`.
public enum SettingsCodecV2 {
    /// UserDefaults key of the v2 document. The v1 document ("settings.v1") is never modified or deleted,
    /// so an older build still finds its own settings.
    public static let key = "settings.v2"
    /// The M1 key, read once for migration.
    public static let legacyKey = "settings.v1"

    /// Sorted-keys JSON of `settings` (sanitised first). Nil only if encoding fails (non-finite numbers are
    /// sanitised away, so in practice never).
    public static func encode(_ settings: SlapperSettings) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(settings.sanitized())
    }

    /// Lenient decode. Algorithm: parse `data` as a JSON object; deep-merge it over the JSON of
    /// `SlapperSettings()` (objects merge key by key, unknown keys are dropped, arrays replace the default);
    /// decode. If that fails, retry leaf by leaf, keeping the default for every leaf that does not decode, and
    /// drop invalid array elements individually. Finally `sanitized()`. Nil/garbage → `SlapperSettings()`.
    ///
    /// SoundRef values are single leaves (never merged key by key), so a stored `.none` or `.pack(id, nil)`
    /// cannot pick up the default's case or key. A document from a newer build decodes into this build's
    /// schema (`schemaVersion` = current).
    public static func decode(_ data: Data?) -> SlapperSettings {
        guard let data, !data.isEmpty else { return SlapperSettings() }
        // Fast path: a complete document written by this build.
        if let settings = try? JSONDecoder().decode(SlapperSettings.self, from: data) {
            return settings.sanitized()
        }
        guard let stored = Tree.object(from: data), let defaults = Tree.object(encoding: SlapperSettings())
        else { return SlapperSettings() }
        let lenient = Tree(defaults: defaults, isAtomic: isSoundRef)
        var settings = lenient.decode(stored) ?? SlapperSettings()
        applyAddedFieldDefaults(stored: stored, to: &settings)
        return settings.sanitized()
    }

    /// Fields added after a document was written take a value that keeps its behaviour, where the plain default
    /// would not: usb.followSlapPack (phase C) is true by default, but a document without it whose usb.packID was
    /// changed from the built-in "usb" pack keeps playing that pack (false).
    static func applyAddedFieldDefaults(stored: [String: Any], to settings: inout SlapperSettings) {
        if let usb = stored["usb"] as? [String: Any], usb["followSlapPack"] == nil {
            let packID = (usb["packID"] as? String) ?? USBModeSettings().packID
            settings.usb.followSlapPack = packID == USBModeSettings().packID
        }
    }

    /// Startup entry point: v2 document if present; else migrate the v1 document (already decoded by the app's
    /// M1 SettingsCodec) — `v1` nil means a fresh install. Returns the settings and whether they came from
    /// a migration (the caller then persists them under `key`).
    ///
    /// A v2 document that is not a JSON object at all (corrupt) counts as absent, so a v1 user is migrated
    /// rather than reset; without a v1 document it decodes to a fresh install.
    public static func load(v2Data: Data?, v1: AppSettings?) -> (settings: SlapperSettings, migrated: Bool) {
        if let v2Data, Tree.object(from: v2Data) != nil || v1 == nil {
            return (decode(v2Data), false)
        }
        if let v1 { return (SettingsMigration.migrate(v1), true) }
        return (SlapperSettings(), false)
    }

    /// What the app does with its stored documents at launch (SlapperModel.init).
    public struct LaunchState: Sendable, Equatable {
        public var settings: SlapperSettings
        /// The settings came from a migration ("settings.v1", or M1's defaults: see `fromM1Defaults`).
        public var migrated: Bool
        /// No "settings.v1" and no "settings.v2" document but M1's lifetime counter: an M1 install that never
        /// changed a setting, migrated from AppSettings().
        public var fromM1Defaults: Bool
        /// Write `settings` under `key` now: after a migration, and on a fresh install.
        public var persist: Bool

        public init(settings: SlapperSettings, migrated: Bool, fromM1Defaults: Bool, persist: Bool) {
            self.settings = settings; self.migrated = migrated; self.fromM1Defaults = fromM1Defaults
            self.persist = persist
        }
    }

    /// Launch decision on top of `load`. `hasLegacyCounter` = the lifetime counter ("slapCount") exists.
    ///
    /// - v2 document present: decoded (or `load`'s v1 rule for a corrupt one); written only after a migration.
    /// - No v2 document, v1 document: migrated, written.
    /// - Neither, but the counter: an M1 install that never changed a setting (M1 wrote no "settings.v1"
    ///   then): migrated from AppSettings() (M1 behaviour such as cooldown 0.75 s kept, onboarding done), written.
    /// - Nothing: a fresh install. The defaults are written at once, so the counter this install writes on its
    ///   first slap can never make a later launch mistake it for an M1 install (no welcome flow, M1 values).
    public static func launch(v2Data: Data?, v1: AppSettings?, hasLegacyCounter: Bool) -> LaunchState {
        if v2Data == nil, v1 == nil, hasLegacyCounter {
            return LaunchState(settings: SettingsMigration.migrate(AppSettings()), migrated: true,
                               fromM1Defaults: true, persist: true)
        }
        let loaded = load(v2Data: v2Data, v1: v1)
        return LaunchState(settings: loaded.settings, migrated: loaded.migrated, fromM1Defaults: false,
                           persist: loaded.migrated || v2Data == nil)
    }

    private typealias Tree = SettingsTreeDecoder<SlapperSettings>

    /// Default sub-objects that are SoundRef values (encoded as {"case": {…}}) are replaced, not merged.
    private static func isSoundRef(_ object: [String: Any]) -> Bool {
        object.count == 1 && SettingsTreeDecoder<SoundRef>.value(of: object) != nil
    }
}

/// v1 (AppSettings, "settings.v1") → v2.
public enum SettingsMigration {
    /// The removed text-to-speech pack of M1. A v1 packID equal to it becomes PackFormat.defaultSlapPackID.
    public static let legacyTTSPackID = "default"

    /// Field mapping (lossless where a v2 field exists):
    ///   enabled → slap.enabled;  sensitivity preset → slap.sensitivity = preset.sliderPosition;
    ///   masterVolume → general.masterVolume;  cooldown → slap.cooldown (clamped to 0.1...3.0);
    ///   packID → slap.packID ("default" → PackFormat.defaultSlapPackID);  reportIntervalUS → advanced.
    /// A migrated user has used the app already: general.onboardingCompletedVersion = 1 and
    /// onboardingIntent = .slap (the new modes stay off until switched on).
    ///
    /// The result is sanitised (an out-of-range or non-finite v1 value takes the v2 range/default, an invalid
    /// v1 pack ID becomes PackFormat.defaultSlapPackID).
    public static func migrate(_ v1: AppSettings) -> SlapperSettings {
        var s = SlapperSettings()
        s.slap.enabled = v1.enabled
        s.slap.sensitivity = v1.sensitivity.sliderPosition
        s.general.masterVolume = v1.masterVolume
        s.slap.cooldown = v1.cooldown
        s.slap.packID = v1.packID == legacyTTSPackID ? PackFormat.defaultSlapPackID : v1.packID
        s.advanced.reportIntervalUS = v1.reportIntervalUS
        s.general.onboardingCompletedVersion = 1
        s.general.onboardingIntent = .slap
        return s.sanitized()
    }
}

extension SlapperSettings {
    /// Clamps every numeric field into its documented range (non-finite → default), fixes invalid pack IDs
    /// (PackLibrary.isValidPackID → the field's default) and drops duplicate rule IDs. Idempotent.
    ///
    /// Ranges: masterVolume 0...1; slap.sensitivity 0...1; slap.cooldown 0.1...3; comboFlashStrength 0...1;
    /// every rule/mode volume 0...1; pack gain 0...2; lid angles 5...90 with openTriggerAngle < closeTriggerAngle;
    /// lidEffects.engageAngle 30...130; antiTheft.armingDelay 0...300, sensitivity 0...1, maxAlarmSeconds 10...600,
    /// selfieCount 1...10, selfieInterval 0.5...10; motionCues size 6...64, spread/visibility 0...1,
    /// dotsPerSide 2...16; advanced.reportIntervalUS 1250...20000, plugImpactSuppression 0...5,
    /// impactLookahead 0...0.3, arbiterWindow 0.25...5, audio idle suspends 5...3600.
    ///
    /// Also (SettingsLimits): lidEffects.custom tilt/blur/shade 0...2; onboardingCompletedVersion ≥ 0;
    /// schemaVersion = current. An open trigger not below the close trigger moves to max(5°, close − 10°); a
    /// close trigger at 5° then moves to 15°. Pack-ID lists (hiddenPackIDs, acknowledgedPackWarnings) drop
    /// invalid and repeated IDs; overrides with an invalid pack ID are dropped;
    /// a non-finite override gain becomes nil. A SoundRef naming an invalid pack ID or pack file (absolute,
    /// empty or "."/".." components) becomes the slot's default (rules: .packDefault).
    public func sanitized() -> SlapperSettings {
        typealias L = SettingsLimits
        let d = SlapperSettings()
        var s = self
        s.schemaVersion = SlapperSettings.currentSchemaVersion

        // General
        s.general.masterVolume = L.clamp(s.general.masterVolume, L.unit, fallback: d.general.masterVolume)
        s.general.onboardingCompletedVersion = max(0, s.general.onboardingCompletedVersion)
        s.general.acknowledgedPackWarnings = L.uniquePackIDs(s.general.acknowledgedPackWarnings)

        // Slap
        s.slap.sensitivity = L.clamp(s.slap.sensitivity, L.unit, fallback: d.slap.sensitivity)
        s.slap.cooldown = L.clamp(s.slap.cooldown, L.cooldown, fallback: d.slap.cooldown)
        if !L.isValidPackID(s.slap.packID) { s.slap.packID = d.slap.packID }
        s.slap.comboFlashStrength = L.clamp(s.slap.comboFlashStrength, L.unit, fallback: d.slap.comboFlashStrength)

        // Packs
        var overrides: [String: PackOverride] = [:]
        for (id, override) in s.packs.overrides where L.isValidPackID(id) {
            var o = override
            // A non-finite gain becomes "no override" (nil, the field's default).
            if let gain = o.gain {
                o.gain = gain.isFinite ? min(max(gain, L.packGain.lowerBound), L.packGain.upperBound) : nil
            }
            overrides[id] = o
        }
        s.packs.overrides = overrides
        s.packs.hiddenPackIDs = L.uniquePackIDs(s.packs.hiddenPackIDs)

        // USB
        if !L.isValidPackID(s.usb.packID) { s.usb.packID = d.usb.packID }
        s.usb.volume = L.clamp(s.usb.volume, L.unit, fallback: d.usb.volume)
        let ruleDefault = USBDeviceRule()
        s.usb.rules = L.uniqueByID(s.usb.rules).map { rule in
            var r = rule
            r.volume = L.clamp(r.volume, L.unit, fallback: ruleDefault.volume)
            r.attach = L.soundRef(r.attach, fallback: ruleDefault.attach)
            r.detach = L.soundRef(r.detach, fallback: ruleDefault.detach)
            return r
        }

        // Lid
        if !L.isValidPackID(s.lid.creakPackID) { s.lid.creakPackID = d.lid.creakPackID }
        s.lid.creakVolume = L.clamp(s.lid.creakVolume, L.unit, fallback: d.lid.creakVolume)
        s.lid.openSound = L.soundRef(s.lid.openSound, fallback: d.lid.openSound)
        s.lid.closeSound = L.soundRef(s.lid.closeSound, fallback: d.lid.closeSound)
        s.lid.openCloseVolume = L.clamp(s.lid.openCloseVolume, L.unit, fallback: d.lid.openCloseVolume)
        var close = L.clamp(s.lid.closeTriggerAngle, L.lidTriggerAngle, fallback: d.lid.closeTriggerAngle)
        var open = L.clamp(s.lid.openTriggerAngle, L.lidTriggerAngle, fallback: d.lid.openTriggerAngle)
        if open >= close {
            open = max(L.lidTriggerAngle.lowerBound, close - L.lidTriggerGap)
            if open >= close { close = open + L.lidTriggerGap }
        }
        s.lid.closeTriggerAngle = close
        s.lid.openTriggerAngle = open

        // Lid Effects
        let custom = d.lidEffects.custom
        s.lidEffects.custom.tilt = L.clamp(s.lidEffects.custom.tilt, L.lidEffectsMultiplier, fallback: custom.tilt)
        s.lidEffects.custom.blur = L.clamp(s.lidEffects.custom.blur, L.lidEffectsMultiplier, fallback: custom.blur)
        s.lidEffects.custom.shade = L.clamp(s.lidEffects.custom.shade, L.lidEffectsMultiplier, fallback: custom.shade)
        s.lidEffects.engageAngle = L.clamp(s.lidEffects.engageAngle, L.lidEffectsEngageAngle,
                                           fallback: d.lidEffects.engageAngle)

        // Power
        s.power.connectSound = L.soundRef(s.power.connectSound, fallback: d.power.connectSound)
        s.power.disconnectSound = L.soundRef(s.power.disconnectSound, fallback: d.power.disconnectSound)
        s.power.volume = L.clamp(s.power.volume, L.unit, fallback: d.power.volume)
        let chargerDefault = ChargerRule()
        s.power.chargerRules = L.uniqueByID(s.power.chargerRules).map { rule in
            var r = rule
            r.volume = L.clamp(r.volume, L.unit, fallback: chargerDefault.volume)
            r.connect = L.soundRef(r.connect, fallback: chargerDefault.connect)
            r.disconnect = L.soundRef(r.disconnect, fallback: chargerDefault.disconnect)
            return r
        }

        // Anti-Theft
        let alarm = d.antiTheft
        s.antiTheft.armingDelay = L.clamp(s.antiTheft.armingDelay, L.armingDelay, fallback: alarm.armingDelay)
        s.antiTheft.sensitivity = L.clamp(s.antiTheft.sensitivity, L.unit, fallback: alarm.sensitivity)
        if !L.isValidPackID(s.antiTheft.sirenPackID) { s.antiTheft.sirenPackID = alarm.sirenPackID }
        if !L.isValidPackID(s.antiTheft.sirenVoicePackID) { s.antiTheft.sirenVoicePackID = alarm.sirenVoicePackID }
        s.antiTheft.maxAlarmSeconds = L.clamp(s.antiTheft.maxAlarmSeconds, L.maxAlarmSeconds, fallback: alarm.maxAlarmSeconds)
        s.antiTheft.selfieCount = L.clamp(s.antiTheft.selfieCount, L.selfieCount)
        s.antiTheft.selfieInterval = L.clamp(s.antiTheft.selfieInterval, L.selfieInterval, fallback: alarm.selfieInterval)

        // Motion Cues
        s.motionCues.size = L.clamp(s.motionCues.size, L.motionCueSize, fallback: d.motionCues.size)
        s.motionCues.spread = L.clamp(s.motionCues.spread, L.unit, fallback: d.motionCues.spread)
        s.motionCues.visibility = L.clamp(s.motionCues.visibility, L.unit, fallback: d.motionCues.visibility)
        s.motionCues.dotsPerSide = L.clamp(s.motionCues.dotsPerSide, L.motionCueDotsPerSide)

        // Advanced
        let adv = d.advanced
        s.advanced.reportIntervalUS = L.clamp(s.advanced.reportIntervalUS, L.reportIntervalUS)
        s.advanced.plugImpactSuppression = L.clamp(s.advanced.plugImpactSuppression, L.plugImpactSuppression,
                                                   fallback: adv.plugImpactSuppression)
        s.advanced.impactLookahead = L.clamp(s.advanced.impactLookahead, L.impactLookahead, fallback: adv.impactLookahead)
        s.advanced.arbiterWindow = L.clamp(s.advanced.arbiterWindow, L.arbiterWindow, fallback: adv.arbiterWindow)
        s.advanced.audioIdleSuspendOnBattery = L.clamp(s.advanced.audioIdleSuspendOnBattery, L.audioIdleSuspend,
                                                       fallback: adv.audioIdleSuspendOnBattery)
        s.advanced.audioIdleSuspendOnAC = L.clamp(s.advanced.audioIdleSuspendOnAC, L.audioIdleSuspend,
                                                  fallback: adv.audioIdleSuspendOnAC)
        return s
    }

    /// Settings after "Reset All Settings": defaults, but keeping the onboarding state (so the welcome flow
    /// does not reappear) and nothing else.
    ///
    /// Onboarding state = general.onboardingCompletedVersion and general.onboardingIntent. Acknowledged pack
    /// warnings are reset (shown again). The lifetime slap counter is not part of the settings.
    public func resetAll() -> SlapperSettings {
        var s = SlapperSettings()
        s.general.onboardingCompletedVersion = general.onboardingCompletedVersion
        s.general.onboardingIntent = general.onboardingIntent
        return s.sanitized()
    }
}
