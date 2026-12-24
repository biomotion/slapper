// AntiTheftController.swift — runs SlapCore's AntiTheftMachine and performs its actions through the injected
// effectors (so tests can use fakes and SLAPPER_SAFE_MODE can no-op).
// Order guarantees: journal before every change; restore on disarm, disable, quit (applicationWillTerminate) and
// at the next launch (RestoreJournal with a dead owner). See docs/ARCHITECTURE.md §5.7 and §11.
//
// - Inputs are processed one at a time (an input sent from inside a callback is queued until the current one is
//   done). After every input the controller arms one timer at the machine's nextDeadline and sends `.tick`.
// - Tamper reasons are filtered by the settings here: lid (lidTriggers), charger unplug (powerUnplugTriggers),
//   USB (usbTriggers); accelerometer motion always counts.
// - Safety net, independent of the exact action list the machine emits: in idle/disabled nothing of ours stays
//   active (siren, volume override, wallpaper, keep-awake, tamper monitoring); in arming/armed the siren is off
//   and the volume restored. Switching a feature off in the settings undoes it immediately.
// - SLAPPER_SAFE_MODE=1 / SLAPPER_MUTE=1: volume override, wallpaper, selfies and keep-awake are logged no-ops
//   (nothing is journaled because nothing changes). Siren cues still go to the sound effector (muted engine).
// - Volume: one journaled original per output device (RestoreJournal.volumeRecords). The default output's original
//   is journaled, then override(); a journaled original (an earlier crashed run, or a device already raised in
//   this alarm) is kept rather than replaced by the current (possibly alarm-level) state. Each escalation re-asserts
//   the override (someone pressing the volume keys at the lock screen); a NEW default output (headphones or a USB
//   device plugged in while the siren sounds) is journaled and raised too. Restore puts every journaled original
//   back; one whose device is not connected (VolumeRestoreError.deviceNotFound) stays journaled and is restored
//   when the device comes back (OutputDeviceWatching) or at the next launch.
import Foundation
import IOKit
import SlapCore

/// Siren output (the app implements it with SoundEngine loops + the alarm pack).
public protocol AlarmSoundOutput: AnyObject {
    func startSiren(level: Int)
    func setSirenLevel(_ level: Int)
    func stopSiren()
    func playCue(_ key: String)
}

/// System output volume override (the app implements it with SlapAudio.SystemOutputVolume).
public protocol SystemVolumeOverriding: AnyObject {
    /// Current state to journal, nil without an output device.
    func snapshot() -> VolumeRecord?
    /// Raise to the alarm level (≥ 0.75, unmuted).
    func override() throws
    func restore(_ record: VolumeRecord) throws
}

/// Optional extra of a volume effector: reports output-device changes (a device connected or disconnected, a new
/// default output). The controller watches only while an override is in effect or an original waits in the journal.
public protocol OutputDeviceWatching: AnyObject {
    /// Starts calling `onChange` on the main queue; false if the system refused the listener.
    func startWatchingOutputDevices(_ onChange: @escaping @MainActor @Sendable () -> Void) -> Bool
    func stopWatchingOutputDevices()
}

/// What the controller needs from the rest of the app.
public struct AntiTheftEffectors {
    public var sound: AlarmSoundOutput
    public var volume: SystemVolumeOverriding?
    /// Start/stop the tamper pipeline (EnergyPolicy then keeps the accelerometer at 100 Hz).
    public var monitorTamper: (Bool) -> Void
    public var takeSelfies: (_ count: Int, _ interval: Double) -> Void
    public var keepAwake: (Bool) -> Void
    public var log: (String) -> Void

    public init(sound: AlarmSoundOutput, volume: SystemVolumeOverriding?, monitorTamper: @escaping (Bool) -> Void,
                takeSelfies: @escaping (Int, Double) -> Void, keepAwake: @escaping (Bool) -> Void,
                log: @escaping (String) -> Void) {
        self.sound = sound; self.volume = volume; self.monitorTamper = monitorTamper; self.takeSelfies = takeSelfies
        self.keepAwake = keepAwake; self.log = log
    }
}

