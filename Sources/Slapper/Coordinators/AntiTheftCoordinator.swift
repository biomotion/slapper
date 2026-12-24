// AntiTheftCoordinator.swift — Anti-Theft, Selfie of Shame and Keep Awake With Lid Closed wired into the app
// (docs/ARCHITECTURE.md §5.7, §11; phase C). Main actor.
//   lock / unlock   ScreenLockMonitor (distributed notifications, never with SLAPPER_NO_SENSORS) → the controller
//                   (.screenLocked / .screenUnlocked) and EnergyPolicy's context. SLAPPER_DEBUG_EVENTS lock / unlock
//                   go through monitor.inject, or straight to `lockChanged` when no monitor runs.
//   tamper          TamperPipeline (accelerometer + las queues, hopped here) → .tamper; USB bursts and charger
//                   unplugs from the EventHub → .tamper(.usbChanged / .powerUnplugged) while armed / alarming (the
//                   controller and the machine filter them by the trigger switches).
//   actions         AntiTheftController (journal first, restore always) with these effectors: siren → SirenPlayer
//                   (SoundEngine loop "siren": alarm.siren1…3, or the voice pack's most intense clip; gain by level),
//                   volume → SystemVolumeAdapter (SlapAudio.SystemOutputVolume), wallpaper → WallpaperSwapper (one
//                   per journal, shared with the launch recovery), selfies → IntruderCamera, tamper → TamperPipeline.
//   phase           model.live, EventArbiter.setAlarmActive (alarm exclusivity), the app's onPhase (EnergyPolicy,
//                   cancelling waiting announcer lines and the combo flash when the alarm starts), and the idle-sleep
//                   assertion (arming / armed / alarming: the Mac does not idle-sleep while it listens; the display
//                   may; process-scoped, dropped by the kernel when Slapper exits).
//   keep-awake      KeepAwakeGuard is owned HERE, not by the machine (decision, phase C): the machine would ask for it
//                   when arming completes — at the lock screen, where nobody can answer an admin prompt. So the switch
//                   itself is the explicit click: switching it on (Anti-Theft Mode on) asks once for the admin
//                   password and the root guard holds `pmset -a disablesleep 1` until the switch or Anti-Theft Mode is
//                   turned off, Slapper quits or crashes (the guard's NOTE_EXIT), the battery drops below 15 % or the
//                   Mac overheats (SlapMac's "one-time administrator approval", restored "when the setting is turned
//                   off, when the app quits, and after unexpected termination"). A launch never prompts: a switch left
//                   on by an earlier run is turned off (the approval lasts one run) and a notice says so. The journal's
//                   keepAwakeActive is written before enable() and cleared only once SleepDisabled reads 0 again
//                   (still 1 after the release: kept, and the 還原睡眠設定 notice). Turning the switch or Anti-Theft
//                   Mode off while the admin prompt is still open withdraws the prompt and releases a guard that
//                   started anyway; the switch then stays off. All KeepAwakeGuard calls go through `keepAwake`
//                   (KeepAwakeBackend), which tests replace with a fake.
//   launch          recoverStaleJournal BEFORE anything writes the journal; the 還原睡眠設定 banner (needsRepair).
//   siren volume    the alarm's own loudness (0.70 / 0.80 / 0.90 / 1.00 × the pack group's gain), never × the slap
//                   master volume: turning the menu's 音量 slider down cannot silence the alarm.
//   quit            shutdown(): siren → volume → wallpaper → (controller) tamper, then the keep-awake guard; the app
//                   then restores the accelerometer (M1).
// SLAPPER_SAFE_MODE / SLAPPER_MUTE: every system change is a logged no-op (SystemChangePolicy); keep-awake enable and
// repair are refused before KeepAwakeGuard is called, Touch ID is never shown, the camera prompt is never shown.
// SLAPPER_SYSTEM_DRY_RUN: the controller runs on simulated devices (SlapSecurity.AntiTheftDryRun), journaled and
// restored exactly like production.
import Foundation
import SlapCore
@preconcurrency import SlapAudio
@preconcurrency import SlapSecurity

@MainActor
final class AntiTheftCoordinator {
    /// While the keep-awake switch is on, the guard is checked this often (it ends itself on low battery / heat).
    static let keepAwakeWatchInterval = 10.0

    let journalURL: URL
    private let environment: AppEnvironment
    private let model: SlapperModel
    private let log: LineLogger
    private let arbiter: SharedArbiter
    private let tamper: TamperPipeline
    let siren: SirenPlayer
    private let onPhase: (AntiTheftPhase) -> Void
    private let onLock: (Bool) -> Void

    /// After a release, SleepDisabled is polled this long before the journal's keep-awake flag is cleared.
    static let keepAwakeReleaseWait = 3.0

    private var settings: SlapperSettings
    private(set) var controller: AntiTheftController?
    private var wallpaper: WallpaperSwapper?
    private var monitor: ScreenLockMonitor?
    private(set) var screenLocked = false
    private var selfieTask: Task<Void, Never>?
    /// enable() is in flight (the admin prompt may be open).
    private(set) var keepAwakeBusy = false
    /// The switch or Anti-Theft Mode was turned off while enable() was in flight: do not keep what it starts.
    private var keepAwakeWithdrawn: String?
    /// enable() succeeded in this process (the guard is ours to release).
    private(set) var keepAwakeStarted = false
    /// SleepDisabled before our enable(): already on means the user's own pmset setting (left as it is).
    private var sleepDisabledBefore: Bool?
    /// Bumped by every enable, so a pending release check never clears a newer guard's flag.
    private var keepAwakeGeneration = 0
    private var keepAwakeConfirm: Task<Void, Never>?
    private var keepAwakeWatch: DispatchSourceTimer?
    private var didShutdown = false

