// SettingsStore.swift — the key-value store seam and M1's "settings.v1" codec (AppSettings, lenient decoding).
//
// v2 settings live in SlapCore (SettingsCodecV2, "settings.v2"); the v1 codec is only read once at launch to
// migrate an M1 user (SlapperModel.init) — "settings.v1" itself is never written again, so an M1 build still finds
// its own settings. AppSettings uses synthesized Codable, which fails on a missing key, so v1 documents are
// merged key by key over the defaults (one bad or missing field never resets the rest).
import Foundation
import SlapCore

/// The subset of UserDefaults the model needs (an in-memory store can stand in for tests).
protocol KeyValueStore: AnyObject {
    func data(forKey key: String) -> Data?
    func integer(forKey key: String) -> Int
    func set(_ value: Any?, forKey key: String)
    /// Nil when the key was never written (integer(forKey:) cannot tell 0 from absent).
    func object(forKey key: String) -> Any?
}

extension UserDefaults: KeyValueStore {}

final class MemoryKeyValueStore: KeyValueStore {
    var values: [String: Any] = [:]
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func integer(forKey key: String) -> Int { (values[key] as? Int) ?? 0 }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func object(forKey key: String) -> Any? { values[key] }
}

enum SettingsCodec {
    static let key = "settings.v1"

    static func encode(_ settings: AppSettings) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try? enc.encode(settings)
    }

    /// Decodes stored settings; unknown keys are ignored, missing or invalid keys keep their defaults.
    static func decode(_ data: Data?) -> AppSettings {
        guard let data else { return AppSettings() }
        let dec = JSONDecoder()
        if let s = try? dec.decode(AppSettings.self, from: data) { return s.sanitized() }
        guard let stored = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaults = encode(AppSettings()),
              var merged = (try? JSONSerialization.jsonObject(with: defaults)) as? [String: Any]
        else { return AppSettings() }
        for key in stored.keys.sorted() where merged[key] != nil {
            var trial = merged
            trial[key] = stored[key]
            if let d = try? JSONSerialization.data(withJSONObject: trial),
               (try? dec.decode(AppSettings.self, from: d)) != nil {
                merged = trial
            }
        }
        guard let d = try? JSONSerialization.data(withJSONObject: merged),
              let s = try? dec.decode(AppSettings.self, from: d) else { return AppSettings() }
        return s.sanitized()
    }
}

extension AppSettings {
    /// Cooldown choices offered in the UI (seconds).
    static let cooldownChoices: [Double] = [0.3, 0.5, 0.75, 1, 2]
    /// Valid ReportInterval range in µs (800 Hz ... 50 Hz).
    static let reportIntervalRange = 1250...20000

    /// Clamps every field into a usable range.
    func sanitized() -> AppSettings {
        var s = self
        s.masterVolume = s.masterVolume.isFinite ? min(max(s.masterVolume, 0), 1) : AppSettings().masterVolume
        s.cooldown = s.cooldown.isFinite ? min(max(s.cooldown, 0), 10) : AppSettings().cooldown
        if !AppSettings.isValidPackID(s.packID) { s.packID = AppSettings().packID }
        s.reportIntervalUS = min(max(s.reportIntervalUS, AppSettings.reportIntervalRange.lowerBound),
                                 AppSettings.reportIntervalRange.upperBound)
        return s
    }

    /// A pack ID is a single folder name inside Packs/ (no path separators, no hidden names).
    static func isValidPackID(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("/") && !id.contains(":") && !id.hasPrefix(".")
    }
}
