// AntiTheftDryRun.swift — SLAPPER_SYSTEM_DRY_RUN=1 (C-app): Anti-Theft against SIMULATED system state, so silent
// automated checks can exercise the journal path end to end. The controller runs exactly as in production (journal
// first, then the change; restore on disarm, quit and at the next launch), but every change lands on a fake:
//   - DryRunSystemVolume: one output device "slapper-dry-run-output" (30 %, muted at first), persisted in
//     <journal folder>/dry-run-volume.json;
//   - WallpaperSwapper.dryRun: two screens "slapper-dry-run-screen-1/2" whose pictures are slapper-dry-run:// URLs
//     (never files), persisted in <journal folder>/dry-run-desktop.json;
//   - keep-awake is a logged no-op (KeepAwakeGuard is never called), and selfies reach the app's effector only when
//     the camera itself runs in dry run (SLAPPER_SELFIE_DRY_RUN=1); otherwise they are a logged skip.
// Both fakes also ENFORCE the journal rule: a change whose original is not in the journal yet is refused (thrown and
// logged), so a dry run proves "journal first" instead of only claiming it.
// The simulated state outlives a kill -9 like a real desktop and output device, so the next launch's
// recoverStaleJournal (given the same fakes: `recoverDryRunJournal`) restores it. Every dry-run record ID starts
// with `dryRunPrefix`, so a production launch never mistakes such a journal for real state (`discardDryRunRecords`)
// and a dry run never touches a real one.
import AppKit
import Foundation
import SlapCore

public enum AntiTheftDryRun {
    /// Prefix of every simulated device / screen ID.
    public static let dryRunPrefix = "slapper-dry-run"

    /// SLAPPER_SYSTEM_DRY_RUN is set (any value except empty, 0, false, no, off).
    public static var isRequested: Bool {
        SystemChangePolicy.flagSet(ProcessInfo.processInfo.environment["SLAPPER_SYSTEM_DRY_RUN"])
    }

    /// The journal holds records of a dry run only (and at least one).
    public static func isDryRunJournal(_ journal: RestoreJournal) -> Bool {
        let ids = journal.volumeRecords.map(\.deviceUID) + journal.wallpapers.map(\.screenID)
        return !ids.isEmpty && ids.allSatisfy { $0.hasPrefix(dryRunPrefix) }
    }

    /// The journal holds at least one record of real system state.
    public static func hasRealRecords(_ journal: RestoreJournal) -> Bool {
        if journal.volumeRecords.contains(where: { !$0.deviceUID.hasPrefix(dryRunPrefix) }) { return true }
        return journal.wallpapers.contains { !$0.screenID.hasPrefix(dryRunPrefix) } || journal.keepAwakeActive
    }

    /// Production launch: drops records a dry run left in this journal (nothing real to restore for them).
    /// Real records stay untouched. Returns log lines (empty when there was nothing to drop).
    public static func discardDryRunRecords(at url: URL) -> [String] {
        guard let journal = RestoreJournalStore.load(from: url) else { return [] }
        let volumes = journal.volumeRecords.filter { $0.deviceUID.hasPrefix(dryRunPrefix) }.count
        let screens = journal.wallpapers.filter { $0.screenID.hasPrefix(dryRunPrefix) }.count
        guard volumes > 0 || screens > 0 else { return [] }
        do {
            try RestoreJournalStore.update(at: url) { j in
                j.volumeRecords.removeAll { $0.deviceUID.hasPrefix(dryRunPrefix) }
                j.wallpapers.removeAll { $0.screenID.hasPrefix(dryRunPrefix) }
            }
            return ["restore journal: dropped \(volumes) dry-run volume and \(screens) dry-run screen record(s) "
                    + "(simulated state of an automated check; nothing real to restore)"]
        } catch {
            return ["restore journal: dry-run records could not be dropped (\(error))"]
        }
    }

    /// Dry-run launch: recovers a journal written by a dead dry run with the simulated devices. A journal holding
    /// real records is left alone (a dry run never restores, or forgets, real state).
    @MainActor
    public static func recoverDryRunJournal(at url: URL, log: ((String) -> Void)? = nil) -> [String] {
        if let journal = RestoreJournalStore.load(from: url), hasRealRecords(journal) {
            return ["restore journal holds real records; left alone (SLAPPER_SYSTEM_DRY_RUN)"]
        }
        let directory = url.deletingLastPathComponent()
        let volume = DryRunSystemVolume(directory: directory, journalURL: url)
        volume.log = log
        let wallpaper = WallpaperSwapper.dryRun(journalURL: url)
        return AntiTheftController.recoverStaleJournal(at: url, volume: volume, wallpaper: wallpaper).map { "dry run: " + $0 }
    }
}

// MARK: - Simulated output device