    /// KeepAwakeGuard behind a seam (set before launch; tests use a fake: no admin prompt, no osascript, no pmset).
    var keepAwake: KeepAwakeBackend
    /// The idle-sleep assertion while arming / armed / alarming (tests inject a fake backend before launch).
    var idleSleep = IdleSleepAssertion()
    /// The test selfie's capture (tests replace it; the real one only runs from the 測試拍照 button).
    var captureTestSelfie: @Sendable (_ directory: URL, _ log: LineLogger) async -> [URL] = { directory, log in
        await AntiTheftCoordinator.captureSelfies(directory: directory, iCloud: nil, count: 1, interval: 0.5, log: log)
    }
    private var volumeAdapter: SystemVolumeAdapter?

    /// `journalURL` nil = RestoreJournalStore.defaultURL() (SLAPPER_RESTORE_JOURNAL > SLAPPER_SUPPORT_DIR >
    /// Application Support); tests always pass a temporary file.
    init(environment: AppEnvironment, model: SlapperModel, sound: (any SoundOutput)?, hub: EventHub?, resolvers: ResolverBox,
         arbiter: SharedArbiter, tamper: TamperPipeline, log: LineLogger, journalURL: URL? = nil,
         onPhase: @escaping (AntiTheftPhase) -> Void, onLock: @escaping (Bool) -> Void) {
        self.environment = environment
        self.model = model
        self.log = log
        self.arbiter = arbiter
        self.tamper = tamper
        self.onPhase = onPhase
        self.onLock = onLock
        settings = model.settings
        self.journalURL = journalURL ?? RestoreJournalStore.defaultURL()
        siren = SirenPlayer(sound: sound, resolvers: resolvers, hub: hub, tamper: tamper, settings: model.settings,
                           muted: environment.muted, log: log)
        keepAwake = .live(environment: environment)
    }

    var phase: AntiTheftPhase { controller?.phase ?? .disabled }

    /// Why keep-awake enable / repair, Touch ID and the system prompts are refused in this run (checked BEFORE any
    /// of them is called): the process switches (KeepAwakeGuard's own policy) or this app's environment.
    var promptRefusal: String? { Self.promptRefusal(environment) }

    nonisolated static func promptRefusal(_ environment: AppEnvironment) -> String? {
        if let why = KeepAwakeGuard.refusalReason { return why }
        if environment.safeMode { return "SLAPPER_SAFE_MODE" }
        if environment.muted { return "SLAPPER_MUTE" }
        if environment.systemDryRun { return "SLAPPER_SYSTEM_DRY_RUN" }
        return nil
    }

    /// The Touch ID / password sheet's reason line (「解除警戒…」 while the screen is unlocked).
    static let disarmReason = "解除 Slapper 的防盜警戒"

    /// The menu-panel / 防盜 notices of keep-awake.
    static let keepAwakeRepairNotice = AppNotice(id: "keepawake-repair", kind: .warning,
                                                 text: "「闔蓋不睡」沒有正常還原：現在闔上蓋子 Mac 不會睡眠。",
                                                 action: .repairKeepAwake)
    static let keepAwakeLaunchRepairNotice = AppNotice(id: "keepawake-repair", kind: .warning,
                                                       text: "上次的「闔蓋不睡」沒有還原：現在闔上蓋子 Mac 不會睡眠。",
                                                       action: .repairKeepAwake)
    static let keepAwakeOffAtLaunchNotice = AppNotice(id: "keepawake", kind: .info,
                                                      text: "上次打開的「闔蓋不睡」已關閉：管理員授權只在那次啟動有效，需要時請到「設定 › 防盜 › 進階」再打開。",
                                                      action: .showAntiTheftSettings)

    /// The controller's view of the settings: keep-awake is never the machine's business (see the file comment).
    nonisolated static func controllerSettings(_ s: AntiTheftSettings) -> AntiTheftSettings {
        var c = s
        c.keepAwakeLidClosed = false
        return c
    }

    // MARK: - Launch

