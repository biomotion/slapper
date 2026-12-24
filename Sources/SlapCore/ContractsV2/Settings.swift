// Settings.swift — v2 contract: the persisted settings schema "settings.v2" (docs/ARCHITECTURE.md §6).
//
// Stored as one JSON document in UserDefaults under SettingsCodecV2.key. Decoding is lenient (SettingsCodecV2:
// the stored JSON is deep-merged over the defaults, so a missing or invalid field keeps its default and never
// resets the rest); therefore every type here can use synthesized Codable. Ranges are enforced by
// `SlapperSettings.sanitized()` (SlapCore/Settings). The lifetime slap counter is NOT part of the settings
// (UserDefaults "slapCount", as in M1), so "Reset All Settings" keeps it unless the user asks otherwise.
//
// Every field has a default so `SlapperSettings()` is a fresh install. Adding fields is allowed (old stored
// documents simply lack them); renaming or removing needs a schemaVersion bump and a migration step.
import Foundation

public struct SlapperSettings: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int = SlapperSettings.currentSchemaVersion
    public var general = GeneralSettings()
    public var slap = SlapModeSettings()
    public var packs = PackPreferences()
    public var usb = USBModeSettings()
    public var lid = LidModeSettings()
    public var lidEffects = LidEffectsSettings()
    public var power = PowerModeSettings()
    public var antiTheft = AntiTheftSettings()
    public var motionCues = MotionCuesSettings()
    public var advanced = AdvancedSettings()

    public init() {}
}

// MARK: - General

public enum MenuBarDisplay: String, Codable, Sendable, CaseIterable {
    /// Hand icon + lifetime slap count ("✋ 400").
    case slapCount
    /// Hand icon + live hinge angle ("✋ 104°"); keeps the lid sensor polling.
    case lidAngle
    case iconOnly
}

/// The onboarding "intent" prompt: which modes the user wants turned on.
public enum OnboardingIntent: String, Codable, Sendable, CaseIterable {
    case slap, antiTheft, both
}

public struct GeneralSettings: Codable, Sendable, Equatable {
    /// 0...1, multiplies every sound except the Anti-Theft siren (arm/disarm cues included).
    public var masterVolume: Double = 0.8
    /// Volume follows force (log curve, quietest hit = 1/8). Off = every slap plays at masterVolume.
    public var dynamicVolume: Bool = true
    public var menuBarDisplay: MenuBarDisplay = .slapCount
    /// Version of the onboarding flow the user finished; 0 = never (show it). Current flow: 1.
    public var onboardingCompletedVersion: Int = 0
    public var onboardingIntent: OnboardingIntent? = nil
    /// Pack IDs whose contentWarning the user has acknowledged.
    public var acknowledgedPackWarnings: [String] = []

    public init() {}
}

// MARK: - Slap mode

public enum DetectorEngine: String, Codable, Sendable, CaseIterable {
    /// Amplitude + jerk detector with adaptive noise floor (default; thresholds from MacBook Pro data, not yet calibrated on this Mac).
    case jerk
    /// spank-style vote: HPF → STA/LTA ×3, CUSUM, kurtosis, peak/MAD (SlapMac's "5 algorithms").
    case vote
}

public struct SlapModeSettings: Codable, Sendable, Equatable {
    /// "Slap Mode" (M1 "enabled").
    public var enabled: Bool = true
    /// Slider 0...1, left = most sensitive ("蝴蝶降落"), right = least ("全力一擊"). SensitivityScale maps it to
    /// detector thresholds (shown in g). The M1 presets sit at 0, 0.25, 0.5, 0.75, 1.
    public var sensitivity: Double = 0.25
    /// Seconds between reactions, 0.1...3.0 (SlapMac web demo default 1.0). Hits inside it neither play nor count.
    public var cooldown: Double = 1.0
    public var packID: String = PackFormat.defaultSlapPackID
    /// Nil = the pack's own play mode (manifest playMode, else PlayMode.inferred).
    public var playModeOverride: PlayMode? = nil
    /// Combo announcer lines (combo.tier*, combo.ko).
    public var comboAnnouncer: Bool = true
    /// Combo screen flash. Off by default (photosensitivity); turning it on shows the warning first.
    public var comboFlash: Bool = false
    /// 0...1 user strength for the flash (SlapVisual caps the effective opacity).
    public var comboFlashStrength: Double = 0.6

    public init() {}
}

