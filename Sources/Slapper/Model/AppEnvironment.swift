// AppEnvironment.swift — the process environment the app reads once at launch (automated checks, development).
//
//   SLAPPER_MUTE=1               bit-exact silence for this run (M1); planned sounds are logged, never played;
//                                also makes every system change a logged no-op (like SLAPPER_SAFE_MODE)
//   SLAPPER_SAFE_MODE=1          no system state changes: alarm volume, wallpaper, keep-awake, camera are logged
//                                no-ops (SlapSecurity.SystemChangePolicy); keep-awake enable / repair, Touch ID and
//                                the camera prompt are refused without asking; also implies the three overlay dry
//                                runs below (no window, no ScreenCaptureKit), so a check that turns Lid Effects or
//                                Motion Cues on can never show a window or capture the screen
//   SLAPPER_NO_SENSORS=1         no AccelerometerService, no sensor wake, no sentinel, no orphan restore, no las /
//                                USB / power monitors and no screen-lock observer (the real lock state is never
//                                read): SLAPPER_DEBUG_EVENTS items are the only input
//   SLAPPER_DEFAULTS_SUITE=<id>  settings and the slap counter live in this UserDefaults suite, never in the
//                                app's own domain (an unusable name falls back to an in-memory store)
//   SLAPPER_SUPPORT_DIR=<dir>    replaces ~/Library/Application Support: imported packs and the sensor owner
//                                marker go to <dir>/Slapper/…
//   SLAPPER_SKIP_ONBOARDING=1    never open the welcome window at launch (nothing is written)
//   SLAPPER_FLASH_DRY_RUN=1      combo flashes are computed, rate-limited and logged but no window is opened
//   SLAPPER_MOTIONCUES_DRY_RUN=1 Motion Cues draws into off-screen layers (MotionCuesOverlay.dryRun): no window
//   SLAPPER_LIDFX_DRY_RUN=1      Lid Effects composites a synthetic desktop (LidEffectsOverlay.dryRun): no window,
//                                no ScreenCaptureKit, no Screen Recording check
//   SLAPPER_SYSTEM_DRY_RUN=1     Anti-Theft's volume / wallpaper / keep-awake land on simulated devices next to the
//                                journal (SlapSecurity.AntiTheftDryRun), journaled and restored like production
//   SLAPPER_RESTORE_JOURNAL=<f>  the restore journal file (default <support>/Slapper/restore-journal.json)
//   SLAPPER_SELFIE_DRY_RUN=1, SLAPPER_INTRUDER_DIR, SLAPPER_ICLOUD_DIR   camera dry run and photo folders (SlapSecurity)
//   SLAPPER_KEEPAWAKE_DRY_RUN=1  the keep-awake guard simulates pmset (guard mode only; SlapSecurity)
//   SLAPPER_DEBUG_EVENTS, SLAPPER_DEBUG_ACTIONS   scripted events / model actions (see DebugActions.swift)
//   SLAPPER_PACKS_DIR, SLAPPER_LOG_DIR, SLAPPER_LOG_STDERR, SLAPPER_AUTOQUIT_SECONDS, SLAPPER_DEBUG_TOGGLE_AT (M1)
import Foundation
@preconcurrency import SlapAudio

struct AppEnvironment: Sendable {
    let raw: [String: String]
    let muted: Bool
    let noSensors: Bool
    let skipOnboarding: Bool
    let flashDryRun: Bool
    /// SLAPPER_SAFE_MODE (lenient, like SystemChangePolicy: any value but empty / 0 / false / no / off).
    let safeMode: Bool
    let motionCuesDryRun: Bool
    let lidEffectsDryRun: Bool
    let systemDryRun: Bool
    let selfieDryRun: Bool
    /// SLAPPER_DEFAULTS_SUITE (trimmed), nil when unset or empty.
    let defaultsSuite: String?
    /// The "Application Support" base directory (Slapper's files live in <base>/Slapper).
    let applicationSupport: URL
    /// True when SLAPPER_SUPPORT_DIR replaced the user's Application Support.
    let supportOverridden: Bool
    let debugEvents: String?
    let debugActions: String?