    func launch() {
        let reason = SystemChangePolicy.disabledReason
        log.log("anti-theft: restore journal \(journalURL.path); system changes \(environment.systemDryRun ? "on simulated devices (SLAPPER_SYSTEM_DRY_RUN)" : reason.map { "are logged no-ops (\($0))" } ?? "enabled")")
        recoverJournal()
        KeepAwakeGuard.stateDirectory = journalURL.deletingLastPathComponent()
        let logger = log
        KeepAwakeGuard.onLog = { line in logger.log(line) }
        idleSleep.log = { line in logger.log(line) }
        checkKeepAwakeAtLaunch()

        if !environment.systemDryRun { wallpaper = wallpaper ?? WallpaperSwapper(journalURL: journalURL) }
        wallpaper?.onOriginalMissing = { [weak self] _, fallback in self?.originalWallpaperMissing(fallback: fallback) }
        let adapter = SystemVolumeAdapter()
        volumeAdapter = adapter
        let effectors = AntiTheftEffectors(
            sound: siren, volume: adapter,
            monitorTamper: { [weak self] on in self?.monitorTamper(on) },
            takeSelfies: { [weak self] count, interval in self?.takeSelfies(count: count, interval: interval) },
            keepAwake: { [weak self] on in
                self?.log.log("anti-theft: keep-awake \(on) not taken from the machine (the 闔蓋不睡 switch owns the guard)")
            },
            log: { line in logger.log(line) })
        let at = Self.controllerSettings(model.settings.antiTheft)
        let c = environment.systemDryRun
            ? AntiTheftController.dryRun(settings: at, effectors: effectors, journalURL: journalURL)
            : AntiTheftController(settings: at, effectors: effectors, wallpaper: wallpaper, journalURL: journalURL)
        c.onPhaseChange = { [weak self] phase in self?.phaseChanged(phase) }
        c.onLevelChange = { [weak self] level in self?.levelChanged(level) }
        controller = c
        tamper.setConfig(TamperConfig(settings: model.settings.antiTheft))
        model.live.antiTheft = c.phase
        model.live.alarmLevel = c.level

        if environment.noSensors {
            log.log("screen lock monitor off (SLAPPER_NO_SENSORS): lock / unlock come from SLAPPER_DEBUG_EVENTS only")
        } else {
            let m = ScreenLockMonitor()
            m.onChange = { [weak self] locked in self?.lockChanged(locked, source: "system") }
            m.start()
            monitor = m
            screenLocked = m.isLocked
            log.log("screen lock monitor on (locked now: \(screenLocked)\(screenLocked ? "; a launch never arms, the next lock does" : ""))")
            if screenLocked { onLock(true) }
        }
        if model.settings.antiTheft.selfieEnabled { refreshCameraState(reason: "launch") }
    }

    /// recoverStaleJournal before anything writes the journal (a write would make the journal ours).
    private func recoverJournal() {
        var lines: [String]
        if environment.systemDryRun {
            lines = AntiTheftDryRun.recoverDryRunJournal(at: journalURL, log: { [log] in log.log($0) })
        } else if let journal = RestoreJournalStore.load(from: journalURL), AntiTheftDryRun.isDryRunJournal(journal) {
            RestoreJournalStore.remove(at: journalURL)
            lines = ["journal of a dry run (simulated devices only) removed; nothing real to restore"]
        } else {
            let swapper = WallpaperSwapper(journalURL: journalURL)
            swapper.onOriginalMissing = { [weak self] _, fallback in self?.originalWallpaperMissing(fallback: fallback) }
            wallpaper = swapper
            lines = AntiTheftController.recoverStaleJournal(at: journalURL, volume: SystemVolumeAdapter(), wallpaper: swapper)
            lines += AntiTheftDryRun.discardDryRunRecords(at: journalURL)
        }
        if lines.isEmpty { lines = ["nothing to recover"] }
        for line in lines { log.log("restore journal: " + line) }
    }

    private func checkKeepAwakeAtLaunch() {
        let journalFlag = RestoreJournalStore.load(from: journalURL)?.keepAwakeActive ?? false
        let repair = keepAwake.needsRepair(journalFlag)
        model.permissions.keepAwakeNeedsRepair = repair
        model.permissions.keepAwakeActive = keepAwake.isActive()
        if repair {
            log.log("keep-awake: SleepDisabled is on but no guard of ours runs: showing 還原睡眠設定 (one admin prompt on click)")
            model.setNotice(Self.keepAwakeLaunchRepairNotice)
        }
        if model.settings.antiTheft.keepAwakeLidClosed && !keepAwake.isActive() {
            log.log("keep-awake: switch turned off at launch (the administrator approval lasts one run of Slapper; switch it on again to ask)")
            model.update { $0.antiTheft.keepAwakeLidClosed = false }
            if !repair { model.setNotice(Self.keepAwakeOffAtLaunchNotice) }
        }
    }

    // MARK: - Settings

    func apply(new: SlapperSettings, old: SlapperSettings) {
        settings = new
        siren.settings = new
        guard let controller, !didShutdown else { return }
        if new.antiTheft != old.antiTheft {
            controller.apply(Self.controllerSettings(new.antiTheft))
            tamper.setConfig(TamperConfig(settings: new.antiTheft))
        }
        // The siren's gain is its own (never × the master volume): only the sound itself matters here.
        let sirenChanged = new.antiTheft.siren != old.antiTheft.siren || new.antiTheft.sirenPackID != old.antiTheft.sirenPackID
            || new.antiTheft.sirenVoicePackID != old.antiTheft.sirenVoicePackID
        if sirenChanged { siren.refresh() }
        // Turning Anti-Theft Mode off also ends keep-awake (the switch follows the guard), including an admin prompt
        // that is still open (keepAwakeBusy).
        if old.antiTheft.enabled && !new.antiTheft.enabled
            && (keepAwakeStarted || keepAwakeBusy || new.antiTheft.keepAwakeLidClosed) {
            releaseKeepAwake(reason: "Anti-Theft Mode off")
        } else if old.antiTheft.keepAwakeLidClosed && !new.antiTheft.keepAwakeLidClosed && (keepAwakeStarted || keepAwakeBusy) {
            releaseKeepAwake(reason: "switch off")            // e.g. Reset All Settings
        }
        if !old.antiTheft.enabled && new.antiTheft.enabled {
            model.removeNotice(id: "keepawake")               // 「先打開防盜模式…」 no longer applies
        }
        if !old.antiTheft.copySelfiesToICloud && new.antiTheft.copySelfiesToICloud {
            // The user's switch: create iCloud Drive/Slapper/Intruders now, while someone can answer a system question.
            let dir = IntruderCamera.prepareICloudDirectory()
            log.log("selfie: iCloud Drive copy on; folder \(dir?.path ?? "unavailable (iCloud Drive not set up, or an automated run)")")
        }
        if !old.antiTheft.selfieEnabled && new.antiTheft.selfieEnabled { refreshCameraState(reason: "switch on") }
        if old.antiTheft.selfieEnabled && !new.antiTheft.selfieEnabled { model.permissions.camera = .notNeeded }
    }