public struct PackOverride: Codable, Sendable, Equatable {
    /// Extra linear gain for the whole pack (0...2).
    public var gain: Double? = nil
    public var playMode: PlayMode? = nil
    public init() {}
}

public struct PackPreferences: Codable, Sendable, Equatable {
    /// Per-pack user overrides keyed by pack ID.
    public var overrides: [String: PackOverride] = [:]
    /// Packs hidden from pickers (built-ins cannot be deleted, only hidden).
    public var hiddenPackIDs: [String] = []
    public init() {}
}

// MARK: - USB Moaner + per-device rules (user extra)

/// Which devices a rule matches. Every non-nil field must match; specificity = serial 8 + productID 4 +
/// vendorID 2 + productName/category 1 (USBRuleEngine).
public struct USBMatch: Codable, Sendable, Hashable {
    public var vendorID: Int? = nil
    public var productID: Int? = nil
    public var serial: String? = nil
    /// Case-insensitive substring of the product name.
    public var productName: String? = nil
    public var category: USBDeviceCategory? = nil
    public init() {}
}

public struct USBDeviceRule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID = UUID()
    /// Label shown in the rule list (defaults to the product name when learned).
    public var name: String = ""
    public var match = USBMatch()
    public var attach: SoundRef = .packDefault
    public var detach: SoundRef = .packDefault
    /// Linear 0...1 on top of the master volume.
    public var volume: Double = 1.0
    public var enabled: Bool = true
    public init() {}
}

public struct USBModeSettings: Codable, Sendable, Equatable {
    /// "USB Moaner".
    public var enabled: Bool = false
    public var packID: String = "usb"
    /// SlapMac parity ("same voice packs but no slapping required"): USB Moaner plays Slap Mode's pack
    /// (slap.packID) instead of `packID` (SlapperSettings.usbModePackID). Added in phase C, default on; a stored
    /// document without this key keeps an explicitly chosen USB pack (SettingsCodecV2: packID != "usb" → false).
    public var followSlapPack: Bool = true
    /// When the USB pack has no usb.* sounds, use its voice clips ("same voice packs, no slapping required").
    public var useVoiceClips: Bool = true
    /// Devices without a matching rule still play the pack's usb.attach / usb.detach.
    public var playForUnlistedDevices: Bool = true
    /// 「插入時出聲」: attach edges play (rules included). Added in the UX pass, default on; off = attach edges are
    /// noted (plug jolt) and logged `verdict=off`, nothing plays. Anti-Theft's USB trigger is not affected.
    public var playOnAttach: Bool = true
    /// 「拔除時出聲」: the same for detach edges.
    public var playOnDetach: Bool = true
    public var volume: Double = 1.0
    public var rules: [USBDeviceRule] = []
    public init() {}
}

// MARK: - Lid (Lid Creak + separate open/close sounds)

public struct LidModeSettings: Codable, Sendable, Equatable {
    /// "Lid Creak" (also surfaced as "Add a lid creak" on the Lid Effects page).
    public var creakEnabled: Bool = false
    public var creakPackID: String = "creak"
    public var creakVolume: Double = 0.9
    /// User extra: discrete open / close sounds.
    public var openCloseEnabled: Bool = false
    public var openSound: SoundRef = .pack(id: "lid", key: EventKey.lidOpen)
    public var closeSound: SoundRef = .pack(id: "lid", key: EventKey.lidClose)
    public var openCloseVolume: Double = 1.0
    /// Close fires when the angle falls through this (°) while closing (LidOpenCloseDetector).
    public var closeTriggerAngle: Double = 30
    /// Open fires when the angle rises through this (°) after a close.
    public var openTriggerAngle: Double = 20
    /// Duck the creak loop while a discrete open/close sound plays.
    public var duckCreakDuringOpenClose: Bool = true
    public init() {}
}

public enum LidEffectStyle: String, Codable, Sendable, CaseIterable {
    /// No visual effect (with "Add a lid creak" = sound only).
    case none
    /// "A soft, fluid fold."
    case drift
    /// "More depth. More drama."
    case dusk
    /// "A quiet wash of blur."
    case mist
}

public enum LidEffectCustomization: String, Codable, Sendable, CaseIterable {
    case defaults, custom
}

/// Custom-mode multipliers on the style's built-in parameters (1 = the style's default).
public struct LidEffectParams: Codable, Sendable, Equatable {
    public var tilt: Double = 1
    public var blur: Double = 1
    public var shade: Double = 1
    public init() {}
}

