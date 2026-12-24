// SystemChangePolicy.swift — the automated-check safety switch for SlapSecurity (docs/ARCHITECTURE.md §11.9).
//
// SLAPPER_SAFE_MODE=1 or SLAPPER_MUTE=1: every system-state change made through SlapSecurity (alarm volume
// override, wallpaper swap and restore, keep-awake, intruder photos) becomes a logged no-op. Lenient on purpose:
// any value except empty, 0, false, no, off counts as set (SoundEngine treats SLAPPER_MUTE the same way).
import Foundation

public enum SystemChangePolicy {
    /// "SLAPPER_SAFE_MODE" or "SLAPPER_MUTE" when system changes are disabled for this process, else nil.
    public static var disabledReason: String? { disabledReason(ProcessInfo.processInfo.environment) }

    public static var systemChangesDisabled: Bool { disabledReason != nil }

    /// SLAPPER_SAFE_MODE alone (OwnerAuthenticator: never present a system sheet during automated checks).
    public static var safeMode: Bool { flagSet(ProcessInfo.processInfo.environment["SLAPPER_SAFE_MODE"]) }

    static func disabledReason(_ env: [String: String]) -> String? {
        if flagSet(env["SLAPPER_SAFE_MODE"]) { return "SLAPPER_SAFE_MODE" }
        if flagSet(env["SLAPPER_MUTE"]) { return "SLAPPER_MUTE" }
        return nil
    }

    static func flagSet(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else { return false }
        return !["0", "false", "no", "off"].contains(v)
    }
}