    // MARK: - Inputs

    func lockChanged(_ locked: Bool, source: String) {
        guard !didShutdown, locked != screenLocked else { return }
        screenLocked = locked
        log.log("screen \(locked ? "locked" : "unlocked") (\(source))")
        onLock(locked)
        controller?.handle(locked ? .screenLocked : .screenUnlocked)
    }

    /// SLAPPER_DEBUG_EVENTS lock / unlock: the monitor's own path when it runs, else straight to lockChanged.
    func injectLock(_ locked: Bool) {
        if let monitor, monitor.isObserving {
            log.log("debug: \(locked ? "lock" : "unlock") injected through ScreenLockMonitor")
            monitor.inject(locked: locked)
        } else {
            lockChanged(locked, source: "debug")
        }
    }

    /// SLAPPER_DEBUG_EVENTS tamper: a ready reason (the detector is bypassed; the machine still decides).
    func injectTamper(_ reason: TamperReason) {
        log.log("debug: tamper injected (\(AntiTheftMachine.describe(reason)); the detector is bypassed)")
        controller?.handle(.tamper(reason))
    }

    /// TamperPipeline (accelerometer or hinge), hopped to main.
    func tamperDetected(_ reason: TamperReason, at t: Double) {
        guard !didShutdown, tamper.isMonitoring else { return }
        log.log("tamper detector: \(AntiTheftMachine.describe(reason)) (t=\(String(format: "%.2f", t)))")
        controller?.handle(.tamper(reason))
    }

    /// USB bursts / charger unplugs from the EventHub: only while armed or alarming.
    func externalTrigger(_ reason: TamperReason) {
        guard !didShutdown, phase == .armed || phase == .alarming else { return }
        controller?.handle(.tamper(reason))
    }

    // MARK: - User actions (SlapperModel)

    func armNow() {
        guard let controller else { return }
        log.log("anti-theft: 立即啟動防盜 (phase \(controller.phase.rawValue))")
        controller.handle(.armNow)
    }

    /// Touch ID / password (OwnerAuthenticator; refused without a sheet under SLAPPER_SAFE_MODE), then disarm.
    func disarm() async {
        guard let controller, [.arming, .armed, .alarming].contains(controller.phase) else { return }
        log.log("anti-theft: 解除防盜 requested (owner authentication)")
        if environment.safeMode || SystemChangePolicy.safeMode {
            log.log("anti-theft: owner authentication refused without a sheet (SLAPPER_SAFE_MODE); stays \(controller.phase.rawValue)")
            return
        }
        let ok = await OwnerAuthenticator.authenticate(reason: Self.disarmReason)
        guard !didShutdown else { return }
        if ok {
            log.log("anti-theft: owner authenticated")
            controller.handle(.ownerAuthenticated)
        } else {
            log.log("anti-theft: owner authentication failed or refused\(SystemChangePolicy.safeMode ? " (SLAPPER_SAFE_MODE: never shown)" : ""); stays \(controller.phase.rawValue)")
        }
    }

    /// The camera prompt (the 入侵者自拍 switch only).
    func requestCameraAccess() async {
        if (environment.safeMode || SystemChangePolicy.safeMode) && !environment.selfieDryRun {
            log.log("selfie: camera permission not requested (SLAPPER_SAFE_MODE)")
            return
        }
        let granted = await IntruderCamera.requestAccess()
        log.log("selfie: camera access \(granted ? "granted" : "not granted")")
        refreshCameraState(reason: "request")
    }

    func testSiren() {
        guard phase != .alarming else {
            log.log("siren test ignored: the alarm is sounding")
            return
        }
        siren.test()
    }

    /// 測試拍照 (Settings › 防盜, camera allowed): one still into the intruder folder. SLAPPER_SAFE_MODE never opens the
    /// camera (SLAPPER_SELFIE_DRY_RUN takes a generated picture instead); never while the alarm's own burst runs.
    func testSelfie() async {
        guard !didShutdown, model.selfieTest != .running else { return }
        guard phase != .alarming else {
            log.log("selfie test ignored: the alarm is sounding")
            model.selfieTest = .failed("警報響起中，等警報停止後再試。")
            return
        }
        if (environment.safeMode || SystemChangePolicy.safeMode) && !environment.selfieDryRun {
            log.log("selfie test: the camera is not used (SLAPPER_SAFE_MODE)")
            model.selfieTest = .failed("自動檢查中，不會使用相機。")
            return
        }
        model.selfieTest = .running
        let directory = IntruderCamera.defaultDirectory()
        log.log("selfie test: one still into \(directory.path)")
        let capture = captureTestSelfie
        let logger = log
        let files = await Task.detached { await capture(directory, logger) }.value
        guard !didShutdown else { return }
        if let file = files.first {
            log.log("selfie test: saved \(file.lastPathComponent)")
            model.selfieTest = .saved(file)
        } else {
            log.log("selfie test: no photo")
            model.selfieTest = .failed("沒有拍到照片：請確認相機權限，或相機正被其他 App 使用。")
        }
    }