public struct LidEffectsSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = false
    public var style: LidEffectStyle = .drift
    public var customization: LidEffectCustomization = .defaults
    public var custom = LidEffectParams()
    /// Hinge angle (°) at which the fold starts; 0 % progress above it, 100 % at the closed angle.
    public var engageAngle: Double = 90
    /// Keep folding in Low Power Mode (off: paused there, with a note; phase C fixes).
    public var runInLowPowerMode: Bool = false
    public init() {}
}

// MARK: - Charger (user extra)

/// Matches a charger by IOPSCopyExternalPowerAdapterDetails fields; every non-nil field must match.
public struct ChargerMatch: Codable, Sendable, Hashable {
    public var minWatts: Int? = nil
    public var maxWatts: Int? = nil
    /// Case-insensitive substring of the adapter name.
    public var nameContains: String? = nil
    public var familyCode: Int? = nil
    public init() {}
}

public struct ChargerRule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID = UUID()
    public var name: String = ""
    public var match = ChargerMatch()
    public var connect: SoundRef = .packDefault
    public var disconnect: SoundRef = .packDefault
    public var volume: Double = 1.0
    public var enabled: Bool = true
    public init() {}
}

public struct PowerModeSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = false
    public var connectSound: SoundRef = .pack(id: "usb", key: EventKey.powerConnect)
    public var disconnectSound: SoundRef = .pack(id: "usb", key: EventKey.powerDisconnect)
    public var volume: Double = 1.0
    public var chargerRules: [ChargerRule] = []
    public init() {}
}

// MARK: - Anti-Theft

public enum AlarmSiren: String, Codable, Sendable, CaseIterable {
    /// alarm.siren1 … alarm.siren3 of the alarm pack.
    case siren1, siren2, siren3
    /// Loop the selected voice pack's most intense clips (SlapMac: "pick your favorite flavor").
    case voicePack
}

public struct AntiTheftSettings: Codable, Sendable, Equatable {
    /// "Anti-Theft Mode" (independent of Slap Mode).
    public var enabled: Bool = false
    /// Arm automatically when the screen locks.
    public var armOnLock: Bool = true
    /// Seconds between lock and armed (so you don't trigger it on yourself). Choices 0/5/10/30/60.
    public var armingDelay: Double = 10
    /// 0...1 motion sensitivity (separate from the slap slider); 1 = most sensitive.
    public var sensitivity: Double = 0.5
    /// 「移動電腦時觸發」: accelerometer motion (moved, lifted, tilted) triggers the alarm. Added in the UX pass,
    /// default on (motion always counted before).
    public var motionTriggers: Bool = true
    public var lidTriggers: Bool = true
    public var powerUnplugTriggers: Bool = false
    public var usbTriggers: Bool = false
    public var siren: AlarmSiren = .siren1
    public var sirenPackID: String = "alarm"
    /// Used when siren == .voicePack.
    public var sirenVoicePackID: String = PackFormat.defaultSlapPackID
    /// Raise and unmute the system output while alarming; always restored (RestoreJournal).
    public var overrideSystemVolume: Bool = true
    /// 「開始／解除警戒時播提示音」: the alarm.armed / alarm.disarmed cues (× the master volume). Added in the UX pass,
    /// default on. The siren is not affected.
    public var playArmCues: Bool = true
    /// Each new trigger while alarming raises the level ("everyone else just makes it louder").
    public var escalateOnTouch: Bool = true
    /// The siren stops (and the alarm re-arms) after this many seconds without a new trigger.
    public var maxAlarmSeconds: Double = 120
    /// Replace the (lock-screen) wallpaper while armed; restored on disarm/quit/next launch.
    public var swapWallpaper: Bool = true
    /// Custom armed wallpaper (absolute path); nil = the generated "ALARM ACTIVE" image.
    public var customWallpaperPath: String? = nil
    /// "Selfie of Shame": front-camera stills when triggered (camera TCC asked when this is switched on).
    public var selfieEnabled: Bool = false
    public var selfieCount: Int = 3
    public var selfieInterval: Double = 1.5
    /// Also copy intruder photos to iCloud Drive/Slapper/Intruders.
    public var copySelfiesToICloud: Bool = false
    /// Experimental "Keep Awake With Lid Closed" while armed (admin approval on an explicit click only).
    public var keepAwakeLidClosed: Bool = false
    public init() {}
}