/// A fake default output device for SLAPPER_SYSTEM_DRY_RUN (persisted next to the journal).
public enum DryRunError: Error, Equatable {
    /// The original of this change is not in the restore journal (the controller must journal first).
    case notJournaled(String)
}

public final class DryRunSystemVolume: SystemVolumeOverriding {
    public static let deviceUID = AntiTheftDryRun.dryRunPrefix + "-output"
    public static let stateFileName = "dry-run-volume.json"
    /// The simulated device before any alarm: quiet and muted, so override and restore are both visible.
    public static let initialState = VolumeRecord(deviceUID: deviceUID, volume: 0.3, muted: true)
    /// Same floor as SystemOutputVolume.alarmMinimumVolume (SlapSecurity does not depend on SlapAudio).
    public static let alarmMinimum: Float = 0.75

    public let stateURL: URL
    /// When set, override() and restore() check that the journal already holds the original.
    public let journalURL: URL?
    public var log: ((String) -> Void)?

    public init(directory: URL, journalURL: URL? = nil) {
        stateURL = directory.appendingPathComponent(Self.stateFileName)
        self.journalURL = journalURL
    }

    /// Nil when the journal rule holds (or no journal is checked), else the refusal.
    private func journalCheck() -> String? {
        guard let journalURL else { return nil }
        guard RestoreJournalStore.load(from: journalURL)?.volumeRecord(for: Self.deviceUID) != nil else {
            return "the original volume is not in the journal"
        }
        return nil
    }

    /// The simulated device's current state.
    public var state: VolumeRecord {
        guard let data = try? Data(contentsOf: stateURL),
              let record = try? JSONDecoder().decode(VolumeRecord.self, from: data) else { return Self.initialState }
        return record
    }

    public func snapshot() -> VolumeRecord? { state }

    public func override() throws {
        if let why = journalCheck() {
            log?("dry run: output change REFUSED (\(why))")
            throw DryRunError.notJournaled(why)
        }
        let before = state
        let target = VolumeRecord(deviceUID: Self.deviceUID, volume: min(1, max(before.volume, Self.alarmMinimum)), muted: false)
        try save(target)
        log?(String(format: "dry run: output %@ volume %.2f → %.2f, muted %@ → false%@", Self.deviceUID,
                    before.volume, target.volume, before.muted ? "true" : "false",
                    journalURL != nil ? " (journal checked first: original recorded)" : ""))
    }

    /// A record of any other device: that device is not connected here (`VolumeRestoreError.deviceNotFound`, like
    /// an unplugged output in production: the record stays journaled).
    public func restore(_ record: VolumeRecord) throws {
        guard record.deviceUID == Self.deviceUID else {
            log?("dry run: output \(record.deviceUID) is not connected here; its original stays journaled")
            throw VolumeRestoreError.deviceNotFound(record.deviceUID)
        }
        try save(record)
        log?(String(format: "dry run: output %@ restored to volume %.2f muted %@", record.deviceUID, record.volume,
                    record.muted ? "true" : "false"))
    }

    private func save(_ record: VolumeRecord) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: stateURL, options: .atomic)
    }
}

// MARK: - Simulated desktop

/// Two fake screens for SLAPPER_SYSTEM_DRY_RUN (persisted next to the journal). Never NSWorkspace, never NSScreen.
@MainActor
final class DryRunDesktopBackend: DesktopPictureBackend {
    static let fileName = "dry-run-desktop.json"
    static let screens: [DesktopScreen] = [
        DesktopScreen(id: AntiTheftDryRun.dryRunPrefix + "-screen-1", pixelSize: CGSize(width: 1470, height: 956)),
        DesktopScreen(id: AntiTheftDryRun.dryRunPrefix + "-screen-2", pixelSize: CGSize(width: 1920, height: 1080)),
    ]

    let stateURL: URL
    /// The journal whose records every change must already be in.
    let journalURL: URL?
    var log: ((String) -> Void)?

    init(directory: URL, journalURL: URL? = nil) {
        stateURL = directory.appendingPathComponent(Self.fileName)
        self.journalURL = journalURL
    }

    /// The picture a simulated screen shows before any swap (a URL, never a file).
    static func original(_ id: String) -> URL {
        URL(string: "\(AntiTheftDryRun.dryRunPrefix)://desktop/original-\(id.suffix(1)).heic")!
    }

    func screens() -> [DesktopScreen] { Self.screens }

    /// Simulated pictures are slapper-dry-run:// URLs (never files): always restorable.
    func canRestore(_ url: URL) -> Bool { url.scheme == AntiTheftDryRun.dryRunPrefix || (url.isFileURL && FileManager.default.isReadableFile(atPath: url.path)) }

    func fallbackPicture() -> URL? { URL(string: "\(AntiTheftDryRun.dryRunPrefix)://desktop/system-default.heic") }