    // MARK: - Keep awake

    func setKeepAwake(_ on: Bool) async {
        guard on else {
            releaseKeepAwake(reason: "switch off")
            return
        }
        guard !keepAwakeBusy, !didShutdown else { return }
        if let why = keepAwake.refusal() {
            log.log("keep-awake: enable refused (\(why)); KeepAwakeGuard.enable() not called, no admin prompt")
            model.setNotice(AppNotice(id: "keepawake", kind: .info, text: "自動檢查中，不會啟用「闔蓋不睡」。"))
            return
        }
        guard model.settings.antiTheft.enabled else {
            log.log("keep-awake: not enabled (Anti-Theft Mode is off)")
            model.setNotice(AppNotice(id: "keepawake", kind: .info, text: "先打開防盜模式，才能使用「闔蓋不睡」。"))
            return
        }
        keepAwakeBusy = true
        keepAwakeWithdrawn = nil
        keepAwakeGeneration += 1
        keepAwakeConfirm?.cancel()
        keepAwakeConfirm = nil
        defer { keepAwakeBusy = false }
        sleepDisabledBefore = keepAwake.sleepDisabled()
        do {
            try RestoreJournalStore.update(at: journalURL) { $0.keepAwakeActive = true }    // journal first
        } catch {
            log.log("keep-awake: journal write failed (\(error)); not enabled")
            return
        }
        do {
            log.log("keep-awake: asking for administrator approval (explicit click)")
            try await keepAwake.enable()
        } catch {
            model.permissions.keepAwakeActive = keepAwake.isActive()
            log.log("keep-awake: not enabled (\(error))\(keepAwakeWithdrawn.map { "; withdrawn (\($0))" } ?? "")")
            if keepAwakeWithdrawn == nil, let e = error as? KeepAwakeError, e != .userCancelled {
                model.setNotice(AppNotice(id: "keepawake", kind: .warning, text: "無法啟用「闔蓋不睡」，詳情請看記錄檔。",
                                          action: .openLogFolder))
            }
            keepAwakeWithdrawn = nil
            confirmSleepRestored(reason: "not enabled")          // a guard started just before a withdrawal is released
            return
        }
        // The approval came back. Still wanted? (Anti-Theft Mode or the switch may have been turned off meanwhile.)
        keepAwakeStarted = true
        if let withdrawn = keepAwakeWithdrawn ?? (didShutdown ? "quit" : nil)
            ?? (model.settings.antiTheft.enabled ? nil : "Anti-Theft Mode off") {
            keepAwakeWithdrawn = nil
            log.log("keep-awake: the approval came back after \(withdrawn); the guard is released at once, the switch stays off")
            releaseKeepAwake(reason: "\(withdrawn) while the administrator prompt was open")
            return
        }
        model.removeNotice(id: "keepawake")
        model.permissions.keepAwakeActive = keepAwake.isActive()
        model.update { $0.antiTheft.keepAwakeLidClosed = true }
        startKeepAwakeWatch()
        log.log("keep-awake: on (released when switched off, Anti-Theft Mode off, Slapper quits or crashes, battery < 15 % or overheating)")
    }

    func repairKeepAwake() async {
        if let why = keepAwake.refusal() {
            log.log("keep-awake: repair refused (\(why)); repairAfterReboot() not called, no admin prompt")
            return
        }
        do {
            try await keepAwake.repair()
            if keepAwake.sleepDisabled() == false { clearKeepAwakeJournal() }
            let still = keepAwake.needsRepair(false)
            model.permissions.keepAwakeNeedsRepair = still
            if !still { model.removeNotice(id: "keepawake-repair") }
            log.log("keep-awake: repair done (needs repair: \(still))")
        } catch {
            log.log("keep-awake: repair not done (\(error))")
        }
    }

    /// Switch off, Anti-Theft Mode off, quit, or the guard ended: release our guard (or withdraw the open admin prompt),
    /// then confirm SleepDisabled is back to 0 before the journal forgets it. `onRestored` runs once it is.
    private func releaseKeepAwake(reason: String, onRestored: (() -> Void)? = nil) {
        stopKeepAwakeWatch()
        let inFlight = keepAwakeBusy && !keepAwakeStarted
        if inFlight, keepAwakeWithdrawn == nil { keepAwakeWithdrawn = reason }
        let wasActive = keepAwakeStarted || keepAwake.isActive()
        // Never prompts; withdraws an open admin prompt, and only our own guard is asked.
        if wasActive || inFlight { keepAwake.disable() }
        keepAwakeStarted = false
        model.permissions.keepAwakeActive = false
        if model.settings.antiTheft.keepAwakeLidClosed {
            // Deferred: this may run inside a settings change notification.
            DispatchQueue.main.async(execute: AppController.onMain { [weak self] in
                self?.model.update { $0.antiTheft.keepAwakeLidClosed = false }
            })
        }
        log.log("keep-awake: off (\(reason))\(wasActive ? ", release sent to the guard" : inFlight ? ", administrator prompt withdrawn" : "")")
        if wasActive {
            confirmSleepRestored(reason: reason, onRestored: onRestored)
        } else if !inFlight {
            clearKeepAwakeJournal()                           // in flight: setKeepAwake finishes and confirms
        }
    }

