// SettingsLimits.swift — the legal ranges enforced by SlapperSettings.sanitized(), exposed so the settings UI
// can use the same bounds for its sliders and steppers (docs/ARCHITECTURE.md §6).
import Foundation

public enum SettingsLimits {
    /// Every volume (master, per mode, per rule) and every 0...1 slider (sensitivities, flash strength,
    /// Motion Cues spread and visibility).
    public static let unit: ClosedRange<Double> = 0...1
    /// slap.cooldown in seconds (SlapMac: 0.1...3.0).
    public static let cooldown: ClosedRange<Double> = 0.1...3
    /// packs.overrides[id].gain (linear).
    public static let packGain: ClosedRange<Double> = 0...2
    /// lid.openTriggerAngle / closeTriggerAngle in degrees (open must stay below close).
    public static let lidTriggerAngle: ClosedRange<Double> = 5...90
    /// Gap restored when the open trigger is not below the close trigger (the defaults' gap, 30° − 20°).
    public static let lidTriggerGap: Double = 10
    /// lidEffects.engageAngle in degrees.
    public static let lidEffectsEngageAngle: ClosedRange<Double> = 30...130
    /// lidEffects.custom tilt / blur / shade multipliers (1 = the style's built-in look).
    public static let lidEffectsMultiplier: ClosedRange<Double> = 0...2
    /// antiTheft.armingDelay in seconds.
    public static let armingDelay: ClosedRange<Double> = 0...300
    /// antiTheft.maxAlarmSeconds.
    public static let maxAlarmSeconds: ClosedRange<Double> = 10...600
    public static let selfieCount: ClosedRange<Int> = 1...10
    /// antiTheft.selfieInterval in seconds.
    public static let selfieInterval: ClosedRange<Double> = 0.5...10
    /// motionCues.size in points.
    public static let motionCueSize: ClosedRange<Double> = 6...64
    public static let motionCueDotsPerSide: ClosedRange<Int> = 2...16
    /// advanced.reportIntervalUS (800 Hz ... 50 Hz).
    public static let reportIntervalUS: ClosedRange<Int> = 1250...20000
    /// advanced.plugImpactSuppression in seconds.
    public static let plugImpactSuppression: ClosedRange<Double> = 0...5
    /// advanced.impactLookahead in seconds.
    public static let impactLookahead: ClosedRange<Double> = 0...0.3
    /// advanced.arbiterWindow in seconds.
    public static let arbiterWindow: ClosedRange<Double> = 0.25...5
    /// advanced.audioIdleSuspendOnBattery / OnAC in seconds.
    public static let audioIdleSuspend: ClosedRange<Double> = 5...3600
    /// Longest pack ID (one folder name).
    public static let maxPackIDLength = 64
}

extension SettingsLimits {
    /// `value` clamped into `range`; non-finite values become `fallback` (the field's default).
    static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }

    static func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// PackLibrary.isValidPackID: one folder name — non-empty, no "/" or ":", no leading ".", at most 64
    /// characters (a static rule; sanitising never depends on the pack index).
    static func isValidPackID(_ id: String) -> Bool {
        PackLibrary.isValidPackID(id)
    }

    /// A file inside a pack folder: non-empty, relative, no "." / ".." / empty path components.
    static func isValidPackFile(_ file: String) -> Bool {
        guard !file.isEmpty, !file.hasPrefix("/") else { return false }
        let components = file.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// `ref` if every pack ID (and file) it names is valid, else `fallback` (the slot's default).
    static func soundRef(_ ref: SoundRef, fallback: SoundRef) -> SoundRef {
        switch ref {
        case .none, .packDefault:
            ref
        case .pack(let id, _):
            isValidPackID(id) ? ref : fallback
        case .file(let packID, let file):
            isValidPackID(packID) && isValidPackFile(file) ? ref : fallback
        }
    }

    /// Valid pack IDs, first occurrence of each, in order.
    static func uniquePackIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { isValidPackID($0) && seen.insert($0).inserted }
    }

    /// First rule of each ID, in order.
    static func uniqueByID<R: Identifiable>(_ rules: [R]) -> [R] where R.ID: Hashable {
        var seen = Set<R.ID>()
        return rules.filter { seen.insert($0.id).inserted }
    }
}