@MainActor
public final class AntiTheftController {
    public convenience init(settings: AntiTheftSettings, effectors: AntiTheftEffectors, wallpaper: WallpaperSwapper?, journalURL: URL) {
        self.init(settings: settings, effectors: effectors, wallpaper: wallpaper, journalURL: journalURL,
                  machine: AntiTheftMachine(config: AntiTheftConfig(settings: settings), enabled: settings.enabled),
                  timer: MainQueueDeadlineTimer(), clock: MonotonicClock.now,
                  disabledReason: SystemChangePolicy.disabledReason)
    }

    init(settings: AntiTheftSettings, effectors: AntiTheftEffectors, wallpaper: WallpaperSwapper?, journalURL: URL,
         machine: any AntiTheftStateMachine, timer: AntiTheftTimer, clock: @escaping () -> Double, disabledReason: String?) {
        self.settings = settings
        self.effectors = effectors
        self.wallpaper = wallpaper
        self.journalURL = journalURL
        self.machine = machine
        self.timer = timer
        self.clock = clock
        self.disabledReason = disabledReason
        lastPhase = machine.phase
        lastLevel = machine.level
        if let wallpaper, wallpaper.log == nil { wallpaper.log = effectors.log }
        effectors.log("anti-theft ready phase=\(machine.phase.rawValue) system changes="
                      + (disabledReason.map { "no-op (\($0))" } ?? "enabled") + " journal=\(journalURL.path)")
        reschedule()
        updateDeviceWatch()
    }

    public func apply(_ settings: AntiTheftSettings) {
        guard !isShutDown else { return }
        let old = self.settings
        self.settings = settings
        machine.reconfigure(AntiTheftConfig(settings: settings))
        if settings.enabled != (machine.phase != .disabled) {
            handle(.enable(settings.enabled))
        }
        // Switching a feature off undoes it now (docs/ARCHITECTURE.md §11.4 "關閉功能").
        if old.overrideSystemVolume, !settings.overrideSystemVolume, !overriddenUIDs.isEmpty {
            restoreVolume(reason: "setting off")
        }
        if old.swapWallpaper, !settings.swapWallpaper, wallpaper?.isSwapped == true {
            restoreWallpaper(reason: "setting off")
        }
        if old.keepAwakeLidClosed, !settings.keepAwakeLidClosed, keepAwakeRequested {
            releaseKeepAwake(reason: "setting off")
        }
        reschedule()
    }

    public func handle(_ input: AntiTheftInput) {
        guard !isShutDown else {
            log("anti-theft input \(Self.describe(input)) ignored after shutdown")
            return
        }
        pending.append(input)
        guard !processing else { return }
        processing = true
        defer { processing = false }
        while !pending.isEmpty {
            process(pending.removeFirst())
        }
    }

    /// Undo everything (quit path; synchronous).
    public func shutdown() {
        guard !isShutDown else { return }
        timer.cancel()
        log("anti-theft shutdown phase=\(machine.phase.rawValue) level=\(machine.level)")
        if sirenOn {
            effectors.sound.stopSiren()
            sirenOn = false
            log("anti-theft stopSiren (shutdown)")
        }
        restoreVolume(reason: "shutdown")
        restoreWallpaper(reason: "shutdown")
        releaseKeepAwake(reason: "shutdown")
        if tamperMonitoring {
            effectors.monitorTamper(false)
            tamperMonitoring = false
        }
        isShutDown = true
        updateDeviceWatch()
        pending.removeAll()
        _ = machine.handle(.enable(false), at: clock())        // restores were done above; only the phase matters
        notifyIfChanged()
    }

    /// Launch-time recovery of a journal left by a dead process. Returns what was restored (log lines).
    public static func recoverStaleJournal(at url: URL, volume: SystemVolumeOverriding?, wallpaper: WallpaperSwapper?) -> [String] {
        recoverStaleJournal(at: url, volume: volume, wallpaper: wallpaper, sleepDisabled: Self.readSleepDisabled)
    }

    public var phase: AntiTheftPhase { machine.phase }
    public var level: Int { machine.level }

    public var onPhaseChange: ((AntiTheftPhase) -> Void)? {
        get { phaseHandler }
        set { phaseHandler = newValue }
    }

    /// Siren level changes while alarming (1...maxLevel), e.g. for the menu bar icon.
    public var onLevelChange: ((Int) -> Void)?

    /// Something of ours is active (siren, volume override, wallpaper, keep-awake).
    public var hasActiveChanges: Bool {
        sirenOn || !overriddenUIDs.isEmpty || wallpaper?.isSwapped == true || keepAwakeRequested
    }