    /// The journal's keepAwakeActive goes only once SleepDisabled reads 0 (polled ≤ keepAwakeReleaseWait s), or when
    /// it was already on before our enable (the user's own pmset setting, which the guard leaves alone). Still 1
    /// afterwards: the flag stays and 還原睡眠設定 is offered — never "turned off". At quit nothing waits: the guard
    /// restores sleep when Slapper exits and the next launch checks the flag.
    private func confirmSleepRestored(reason: String, onRestored: (() -> Void)? = nil) {
        guard RestoreJournalStore.load(from: journalURL)?.keepAwakeActive == true else {
            onRestored?()
            return
        }
        if sleepDisabledBefore == true || keepAwake.sleepDisabled() == false {
            clearKeepAwakeJournal()
            onRestored?()
            return
        }
        if didShutdown {
            log.log("keep-awake: quitting before SleepDisabled read 0; the flag stays journaled (the guard restores sleep when Slapper exits; the next launch checks)")
            return
        }
        let generation = keepAwakeGeneration
        keepAwakeConfirm?.cancel()
        keepAwakeConfirm = Task { @MainActor [weak self] in
            let deadline = MonotonicClock.now() + Self.keepAwakeReleaseWait
            while MonotonicClock.now() < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let current = self, !Task.isCancelled else { return }
                if current.keepAwake.sleepDisabled() == false { break }
            }
            guard let self, !Task.isCancelled, generation == self.keepAwakeGeneration,
                  !self.keepAwakeStarted, !self.keepAwakeBusy else { return }
            self.keepAwakeConfirm = nil
            switch self.keepAwake.sleepDisabled() {
            case false?:
                self.clearKeepAwakeJournal()
                self.log.log("keep-awake: SleepDisabled back to 0 (\(reason))")
                onRestored?()
            case true?:
                self.log.log("keep-awake: SleepDisabled still 1 \(Int(Self.keepAwakeReleaseWait)) s after the release (\(reason)); the journal flag stays, 還原睡眠設定 offered")
                self.model.permissions.keepAwakeNeedsRepair = true
                self.model.removeNotice(id: "keepawake")
                self.model.setNotice(Self.keepAwakeRepairNotice)
            case nil:
                self.log.log("keep-awake: SleepDisabled unreadable after the release (\(reason)); the journal flag stays for the next launch")
            }
        }
    }

    private func clearKeepAwakeJournal() {
        guard RestoreJournalStore.load(from: journalURL)?.keepAwakeActive == true else { return }
        do {
            try RestoreJournalStore.update(at: journalURL) { $0.keepAwakeActive = false }
        } catch {
            log.log("keep-awake: journal update failed (\(error))")
        }
    }

    private func startKeepAwakeWatch() {
        stopKeepAwakeWatch()
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + Self.keepAwakeWatchInterval, repeating: Self.keepAwakeWatchInterval, leeway: .seconds(1))
        t.setEventHandler(handler: AppController.onMain { [weak self] in self?.checkKeepAwakeGuard() })
        t.resume()
        keepAwakeWatch = t
    }

    private func stopKeepAwakeWatch() {
        keepAwakeWatch?.cancel()
        keepAwakeWatch = nil
    }

    /// The 10 s watch (internal for tests): the guard ended by itself (battery, heat, killed).
    func checkKeepAwakeGuard() {
        guard keepAwakeStarted, !keepAwake.isActive() else { return }
        log.log("keep-awake: the guard ended by itself (battery below 15 %, overheating, or it was stopped); switch turned off")
        releaseKeepAwake(reason: "guard ended") { [weak self] in
            self?.model.setNotice(AppNotice(id: "keepawake", kind: .info,
                                            text: "「闔蓋不睡」已自動關閉（電量偏低、過熱，或背景程式已停止），闔上蓋子會照常睡眠。"))
        }
    }

    // MARK: - Wallpaper

    /// An original desktop picture was gone at restore (the system default picture was set, or nothing could be).
    private func originalWallpaperMissing(fallback: URL?) {
        model.setNotice(AppNotice(id: "wallpaper-missing", kind: .warning,
                                  text: fallback != nil
                                      ? "原本的桌布檔案已經不在了，已改用系統預設桌布。請到「系統設定 › 桌布」重新選擇。"
                                      : "原本的桌布檔案已經不在了，警報桌布可能還在。請到「系統設定 › 桌布」重新選擇。"))
    }

    // MARK: - Effectors

    private func monitorTamper(_ on: Bool) {
        tamper.setMonitoring(on, at: MonotonicClock.now())
        if on {
            let c = tamper.currentConfig
            log.log(String(format: "tamper pipeline on: linear ≥ %.3f g, tilt ≥ %.1f°, lid %@, settle %.0f s",
                           c.linearG, c.tiltDegrees, c.lidEnabled ? "≥ \(Int(c.lidDegrees))°" : "off", c.settle))
        } else {
            let n = tamper.counts
            log.log("tamper pipeline off (\(n.samples) accelerometer samples, \(n.lidReadings) hinge readings this session)")
        }
    }

    private func takeSelfies(count: Int, interval: Double) {
        selfieTask?.cancel()
        let directory = IntruderCamera.defaultDirectory()
        let iCloud = settings.antiTheft.copySelfiesToICloud ? IntruderCamera.iCloudDirectory() : nil
        let logger = log
        selfieTask = Task.detached {
            let files = await Self.captureSelfies(directory: directory, iCloud: iCloud, count: count, interval: interval, log: logger)
            logger.log("selfie: burst done, \(files.count) photo(s) in \(directory.path)")
        }
    }

    /// The camera is created here, off the main actor, and never leaves this task.
    nonisolated static func captureSelfies(directory: URL, iCloud: URL?, count: Int, interval: Double, log: LineLogger) async -> [URL] {
        let camera = IntruderCamera(directory: directory, iCloudCopy: iCloud)
        camera.log = { log.log($0) }
        return await camera.capture(count: count, interval: interval)
    }

    private func refreshCameraState(reason: String) {
        if (environment.safeMode || SystemChangePolicy.safeMode) && !environment.selfieDryRun {
            model.permissions.camera = .unknown
            log.log("selfie: camera state not read (SLAPPER_SAFE_MODE)")
            return
        }
        let auth = IntruderCamera.authorization              // discovery only, never prompts
        let status: PermissionStatus
        switch auth {
        case .authorized: status = .granted
        case .denied, .restricted, .noCamera: status = .denied
        case .notDetermined: status = .unknown
        }
        model.permissions.camera = status
        log.log("selfie: camera \(auth.rawValue) (\(reason))\(IntruderCamera.hasUsageDescription ? "" : "; no NSCameraUsageDescription: the camera is never used")")
    }

    // MARK: - Phase

    private func phaseChanged(_ phase: AntiTheftPhase) {
        idleSleep.set([.arming, .armed, .alarming].contains(phase), reason: "anti-theft \(phase.rawValue)")
        model.live.antiTheft = phase
        if phase != .alarming { model.live.alarmLevel = 0 } else { model.live.alarmLevel = max(1, controller?.level ?? 1) }
        arbiter.setAlarmActive(phase == .alarming, now: MonotonicClock.now())
        if phase == .idle || phase == .disabled {
            selfieTask?.cancel()                              // ends after the current still, the camera closes
            selfieTask = nil
        }
        onPhase(phase)
    }

    private func levelChanged(_ level: Int) {
        if model.live.alarmLevel != level { model.live.alarmLevel = level }
    }

    // MARK: - Quit

    /// applicationWillTerminate: siren → volume → wallpaper → tamper (controller), then the keep-awake guard.
    func shutdown() {
        guard !didShutdown else { return }
        selfieTask?.cancel()
        controller?.shutdown()
        siren.shutdown()
        didShutdown = true
        if keepAwakeStarted || keepAwakeBusy || keepAwake.isActive() {
            releaseKeepAwake(reason: "quit")
        }
        stopKeepAwakeWatch()
        keepAwakeConfirm?.cancel()
        monitor?.stop()
        tamper.setMonitoring(false, at: MonotonicClock.now())
        idleSleep.set(false, reason: "quit")
    }
}

