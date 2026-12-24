// Contracts.swift — the integration boundary shared by SlapCore, SlapHardware, SlapAudio and the app.
// Implementers may ADD members and files, but must not change or remove the declarations below.
import Foundation

// MARK: - Clock

/// Monotonic seconds on the mach_absolute_time clock — the same clock as IOHID report timestamps.
public enum MonotonicClock {
    public static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    public static func seconds(fromTicks ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
    public static func now() -> Double { seconds(fromTicks: mach_absolute_time()) }
}

// MARK: - Sensor samples and impacts

/// One accelerometer sample in g. `t` is MonotonicClock seconds of the kernel report timestamp.
/// `seq` is the SPU sequence counter (bytes 0-1); it counts 800 Hz base ticks, not reports.
public struct IMUSample: Sendable, Equatable {
    public var t: Double
    public var x: Double
    public var y: Double
    public var z: Double
    public var seq: UInt16

    public init(t: Double, x: Double, y: Double, z: Double, seq: UInt16 = 0) {
        self.t = t; self.x = x; self.y = y; self.z = z; self.seq = seq
    }
}

public enum ImpactTier: String, Sendable, Codable, CaseIterable {
    case tap, slap, punch
}

/// A detected hit, emitted once the peak-hold window after the trigger has closed.
public struct ImpactEvent: Sendable, Equatable {
    /// Trigger time (MonotonicClock seconds, same clock as IMUSample.t).
    public var time: Double
    /// Peak gravity-removed |a| inside the peak-hold window, in g.
    public var peakG: Double
    /// Peak jerk Σ|Δa|/dt inside the peak-hold window, in g/s.
    public var peakJerk: Double
    public var tier: ImpactTier
    /// 0...1: where peakG sits between the trigger threshold and DetectorConfig.intensityCeiling.
    public var intensity: Double

    public init(time: Double, peakG: Double, peakJerk: Double, tier: ImpactTier, intensity: Double) {
        self.time = time; self.peakG = peakG; self.peakJerk = peakJerk; self.tier = tier; self.intensity = intensity
    }
}

// MARK: - Detector configuration

public enum SensitivityPreset: String, Sendable, Codable, CaseIterable {
    case veryHigh, high, medium, low, veryLow
}

/// Thresholds assume ≈800 Hz input (jerk in g/s depends on the sample rate).
/// Preset numbers start from MacSlapApp's M5 MacBook Pro captures and must be re-tuned on this Air.
public struct DetectorConfig: Sendable, Equatable, Codable {
    public var ampThreshold: Double        // g: minimum gravity-removed |a| (together with jerk)
    public var jerkThreshold: Double       // g/s
    public var hardThreshold: Double       // g: triggers on amplitude alone
    public var noiseK: Double = 7          // adaptive threshold = max(ampThreshold, floor + noiseK·dev)
    public var gravityTau: Double = 0.5    // s, EMA gravity estimate (frozen during impacts)
    public var noiseTau: Double = 1.25     // s, adaptive noise floor time constant
    public var peakHold: Double = 0.05     // s, window after trigger to find the peak
    public var refractory: Double = 0.14   // s, ignore triggers after an event (chassis ringing)
    public var warmup: Double = 0.3        // s, no triggers after start/reset
    public var tapMax: Double = 0.5        // g: peak below → .tap
    public var slapMax: Double = 1.5       // g: peak below → .slap, otherwise .punch
    public var intensityCeiling: Double = 1.8

    public init(ampThreshold: Double, jerkThreshold: Double, hardThreshold: Double) {
        self.ampThreshold = ampThreshold; self.jerkThreshold = jerkThreshold; self.hardThreshold = hardThreshold
    }

    public static func preset(_ p: SensitivityPreset) -> DetectorConfig {
        switch p {
        case .veryHigh: DetectorConfig(ampThreshold: 0.15, jerkThreshold: 14, hardThreshold: 0.45)
        case .high:     DetectorConfig(ampThreshold: 0.25, jerkThreshold: 20, hardThreshold: 0.60)
        case .medium:   DetectorConfig(ampThreshold: 0.40, jerkThreshold: 30, hardThreshold: 0.90)
        case .low:      DetectorConfig(ampThreshold: 0.70, jerkThreshold: 50, hardThreshold: 1.50)
        case .veryLow:  DetectorConfig(ampThreshold: 1.10, jerkThreshold: 90, hardThreshold: 2.20)
        }
    }
}

// MARK: - Gating context

/// Facts about the rest of the system at the moment an impact is evaluated.
public struct DetectorContext: Sendable, Equatable {
    /// Seconds since the last keyboard/trackpad HID input (IOHIDSystem HIDIdleTime); nil if unknown.
    public var secondsSinceHIDInput: Double?
    /// True while our own sound is playing (plus a tail) — speaker vibration reaches the IMU.
    public var ownPlaybackActive: Bool
    /// v2 (phase B): true while the lid hinge is moving (LidMotionEstimator.isMoving). Opening or closing the lid
    /// shakes the chassis; such hits are accepted only if peakG ≥ GateConfig.lidOverrideG. Always false in M1.
    public var lidMoving: Bool = false