    /// The journal still holds something to put back (a restore failed, or its device / screen is not connected):
    /// retried at shutdown, when the device comes back, and at the next launch.
    public var hasPendingRestores: Bool {
        !journaledVolumes.isEmpty || keepAwakeRequested || wallpaper?.pendingScreenIDs.isEmpty == false
    }

    /// Output devices the alarm holds raised right now.
    public var overriddenDeviceUIDs: Set<String> { overriddenUIDs }

    /// An output device was connected or disconnected, or the default output changed (OutputDeviceWatching, main
    /// queue): while the alarm raises the volume a new default output is journaled and raised too; a journaled
    /// original whose device is back is restored.
    public func outputDevicesChanged() {
        guard !isShutDown else { return }
        if machine.phase == .alarming, !overriddenUIDs.isEmpty { reassertVolume() }
        restoreJournaledVolumes(reason: "device change", quiet: true)
        updateDeviceWatch()
    }

    // MARK: - State

    private var settings: AntiTheftSettings
    private let effectors: AntiTheftEffectors
    private let wallpaper: WallpaperSwapper?
    let journalURL: URL
    private var machine: any AntiTheftStateMachine
    private let timer: AntiTheftTimer
    private let clock: () -> Double
    /// Non-nil: system changes are logged no-ops (SLAPPER_SAFE_MODE / SLAPPER_MUTE).
    let disabledReason: String?

    private var phaseHandler: ((AntiTheftPhase) -> Void)?
    private var lastPhase: AntiTheftPhase
    private var lastLevel: Int
    private var pending: [AntiTheftInput] = []
    private var processing = false
    private var isShutDown = false

    private var sirenOn = false
    /// Output devices whose override is in effect (journaled, override() called, not restored yet).
    private var overriddenUIDs: Set<String> = []
    /// Journaled originals whose device was not connected at the last restore attempt (logged once).
    private var waitingUIDs: Set<String> = []
    private var watchingDevices = false
    private var keepAwakeRequested = false
    private var tamperMonitoring = false

    // MARK: - Processing

    private func process(_ input: AntiTheftInput) {
        if case .tamper(let reason) = input, let off = disabledTrigger(reason) {
            log("anti-theft tamper \(Self.describe(reason)) ignored (\(off) off)")
            return
        }
        let before = machine.phase
        let actions = machine.handle(input, at: clock())
        if case .tick = input, actions.isEmpty, machine.phase == before {
            reschedule()
            return
        }
        log("anti-theft input \(Self.describe(input)) phase \(before.rawValue) → \(machine.phase.rawValue)"
            + (machine.phase == .alarming ? " level=\(machine.level)" : ""))
        for action in actions { perform(action) }
        enforceInvariants()
        notifyIfChanged()
        reschedule()
    }

    private func disabledTrigger(_ reason: TamperReason) -> String? {
        switch reason {
        case .motion: return nil
        case .lidMoved: return settings.lidTriggers ? nil : "lid triggers"
        case .powerUnplugged: return settings.powerUnplugTriggers ? nil : "charger triggers"
        case .usbChanged: return settings.usbTriggers ? nil : "USB triggers"
        }
    }

    private func perform(_ action: AntiTheftAction) {
        switch action {
        case .startSiren(let level):
            effectors.sound.startSiren(level: level)
            sirenOn = true
            log("anti-theft startSiren level=\(level)")
        case .setSirenLevel(let level):
            effectors.sound.setSirenLevel(level)
            log("anti-theft setSirenLevel \(level)")
            if !overriddenUIDs.isEmpty { reassertVolume() }
        case .stopSiren:
            effectors.sound.stopSiren()
            sirenOn = false
            log("anti-theft stopSiren")
        case .overrideSystemVolume:
            overrideVolume()
        case .restoreSystemVolume:
            if let disabledReason {
                log("anti-theft restoreSystemVolume: no-op (\(disabledReason))")
            } else {
                restoreVolume(reason: "disarm/timeout")
            }
        case .swapWallpaper:
            swapWallpaper()
        case .restoreWallpaper:
            if let disabledReason {
                log("anti-theft restoreWallpaper: no-op (\(disabledReason))")
            } else {
                restoreWallpaper(reason: "disarm")
            }
        case .takeSelfies(let count, let interval):
            if let disabledReason {
                log("anti-theft takeSelfies count=\(count) interval=\(interval): no-op (\(disabledReason))")
            } else {
                log("anti-theft takeSelfies count=\(count) interval=\(interval)")
                effectors.takeSelfies(count, interval)
            }
        case .keepAwake(let on):
            if on {
                requestKeepAwake()
            } else if let disabledReason, !keepAwakeRequested {
                log("anti-theft keepAwake false: no-op (\(disabledReason))")
            } else {
                releaseKeepAwake(reason: "disarm")
            }
        case .monitorTamper(let on):
            tamperMonitoring = on
            effectors.monitorTamper(on)
            log("anti-theft monitorTamper \(on)")
        case .playCue(let key):
            effectors.sound.playCue(key)
            log("anti-theft cue \(key)")
        case .log(let line):
            log(line.hasPrefix("anti-theft") ? line : "anti-theft: \(line)")
        }
    }