/// SlapAudio's SystemOutputVolume behind the controller's seam (SlapSecurity does not depend on SlapAudio), plus the
/// output-device watch (OutputDeviceObserver, read-only CoreAudio listeners) the controller uses while it needs it.
final class SystemVolumeAdapter: SystemVolumeOverriding, OutputDeviceWatching {
    private var observer: OutputDeviceObserver?

    func snapshot() -> VolumeRecord? {
        SystemOutputVolume.current().map {
            VolumeRecord(deviceUID: $0.deviceUID, volume: $0.volume, muted: $0.muted, channelVolumes: $0.channelVolumes)
        }
    }

    func override() throws {
        _ = try SystemOutputVolume.overrideForAlarm()
    }

    /// restore() checks the HAL's settability itself; a device that is not connected throws
    /// VolumeRestoreError.deviceNotFound (the controller keeps its original journaled).
    func restore(_ record: VolumeRecord) throws {
        do {
            try SystemOutputVolume.restore(OutputVolumeState(deviceUID: record.deviceUID, volume: record.volume,
                                                             muted: record.muted, volumeSettable: true,
                                                             channelVolumes: record.channelVolumes))
        } catch SystemOutputVolumeError.deviceNotFound {
            throw VolumeRestoreError.deviceNotFound(record.deviceUID)
        }
    }

    func startWatchingOutputDevices(_ onChange: @escaping @MainActor @Sendable () -> Void) -> Bool {
        observer?.invalidate()
        let o = OutputDeviceObserver(onChange: AppController.onMain { onChange() })
        observer = o.isObserving ? o : nil
        return observer != nil
    }

    func stopWatchingOutputDevices() {
        observer?.invalidate()
        observer = nil
    }
}

/// KeepAwakeGuard's calls behind one seam (AntiTheftCoordinator.keepAwake).
@MainActor
struct KeepAwakeBackend {
    /// Why enable / repair are refused in this run (nil = allowed).
    var refusal: () -> String?
    var enable: () async throws -> Void
    var disable: () -> Void
    var isActive: () -> Bool
    /// IOPMrootDomain SleepDisabled (read-only), nil if unreadable.
    var sleepDisabled: () -> Bool?
    var needsRepair: (_ journalKeepAwakeActive: Bool) -> Bool
    var repair: () async throws -> Void