// MARK: - Vehicle Motion Cues

public enum MotionCueLook: String, Codable, Sendable, CaseIterable {
    /// Glowing warm ball.
    case lava
    /// Cold blue ball with a crystal pattern.
    case ice
    /// Lens with a beam that points along the motion.
    case beacon
    /// Dots that invert what is behind them (needs Screen Recording).
    case simple
}

public enum MotionCueSensitivity: String, Codable, Sendable, CaseIterable {
    case gentle, balanced, responsive

    /// Acceleration → cue velocity multiplier (SlapMac web demo: 1.0 / 1.7 / 3.0).
    public var multiplier: Double {
        switch self {
        case .gentle: 1.0
        case .balanced: 1.7
        case .responsive: 3.0
        }
    }
}

public struct MotionCuesSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = false
    public var look: MotionCueLook = .lava
    /// Dot diameter in points, 6...64.
    public var size: Double = 42
    /// 0...1: how far the dots spread from the edge into the band.
    public var spread: Double = 0.5
    /// 0...1 opacity.
    public var visibility: Double = 0.8
    /// Dots per side, 2...16 (demo: 8 per side).
    public var dotsPerSide: Int = 8
    public var sensitivity: MotionCueSensitivity = .balanced
    public var reverseHorizontal: Bool = false
    public var reverseVertical: Bool = false
    /// Keep showing the cues in Low Power Mode (off: paused there, with a note; phase C fixes).
    public var runInLowPowerMode: Bool = false
    public init() {}
}

// MARK: - Advanced

public struct AdvancedSettings: Codable, Sendable, Equatable {
    /// Accelerometer ReportInterval while Slap Mode runs (µs, 1250 = 800 Hz; detector thresholds assume it).
    public var reportIntervalUS: Int = 1250
    public var detectorEngine: DetectorEngine = .jerk
    /// Reject hits within 80 ms of keyboard/trackpad input unless hard (M1 gate).
    public var typingGuard: Bool = true
    /// Reject hits while the lid is moving (needs the lid sensor running).
    public var lidMotionGuard: Bool = true
    /// Impacts within this many seconds after a USB/charger event are suppressed (plug jolt).
    public var plugImpactSuppression: Double = 1.5
    /// Optional slap delay (s, 0...0.3) so a plug jolt can be recognised before the slap sound plays. 0 = off.
    public var impactLookahead: Double = 0
    /// Arbiter window (s): inside it only the highest-priority discrete sound plays.
    public var arbiterWindow: Double = 1.5
    /// Audio engine idle pause on battery / on AC (s).
    public var audioIdleSuspendOnBattery: Double = 30
    public var audioIdleSuspendOnAC: Double = 300
    public init() {}
}

// MARK: - Migration anchors (data, frozen)

extension SensitivityPreset {
    /// Where an M1 preset sits on the v2 sensitivity slider (SensitivityScale reproduces the preset exactly here).
    public var sliderPosition: Double {
        switch self {
        case .veryHigh: 0
        case .high: 0.25
        case .medium: 0.5
        case .low: 0.75
        case .veryLow: 1
        }
    }
}

// MARK: - Lenient element decoding (data plumbing, frozen)
//
// SettingsCodecV2 deep-merges the stored document over the defaults, but array elements have no default to
// merge over, so the rule types decode every field with decodeIfPresent ?? default. (USBMatch, ChargerMatch,
// PackOverride and LidEffectParams are all-optional or merged by key and need nothing extra.)

extension USBDeviceRule {
    private enum CodingKeys: String, CodingKey { case id, name, match, attach, detach, volume, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? id
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? name
        match = try c.decodeIfPresent(USBMatch.self, forKey: .match) ?? match
        attach = (try? c.decodeIfPresent(SoundRef.self, forKey: .attach)) ?? attach
        detach = (try? c.decodeIfPresent(SoundRef.self, forKey: .detach)) ?? detach
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? volume
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
    }
}

extension ChargerRule {
    private enum CodingKeys: String, CodingKey { case id, name, match, connect, disconnect, volume, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? id
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? name
        match = try c.decodeIfPresent(ChargerMatch.self, forKey: .match) ?? match
        connect = (try? c.decodeIfPresent(SoundRef.self, forKey: .connect)) ?? connect
        disconnect = (try? c.decodeIfPresent(SoundRef.self, forKey: .disconnect)) ?? disconnect
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? volume
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
    }
}