    /// Whatever the machine emitted, nothing of ours outlives the phase that needs it.
    private func enforceInvariants() {
        let phase = machine.phase
        if phase != .alarming {
            if sirenOn {
                effectors.sound.stopSiren()
                sirenOn = false
                log("anti-theft safety net: stopSiren (phase \(phase.rawValue))")
            }
            if !overriddenUIDs.isEmpty { restoreVolume(reason: "safety net, phase \(phase.rawValue)") }
        }
        if phase == .idle || phase == .disabled {
            if wallpaper?.isSwapped == true { restoreWallpaper(reason: "safety net, phase \(phase.rawValue)") }
            if keepAwakeRequested { releaseKeepAwake(reason: "safety net, phase \(phase.rawValue)") }
            if tamperMonitoring {
                tamperMonitoring = false
                effectors.monitorTamper(false)
                log("anti-theft safety net: monitorTamper false (phase \(phase.rawValue))")
            }
        }
    }

    private func notifyIfChanged() {
        if machine.phase != lastPhase {
            lastPhase = machine.phase
            phaseHandler?(lastPhase)
        }
        if machine.level != lastLevel {
            lastLevel = machine.level
            onLevelChange?(lastLevel)
        }
    }

    private func reschedule() {
        timer.cancel()
        guard !isShutDown, let deadline = machine.nextDeadline else { return }
        // 1 ms margin: the tick must not arrive before the deadline on the machine's clock.
        timer.schedule(after: max(0, deadline - clock()) + 0.001) { [weak self] in
            self?.handle(.tick)
        }
    }

    // MARK: - Volume

    /// The journaled output originals (any run's).
    private var journaledVolumes: [VolumeRecord] {
        RestoreJournalStore.load(from: journalURL)?.volumeRecords ?? []
    }

    /// Raises the current default output, its original journaled first (a device already journaled keeps that
    /// record: the true original).
    private func overrideVolume() {
        if let disabledReason {
            log("anti-theft overrideSystemVolume: no-op (\(disabledReason))")
            return
        }
        guard let volume = effectors.volume else {
            log("anti-theft overrideSystemVolume: no volume control")
            return
        }
        guard let snapshot = volume.snapshot() else {
            log("anti-theft overrideSystemVolume: no output device")
            return
        }
        let journaled = RestoreJournalStore.load(from: journalURL)?.volumeRecord(for: snapshot.deviceUID)
        if journaled == nil {
            do {
                try RestoreJournalStore.update(at: journalURL) { $0.volumeRecords.append(snapshot) }
            } catch {
                log("anti-theft overrideSystemVolume: journal write failed (\(error)); volume left alone")
                return
            }
        }
        overriddenUIDs.insert(snapshot.deviceUID)        // journaled: restore is due whether or not override() succeeds
        waitingUIDs.remove(snapshot.deviceUID)
        do {
            try volume.override()
            log("anti-theft overrideSystemVolume: original \(Self.describe(journaled ?? snapshot)) journaled, override applied")
        } catch {
            log("anti-theft overrideSystemVolume failed (\(error)); original stays journaled")
        }
        updateDeviceWatch()
    }

    /// Escalation or a device change while the alarm raises the volume: the default output again, or the new default
    /// output (journaled first) when it changed since.
    private func reassertVolume() {
        guard disabledReason == nil, settings.overrideSystemVolume, let volume = effectors.volume,
              let current = volume.snapshot() else { return }
        if overriddenUIDs.contains(current.deviceUID) {
            do { try volume.override() } catch { log("anti-theft volume re-assert failed (\(error))") }
        } else {
            log("anti-theft: the default output is now \(current.deviceUID) (alarm sounding); journaling and raising it too")
            overrideVolume()
        }
    }