    static func live(environment: AppEnvironment) -> KeepAwakeBackend {
        KeepAwakeBackend(refusal: { AntiTheftCoordinator.promptRefusal(environment) },
                         enable: { try await KeepAwakeGuard.enable() },
                         disable: { KeepAwakeGuard.disable() },
                         isActive: { KeepAwakeGuard.isActive },
                         sleepDisabled: { KeepAwakeGuard.sleepDisabled() },
                         needsRepair: { KeepAwakeGuard.needsRepair(journalKeepAwakeActive: $0) },
                         repair: { try await KeepAwakeGuard.repairAfterReboot() })
    }
}

/// The alarm siren (AlarmSoundOutput): a loop on the SoundEngine's "siren" voice. Main actor (the controller's).
@MainActor
final class SirenPlayer: @preconcurrency AlarmSoundOutput {
    /// Loop gain per level 1…4 (× the group gain): "everyone else just makes it louder". Never × the slap master
    /// volume: a menu volume of 0 % must not silence the alarm (the system output is raised separately).
    nonisolated static let levelGains: [Double] = [0.7, 0.8, 0.9, 1.0]
    /// 測試警笛 plays this long at level 1.
    nonisolated static let testSeconds = 3.0

    nonisolated static func gain(level: Int, groupGain: Double) -> Float {
        let i = min(max(level, 1), levelGains.count) - 1
        let g = levelGains[i] * max(0, groupGain.isFinite ? groupGain : 1)
        return Float(min(max(g.isFinite ? g : 0, 0), 1))
    }

    var settings: SlapperSettings
    private let sound: (any SoundOutput)?
    private let resolvers: ResolverBox
    private let hub: EventHub?
    private let tamper: TamperPipeline?
    private let muted: Bool
    private let log: LineLogger

    private struct Playing {
        var url: URL
        var label: String
        var groupGain: Double
        var level: Int
        var test: Bool
    }
    private var playing: Playing?
    private var testStop: DispatchWorkItem?

    init(sound: (any SoundOutput)?, resolvers: ResolverBox, hub: EventHub?, tamper: TamperPipeline?, settings: SlapperSettings,
         muted: Bool, log: LineLogger) {
        self.sound = sound
        self.resolvers = resolvers
        self.hub = hub
        self.tamper = tamper
        self.settings = settings
        self.muted = muted
        self.log = log
    }

    var isSounding: Bool { playing != nil }

    func startSiren(level: Int) {
        cancelTest()
        start(level: level, test: false)
    }

    func setSirenLevel(_ level: Int) {
        guard var p = playing else { return }
        p.level = level
        playing = p
        let g = Self.gain(level: level, groupGain: p.groupGain)
        if !muted { sound?.updateLoop(.siren, gain: g, rate: 1, ramp: 0.25) }
        log.log(String(format: "siren level %d gain=%.2f output=%@", level, Double(g), muted ? "muted" : "played"))
    }

    func stopSiren() {
        cancelTest()
        stop(why: "stopSiren")
    }

    func playCue(_ key: String) {
        hub?.playAlarmCue(key)
    }

    /// Siren settings changed while sounding: same level, the new sound.
    func refresh() {
        guard let p = playing, !p.test else { return }
        start(level: p.level, test: false)
    }

    /// 測試警笛 (Settings › 防盜, after the inline confirmation): level 1 for testSeconds at the alarm's own gain, so
    /// the owner hears what an intruder would (the system volume is never touched by a test).
    func test() {
        guard playing == nil else {
            log.log("siren test ignored: a siren is already playing")
            return
        }
        start(level: 1, test: true)
        guard playing != nil else { return }
        let item = DispatchWorkItem(block: AppController.onMain { [weak self] in
            guard let self, self.playing?.test == true else { return }
            self.testStop = nil
            self.stop(why: "test over")
        })
        testStop = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.testSeconds, execute: item)
    }

    func shutdown() {
        cancelTest()
        stop(why: "shutdown")
    }

    private func start(level: Int, test: Bool) {
        let slot = EventSlot.siren(settings.antiTheft)
        guard let resolver = resolvers.current, let r = slot.resolve(resolver), let url = r.urls.last else {
            log.log("siren: nothing resolved for key=\(slot.defaultKey) pack=\(slot.modePackID) (the alarm stays silent)")
            if !test { tamper?.setSirenActive(true) }
            return
        }
        let groupGain = r.group.gain ?? 1
        let label = "\(r.packID)/\(url.lastPathComponent)"
        let g = Self.gain(level: level, groupGain: groupGain)
        if !muted { sound?.startLoop(.siren, url: url, gain: g, rate: 1, fadeIn: 0.15) }
        playing = Playing(url: url, label: label, groupGain: groupGain, level: level, test: test)
        if !test { tamper?.setSirenActive(true) }
        log.log(String(format: "siren loop start%@ file=%@ key=%@ level=%d gain=%.2f output=%@", test ? " (test)" : "", label,
                       r.groupKey, level, Double(g), muted ? "muted" : "played"))
    }

    private func stop(why: String) {
        tamper?.setSirenActive(false)
        guard let p = playing else { return }
        playing = nil
        if !muted { sound?.stopLoop(.siren, fadeOut: 0.3) }
        log.log("siren loop stop (\(why)) file=\(p.label) last level=\(p.level)")
    }

    private func cancelTest() {
        testStop?.cancel()
        testStop = nil
        if playing?.test == true { stop(why: "test cancelled") }
    }
}