    func picture(for screenID: String) -> DesktopPicture? {
        guard Self.screens.contains(where: { $0.id == screenID }) else { return nil }
        let url = load()[screenID].flatMap(URL.init(string:)) ?? Self.original(screenID)
        return DesktopPicture(url: url, scaling: 3, allowClipping: true, fillColorRGBA: nil)
    }

    func setPicture(_ picture: DesktopPicture, for screenID: String) throws {
        guard Self.screens.contains(where: { $0.id == screenID }) else { throw WallpaperSwapError.screenNotFound(screenID) }
        if let journalURL {
            guard RestoreJournalStore.load(from: journalURL)?.wallpapers.contains(where: { $0.screenID == screenID }) == true else {
                log?("dry run: screen \(screenID) change REFUSED (its original is not in the journal)")
                throw DryRunError.notJournaled(screenID)
            }
            log?("dry run: screen \(screenID) picture → \(picture.url.lastPathComponent) (journal checked first: original recorded)")
        }
        var pictures = load()
        pictures[screenID] = picture.url.absoluteString
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(pictures).write(to: stateURL, options: .atomic)
    }

    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: stateURL),
              let pictures = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return pictures
    }
}

extension WallpaperSwapper {
    /// SLAPPER_SYSTEM_DRY_RUN: the swapper on the simulated desktop (journaled like production, never NSWorkspace).
    public static func dryRun(journalURL: URL) -> WallpaperSwapper {
        let backend = DryRunDesktopBackend(directory: journalURL.deletingLastPathComponent(), journalURL: journalURL)
        let swapper = WallpaperSwapper(journalURL: journalURL, backend: backend, disabledReason: nil,
                                       notificationCenter: NotificationCenter(), notificationQueue: nil)
        backend.log = { [weak swapper] line in swapper?.log?(line) }
        return swapper
    }

    /// Works on the simulated desktop of SLAPPER_SYSTEM_DRY_RUN.
    public var isDryRun: Bool { backend is DryRunDesktopBackend }
}

extension AntiTheftController {
    /// SLAPPER_SYSTEM_DRY_RUN: a controller whose system changes all land on the simulated devices (see the file
    /// comment), journaled and restored exactly like production — even under SLAPPER_SAFE_MODE / SLAPPER_MUTE,
    /// because nothing real can change. `effectors.volume` and `effectors.keepAwake` are replaced; selfies pass
    /// through only when the camera runs in dry run.
    public static func dryRun(settings: AntiTheftSettings, effectors: AntiTheftEffectors, journalURL: URL) -> AntiTheftController {
        var settings = settings
        settings.keepAwakeLidClosed = false                 // keep-awake is never simulated (see makeDryRun)
        return makeDryRun(settings: settings, effectors: effectors, journalURL: journalURL,
                   machine: AntiTheftMachine(config: AntiTheftConfig(settings: settings), enabled: settings.enabled),
                   timer: MainQueueDeadlineTimer(), clock: MonotonicClock.now, cameraDryRun: CameraEnvironment.current.dryRun)
    }

    /// Test seam of `dryRun` (machine, timer, clock and the camera switch injectable). Keep-awake is never simulated:
    /// the dry-run controller is built with keepAwakeLidClosed off, so its journal never holds a keep-awake flag
    /// (which could only describe the real pmset state). The app always passes it off anyway (its keep-awake guard
    /// is not the machine's business).
    static func makeDryRun(settings: AntiTheftSettings, effectors: AntiTheftEffectors, journalURL: URL,
                           machine: any AntiTheftStateMachine, timer: AntiTheftTimer, clock: @escaping () -> Double,
                           cameraDryRun: Bool) -> AntiTheftController {
        var settings = settings
        settings.keepAwakeLidClosed = false
        let volume = DryRunSystemVolume(directory: journalURL.deletingLastPathComponent(), journalURL: journalURL)
        let log = effectors.log
        volume.log = log
        let selfies = effectors.takeSelfies
        let safe = AntiTheftEffectors(
            sound: effectors.sound, volume: volume, monitorTamper: effectors.monitorTamper,
            takeSelfies: { count, interval in
                if cameraDryRun {
                    selfies(count, interval)
                } else {
                    log("dry run: selfies skipped (the camera is not in dry run: set SLAPPER_SELFIE_DRY_RUN=1)")
                }
            },
            keepAwake: { on in log("dry run: keep-awake \(on ? "on" : "off") not applied (KeepAwakeGuard is never called)") },
            log: log)
        return AntiTheftController(settings: settings, effectors: safe, wallpaper: WallpaperSwapper.dryRun(journalURL: journalURL),
                                   journalURL: journalURL, machine: machine, timer: timer, clock: clock, disabledReason: nil)
    }
}