    /// Disarm, timeout, setting off, safety net, shutdown: every journaled original goes back. A failure keeps the
    /// record journaled (retried at shutdown, then at the next launch); a device that is not connected keeps it until
    /// the device is back.
    private func restoreVolume(reason: String) {
        overriddenUIDs.removeAll()
        restoreJournaledVolumes(reason: reason, quiet: false)
        updateDeviceWatch()
    }

    /// Restores the journaled originals except those the alarm holds raised now. `quiet`: a device that is still
    /// missing is not logged again.
    private func restoreJournaledVolumes(reason: String, quiet: Bool) {
        let records = journaledVolumes.filter { !overriddenUIDs.contains($0.deviceUID) }
        guard !records.isEmpty, disabledReason == nil else { return }
        guard let volume = effectors.volume else {
            if !quiet { log("anti-theft restoreSystemVolume (\(reason)): no volume control; original kept in the journal") }
            return
        }
        var restored: [VolumeRecord] = []
        for record in records {
            do {
                try volume.restore(record)
                restored.append(record)
                waitingUIDs.remove(record.deviceUID)
            } catch VolumeRestoreError.deviceNotFound {
                if waitingUIDs.insert(record.deviceUID).inserted || !quiet {
                    log("anti-theft restoreSystemVolume (\(reason)): \(Self.describe(record)) not connected; kept for later "
                        + "(restored when the device is back, or at the next launch)")
                }
            } catch {
                log("anti-theft restoreSystemVolume (\(reason)) failed (\(error)); original kept in the journal")
            }
        }
        guard !restored.isEmpty else { return }
        let uids = Set(restored.map(\.deviceUID))
        do {
            try RestoreJournalStore.update(at: journalURL) { $0.volumeRecords.removeAll { uids.contains($0.deviceUID) } }
            for record in restored { log("anti-theft restoreSystemVolume (\(reason)): \(Self.describe(record)) restored") }
        } catch {
            log("anti-theft restoreSystemVolume (\(reason)): restored, journal update failed (\(error))")
        }
    }

    /// Watches output devices while an override is in effect or an original waits in the journal.
    private func updateDeviceWatch() {
        guard let watcher = effectors.volume as? OutputDeviceWatching else { return }
        let waiting = journaledVolumes.count
        let wanted = !isShutDown && (!overriddenUIDs.isEmpty || waiting > 0)
        if wanted, !watchingDevices {
            watchingDevices = watcher.startWatchingOutputDevices { [weak self] in self?.outputDevicesChanged() }
            log("anti-theft: output device watch \(watchingDevices ? "on" : "unavailable") (\(overriddenUIDs.count) raised, "
                + "\(waiting) original(s) journaled)")
        } else if !wanted, watchingDevices {
            watcher.stopWatchingOutputDevices()
            watchingDevices = false
            log("anti-theft: output device watch off")
        }
    }

    // MARK: - Wallpaper

    private func swapWallpaper() {
        if let disabledReason {
            log("anti-theft swapWallpaper: no-op (\(disabledReason))")
            return
        }
        guard let wallpaper else {
            log("anti-theft swapWallpaper: no wallpaper swapper")
            return
        }
        let directory = alarmImageDirectory
        let custom = customWallpaperURL()
        do {
            let records = try wallpaper.swapAll(imageFor: { size in
                if let custom { return custom }
                return try WallpaperSwapper.alarmImage(pixelSize: size, in: directory)
            })
            log("anti-theft swapWallpaper: \(records.count) screen(s)" + (custom != nil ? " (custom image)" : ""))
        } catch {
            log("anti-theft swapWallpaper failed (\(error))")
        }
    }

    /// Restores this session's swap and retries records still pending (disconnected screens).
    private func restoreWallpaper(reason: String) {
        guard let wallpaper, wallpaper.isSwapped || !wallpaper.pendingScreenIDs.isEmpty else { return }
        let kept = wallpaper.restoreAll()
        log("anti-theft restoreWallpaper (\(reason))" + (kept.isEmpty ? "" : ": \(kept.count) screen(s) kept for later"))
    }