    init(_ env: [String: String] = ProcessInfo.processInfo.environment) {
        raw = env
        // Either parser counts: SoundEngine forces its mixer to 0 for any non-"0/false/no" SLAPPER_MUTE value,
        // and the app must then treat the run as muted too.
        muted = Self.flag(env["SLAPPER_MUTE"]) || SoundEngine.isMutedByEnvironment
        noSensors = Self.flag(env["SLAPPER_NO_SENSORS"])
        skipOnboarding = Self.flag(env["SLAPPER_SKIP_ONBOARDING"])
        safeMode = Self.lenientFlag(env["SLAPPER_SAFE_MODE"])
        // SLAPPER_SAFE_MODE implies every overlay dry run (automated-check protection, ARCHITECTURE.md §11.9).
        flashDryRun = Self.flag(env["SLAPPER_FLASH_DRY_RUN"]) || safeMode
        motionCuesDryRun = Self.flag(env["SLAPPER_MOTIONCUES_DRY_RUN"]) || safeMode
        lidEffectsDryRun = Self.flag(env["SLAPPER_LIDFX_DRY_RUN"]) || safeMode
        systemDryRun = Self.lenientFlag(env["SLAPPER_SYSTEM_DRY_RUN"])
        selfieDryRun = Self.lenientFlag(env["SLAPPER_SELFIE_DRY_RUN"])
        defaultsSuite = Self.nonEmpty(env["SLAPPER_DEFAULTS_SUITE"])
        if let dir = Self.nonEmpty(env["SLAPPER_SUPPORT_DIR"]) {
            applicationSupport = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
            supportOverridden = true
        } else {
            applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support",
                                                                                          isDirectory: true)
            supportOverridden = false
        }
        debugEvents = Self.nonEmpty(env["SLAPPER_DEBUG_EVENTS"])
        debugActions = Self.nonEmpty(env["SLAPPER_DEBUG_ACTIONS"])
    }

    /// "1", "true", "yes", "on" (any case).
    static func flag(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return ["1", "true", "yes", "on"].contains(v)
    }

    /// Safety switches read like SlapSecurity reads them: set unless empty, 0, false, no or off.
    static func lenientFlag(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else { return false }
        return !["0", "false", "no", "off"].contains(v)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }

    /// UserDefaults.standard, or the SLAPPER_DEFAULTS_SUITE suite. A suite name UserDefaults rejects (or one that
    /// would alias the app's own domain or the global domain) gets an in-memory store, so an automated run can
    /// never fall back to the user's real settings.
    func makeStore(bundleIdentifier: String?) -> (store: any KeyValueStore, description: String) {
        guard let suite = defaultsSuite else { return (UserDefaults.standard, "standard defaults") }
        if suite == bundleIdentifier || suite == UserDefaults.globalDomain || suite == UserDefaults.argumentDomain {
            return (MemoryKeyValueStore(), "in-memory store (suite '\(suite)' would alias a real domain)")
        }
        guard let defaults = UserDefaults(suiteName: suite) else {
            return (MemoryKeyValueStore(), "in-memory store (suite '\(suite)' rejected by UserDefaults)")
        }
        return (defaults, "suite \(suite)")
    }
}

/// Automated runs (SLAPPER_DEFAULTS_SUITE set): AppKit / SwiftUI still save window frames, the Settings tab and
/// similar UI state into the app's own defaults domain, which the user's real instance shares. At quit, the UI-state
/// keys THIS process wrote are put back: removed if they did not exist at launch, else given their launch value.
///
/// Which keys this process wrote: UserDefaults posts didChangeNotification (object: the changed UserDefaults) only
/// for changes made in this process, so after each such change of `UserDefaults.standard` the UI-state keys that
/// differ from the last snapshot are recorded with the value written. At quit a recorded key is only put back
/// if it still holds that value; a key whose value changed since (the user's own instance, e.g. its Settings window
/// moved or switched tab during the check) and every key this process never wrote are left alone.
final class StandardDefaultsGuard: @unchecked Sendable {
    static let prefixes = ["NSWindow Frame ", "NSStatusItem ", "NSSplitView Subview Frames ", "NSToolbar Configuration ",
                           "NSNavPanel", "NSNavLastRootDirectory", "com_apple_SwiftUI_"]
    let domain: String
    /// UI-state keys and their values at launch.
    private let atLaunch: [String: Any]
    private let lock = NSLock()
    /// Guarded by `lock`: UI-state values after our last own change, and the value we last wrote per key
    /// (NSNull = we removed it).
    private var seen: [String: Any]
    private var written: [String: Any] = [:]
    private var observer: NSObjectProtocol?

    init?(environment: AppEnvironment, bundleIdentifier: String?) {
        guard environment.defaultsSuite != nil, let bundleIdentifier else { return nil }
        domain = bundleIdentifier
        atLaunch = Self.uiState(bundleIdentifier)
        seen = atLaunch
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                          queue: nil) { [weak self] note in
            guard (note.object as? UserDefaults) === UserDefaults.standard else { return }   // not the check suite
            self?.noteOwnChange()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Puts back the UI-state keys this process wrote (see the type comment); returns what it did (for the log).
    func restore() -> (removed: [String], restored: [String], keptForeign: [String]) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let now = Self.uiState(domain)
        let mine = lock.withLock { written }
        var removed: [String] = [], restored: [String] = [], kept: [String] = []
        for key in mine.keys.sorted() {
            let wrote = mine[key] is NSNull ? nil : mine[key]
            guard Self.same(now[key], wrote) else { kept.append(key); continue }      // changed by someone else since
            if let original = atLaunch[key] {
                if !Self.same(now[key], original) {
                    UserDefaults.standard.set(original, forKey: key)
                    restored.append(key)
                }
            } else if now[key] != nil {
                UserDefaults.standard.removeObject(forKey: key)
                removed.append(key)
            }
        }
        if !removed.isEmpty || !restored.isEmpty { UserDefaults.standard.synchronize() }
        return (removed, restored, kept)
    }

    /// After a change of UserDefaults.standard made by this process: record the UI-state keys it changed.
    private func noteOwnChange() {
        let now = Self.uiState(domain)
        lock.withLock {
            for key in Set(now.keys).union(seen.keys) where !Self.same(now[key], seen[key]) {
                written[key] = now[key] ?? NSNull()
            }
            seen = now
        }
    }

    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (x?, y?): (x as AnyObject).isEqual(y)
        default: false
        }
    }

    private static func uiState(_ domain: String) -> [String: Any] {
        (UserDefaults.standard.persistentDomain(forName: domain) ?? [:]).filter { entry in
            prefixes.contains { entry.key.hasPrefix($0) }
        }
    }
}