    public init(secondsSinceHIDInput: Double? = nil, ownPlaybackActive: Bool = false) {
        self.secondsSinceHIDInput = secondsSinceHIDInput; self.ownPlaybackActive = ownPlaybackActive
    }
}

public enum GateDecision: Sendable, Equatable {
    case accept
    case reject(String)
}

// MARK: - Sounds

/// Event keys used by sound packs. Lookup falls back from the specific key to its prefix
/// ("slap.punch" → "slap"), so a pack may provide only "slap".
public enum EventKey {
    public static let slap = "slap"
    public static func slap(_ tier: ImpactTier) -> String { "slap.\(tier.rawValue)" }
    public static let lidOpen = "lid.open"
    public static let lidClose = "lid.close"
    public static let usbAttach = "usb.attach"
    public static let usbDetach = "usb.detach"
}

/// manifest.json inside a sound-pack folder. File names are relative to the folder.
///
/// Pack format v2 (docs/ARCHITECTURE.md §7) only ADDS optional members, so every v1 manifest is a valid v2
/// manifest and a v2 manifest still loads in a v1 build (JSONDecoder ignores unknown keys). Absent v2 fields
/// mean "use the defaults": see `PlayMode.inferred(for:)`, `EscalationConfig()` and `ComboConfig()`.
public struct SoundPackManifest: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var groups: [String: SoundGroup]

    // MARK: v2 (all optional)

    /// 2 for packs that use v2 fields on purpose; nil (absent) = 1. Informational: decoding never depends on it.
    public var formatVersion: Int? = nil
    /// One sentence shown under the pack name in pickers.
    public var description: String? = nil
    /// SF Symbol name or a single emoji shown next to the name.
    public var symbol: String? = nil
    public var category: PackCategory? = nil
    /// How slap clips are chosen. Nil = `PlayMode.inferred(for:)` (combo keys → .combo, tier keys → .tiered, else .random).
    public var playMode: PlayMode? = nil
    /// Only read when the effective play mode is .escalation.
    public var escalation: EscalationConfig? = nil
    /// Only read when the effective play mode is .combo.
    public var combo: ComboConfig? = nil
    /// Shown once before the pack is first selected (e.g. "very loud", "suggestive").
    public var contentWarning: String? = nil
    /// Relative path of a credits/licence file inside the pack folder (e.g. "CREDITS.md").
    public var credits: String? = nil

    public init(id: String, name: String, groups: [String: SoundGroup]) {
        self.id = id; self.name = name; self.groups = groups
    }
}

public struct SoundGroup: Codable, Sendable, Equatable {
    /// Ordered mildest → most intense wherever order matters (play modes .forceOrdered and .escalation).
    public var files: [String]
    /// Linear gain applied on top of the intensity-derived volume (default 1).
    public var gain: Double?
    /// Random playback-rate jitter, e.g. 0.05 → rate in 0.95...1.05 (default 0 = always 1.0).
    public var rateJitter: Double?
    /// v2: the files are seamless loops (lid.creak, alarm.siren*). Nil = inferred from the key
    /// (`PackFormat.isLoopKey`). Loop groups are played with SoundEngine's loop API, never as one-shots.
    public var loop: Bool? = nil

    public init(files: [String], gain: Double? = nil, rateJitter: Double? = nil) {
        self.files = files; self.gain = gain; self.rateJitter = rateJitter
    }
}

/// What SlapAudio should play.
public struct SoundRequest: Sendable, Equatable {
    public var url: URL
    public var volume: Float      // linear 0...1, already includes intensity, group gain and master volume
    public var rate: Float        // playback rate, 1.0 = unchanged

    public init(url: URL, volume: Float, rate: Float = 1.0) {
        self.url = url; self.volume = volume; self.rate = rate
    }
}

// MARK: - Settings

public struct AppSettings: Codable, Sendable, Equatable {
    public var enabled: Bool = true
    public var sensitivity: SensitivityPreset = .high
    public var masterVolume: Double = 0.8          // 0...1
    public var cooldown: Double = 0.75             // s between reactions
    public var packID: String = "default"
    public var reportIntervalUS: Int = 1250        // 800 Hz

    public init() {}
}