    /// <journal folder>/AlarmWallpaper (Application Support/Slapper, or the check's SLAPPER_SUPPORT_DIR).
    var alarmImageDirectory: URL {
        journalURL.deletingLastPathComponent().appendingPathComponent("AlarmWallpaper", isDirectory: true)
    }

    private func customWallpaperURL() -> URL? {
        guard let path = settings.customWallpaperPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            log("anti-theft custom wallpaper unreadable (\(url.lastPathComponent)); using the generated image")
            return nil
        }
        return url
    }

    // MARK: - Keep awake

    private func requestKeepAwake() {
        if let disabledReason {
            log("anti-theft keepAwake true: no-op (\(disabledReason))")
            return
        }
        guard !keepAwakeRequested else { return }
        do {
            try RestoreJournalStore.update(at: journalURL) { $0.keepAwakeActive = true }
        } catch {
            log("anti-theft keepAwake true: journal write failed (\(error)); not enabled")
            return
        }
        keepAwakeRequested = true
        effectors.keepAwake(true)
        log("anti-theft keepAwake true (journaled)")
    }

    private func releaseKeepAwake(reason: String) {
        guard keepAwakeRequested else { return }
        effectors.keepAwake(false)
        keepAwakeRequested = false
        do {
            try RestoreJournalStore.update(at: journalURL) { $0.keepAwakeActive = false }
        } catch {
            log("anti-theft keepAwake false: journal update failed (\(error))")
        }
        log("anti-theft keepAwake false (\(reason))")
    }

    private func log(_ line: String) { effectors.log(line) }

    // MARK: - Recovery

    static func recoverStaleJournal(at url: URL, volume: SystemVolumeOverriding?, wallpaper: WallpaperSwapper?,
                                    sleepDisabled: () -> Bool?) -> [String] {
        var lines: [String] = []
        let journal: RestoreJournal
        switch RestoreJournalStore.contents(of: url) {
        case .missing:
            return []
        case .unreadable:
            let moved = RestoreJournalStore.moveAside(url)
            return ["restore journal unreadable; moved to \(moved?.lastPathComponent ?? "(rename failed)")"]
        case .journal(let j):
            journal = j
        }
        if RestoreJournalStore.ownerAlive(journal, at: url) {
            return ["restore journal owned by live pid \(journal.ownerPID); left alone"]
        }
        lines.append("restore journal of dead pid \(journal.ownerPID) from \(ISO8601DateFormatter().string(from: journal.createdAt)):"
                     + " volume=\(journal.volume != nil)\(journal.volumeRecords.count > 1 ? " (\(journal.volumeRecords.count) devices)" : "")"
                     + " wallpapers=\(journal.wallpapers.count) keepAwake=\(journal.keepAwakeActive)")
        if journal.isEmpty {
            RestoreJournalStore.remove(at: url)
            lines.append("restore journal empty; removed")
            return lines
        }
        // Volume: every journaled output original; one whose device is not connected stays for later.
        let records = journal.volumeRecords
        if !records.isEmpty {
            if let volume {
                var restored: [VolumeRecord] = []
                for record in records {
                    do {
                        try volume.restore(record)
                        restored.append(record)
                    } catch VolumeRestoreError.deviceNotFound {
                        lines.append("recover volume: \(describe(record)) not connected; kept for later (restored when the device is back)")
                    } catch {
                        lines.append("recover volume failed (\(error)); kept in the journal")
                    }
                }
                if !restored.isEmpty {
                    let uids = Set(restored.map(\.deviceUID))
                    do {
                        try RestoreJournalStore.update(at: url) { $0.volumeRecords.removeAll { uids.contains($0.deviceUID) } }
                        for record in restored { lines.append("recovered volume: \(describe(record)) restored") }
                    } catch {
                        lines.append("recover volume: restored, journal update failed (\(error))")
                    }
                }
            } else {
                lines.append("recover volume: no volume control; kept in the journal")
            }
        }
        // Wallpapers (the swapper reads and updates the same journal).
        if !journal.wallpapers.isEmpty {
            if let wallpaper, WallpaperSwapper.same(wallpaper.journalURL, url) {
                var swapperLines: [String] = []
                let previous = wallpaper.log
                wallpaper.log = { swapperLines.append($0); previous?($0) }
                let kept = wallpaper.restoreAll()
                wallpaper.log = previous
                lines.append(contentsOf: swapperLines.map { "recover \($0)" })
                lines.append("recovered wallpapers: \(journal.wallpapers.count - kept.count) of \(journal.wallpapers.count)"
                             + (kept.isEmpty ? "" : " (\(kept.count) kept for later)"))
            } else {
                lines.append("recover wallpapers: no swapper for this journal; \(journal.wallpapers.count) record(s) kept")
            }
        }
        // Keep awake: only the root guard (or the user's 還原睡眠設定 click) can switch pmset back.
        if journal.keepAwakeActive {
            switch sleepDisabled() {
            case false?:
                do {
                    try RestoreJournalStore.update(at: url) { $0.keepAwakeActive = false }
                    lines.append("keep-awake flag cleared (sleep is enabled)")
                } catch {
                    lines.append("keep-awake flag: journal update failed (\(error))")
                }
            case true?:
                lines.append("keep-awake: sleep is still disabled (pmset disablesleep); needs 還原睡眠設定 (user action)")
            case nil:
                lines.append("keep-awake: SleepDisabled unreadable; flag kept")
            }
        }
        if RestoreJournalStore.load(from: url) == nil {
            lines.append("restore journal removed (everything restored)")
        }
        return lines
    }

    /// IOPMrootDomain "SleepDisabled" (pmset disablesleep), read-only; nil if unreadable.
    nonisolated static func readSleepDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return false }            // absent = sleep allowed
        if let b = value as? Bool { return b }
        return (value as? NSNumber)?.boolValue
    }

    // MARK: - Descriptions (decision lines only; no sensor streams)

    static func describe(_ input: AntiTheftInput) -> String {
        switch input {
        case .enable(let on): return "enable(\(on))"
        case .screenLocked: return "screenLocked"
        case .screenUnlocked: return "screenUnlocked"
        case .armNow: return "armNow"
        case .ownerAuthenticated: return "ownerAuthenticated"
        case .tamper(let reason): return "tamper \(describe(reason))"
        case .tick: return "tick"
        }
    }

    static func describe(_ reason: TamperReason) -> String {
        switch reason {
        case .motion(let g, let tilt): return String(format: "motion peak=%.3fg tilt=%.1f°", g, tilt)
        case .lidMoved(let degrees): return String(format: "lid %.1f°", degrees)
        case .powerUnplugged: return "charger unplugged"
        case .usbChanged: return "USB changed"
        }
    }

    static func describe(_ record: VolumeRecord) -> String {
        var text = String(format: "device=%@ volume=%.2f muted=%@", record.deviceUID, record.volume, record.muted ? "true" : "false")
        if let channels = record.channelVolumes, !channels.isEmpty {
            text += " channels=" + channels.keys.sorted().map { String(format: "%@:%.2f", $0, channels[$0] ?? 0) }.joined(separator: ",")
        }
        return text
    }
}

// MARK: - Machine and timer seams

/// The state machine the controller drives: SlapCore's AntiTheftMachine in production (tests inject fakes).
protocol AntiTheftStateMachine {
    var phase: AntiTheftPhase { get }
    var level: Int { get }
    var nextDeadline: Double? { get }
    mutating func handle(_ input: AntiTheftInput, at now: Double) -> [AntiTheftAction]
    mutating func reconfigure(_ config: AntiTheftConfig)
}

extension AntiTheftMachine: AntiTheftStateMachine {
    mutating func reconfigure(_ config: AntiTheftConfig) { self.config = config }
}

/// One pending timer (the controller re-arms it after every input).
@MainActor
protocol AntiTheftTimer: AnyObject {
    func schedule(after seconds: Double, _ fire: @escaping @MainActor @Sendable () -> Void)
    func cancel()
}

/// DispatchSourceTimer on the main queue (strict, 5 ms leeway; docs/ARCHITECTURE.md §13).
@MainActor
final class MainQueueDeadlineTimer: AntiTheftTimer {
    private var source: DispatchSourceTimer?

    func schedule(after seconds: Double, _ fire: @escaping @MainActor @Sendable () -> Void) {
        cancel()
        let s = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        s.schedule(deadline: .now() + min(max(0, seconds), 1e6), repeating: .never, leeway: .milliseconds(5))
        s.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.source = nil
                fire()
            }
        }
        source = s
        s.resume()
    }

    func cancel() {
        source?.cancel()
        source = nil
    }
}
