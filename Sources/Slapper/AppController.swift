// AppController.swift — lifecycle and wiring: AccelerometerService → SlapPipeline → SoundEngine → SlapperModel,
// plus the pack index (PackService), the combo flash (ScreenFlashController) and the debug injectors.
// Phase B: the EventHub ("slapper.events") with the shared EventArbiter, and the Lid / USB / Power coordinators
// (Coordinators/); EnergyPolicy decides which sensors run and how fast.
// Phase C: the AntiTheftCoordinator (lock monitor, AntiTheftController + journal, siren, volume, wallpaper, selfies,
// keep-awake; recovery of a stale journal at launch) and the VisualCoordinator (Motion Cues, Lid Effects); the
// accelerometer and hinge streams reach them through the taps in SensorTaps.swift. Quit order
// (applicationWillTerminate): siren → system volume → wallpaper → keep-awake guard → overlays → the listeners →
// the accelerometer (M1).
//
// Sensor safety (M1, unchanged):
//   - The accelerometer is only woken while something needs it; with nothing needing it, it is stopped (saves
//     battery). The demand is EnergyPolicy.accel (Slap Mode — unless the lid is closed and the Mac will sleep —,
//     the onboarding slap test; phase C: anti-theft, Motion Cues); it is applied only through startSensor / stopSensor /
//     AccelerometerService.setInterval below. Sleep is left to M1: the sensor is off while the Mac sleeps and the
//     service re-wakes it on didWake, so willSleep / didWake do not start or stop it.
//   - Before every wake write (start, watchdog re-wake, system wake) the service calls onBeforeWake on its
//     own queue, which makes sure a SensorSentinel child process is live with the current restore value;
//     if none can be started the wake is vetoed. The sentinel restores the sensor if this process dies
//     without a clean stop, and SensorSentinel respawns it if it is killed on its own. A clean stop
//     (no demand, quit) dismisses it. The model mirrors it through SensorSentinel.onChange.
//   - applicationWillTerminate (also reached from SIGTERM/SIGINT/SIGHUP via NSApp.terminate) stops the
//     sensor synchronously, dismisses the sentinel and shuts the audio engine down.
//   - An owner marker (SensorOwnerMarker) lets the next launch restore a sensor that the app and its
//     sentinel both left awake (e.g. `killall -9 Slapper`) before our own start() measures it. A stale
//     marker is deleted only once that restore has succeeded, and quitting waits for it.
//   - SLAPPER_NO_SENSORS=1: no AccelerometerService, no orphan check, no sentinel, no lid angle sensor, no USB or
//     power monitors — nothing touches IOKit; scripted events (SLAPPER_DEBUG_EVENTS) take the same paths.
// Lid angle sensor, USB and power sources: read-only (SlapHardware); EnergyPolicy.lid starts / re-rates / stops
// the las; the USB monitor runs while USB Moaner or Slap Mode (plug-jolt guard) is on; the power monitors
// always run (sleep/wake for the arbiter, AC / Low Power Mode / clamshell for EnergyPolicy).
// Audio safety: SLAPPER_MUTE=1 sets the engine's master volume to 0 before anything can play (the engine also
// forces its mixer to 0), and the pipeline then plays nothing at all (planned sounds are only logged).
import AppKit
import Foundation
import SwiftUI
import SlapCore
@preconcurrency import SlapHardware
@preconcurrency import SlapAudio
@preconcurrency import SlapVisual
@preconcurrency import SlapSecurity

/// Owns the long-lived objects shared by the AppDelegate and the SwiftUI scenes.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let environment: AppEnvironment
    let model: SlapperModel
    let controller: AppController
    let loginItem: LoginItemController
    /// Where settings and the counter are stored ("standard defaults", "suite …", "in-memory store …").
    let storeDescription: String

    private init() {
        let env = AppEnvironment()
        environment = env
        let (store, description) = env.makeStore(bundleIdentifier: Bundle.main.bundleIdentifier)
        storeDescription = description
        model = SlapperModel(store: store, muted: env.muted, logFileURL: appLog.fileURL)
        controller = AppController(model: model, environment: env, storeDescription: description, log: appLog)
        loginItem = LoginItemController()
    }
}

@MainActor
final class AppController: SlapperModelHandler, PhaseCModelHandler {
    /// After a preview of a pack that is not the selected one, its decoded clips are dropped this much later.
    static let previewTrimDelay = 20.0
    /// Decoded-audio ceiling of the engine (LRU release above it): the slap pack's preload budget plus room for
    /// previews and clips decoded on first play.
    static let audioCacheLimitBytes = 128 * 1_000_000

    let model: SlapperModel
    let environment: AppEnvironment
    private let storeDescription: String
    private let log: LineLogger
    private var sound: SoundEngine?
    private var accel: AccelerometerService?
    private var pipeline: SlapPipeline?
    private var packService: PackService?
    private var flash: ScreenFlashController?
    // Phase B
    private let ids = EventIDs()
    private let resolvers = ResolverBox()
    private let lidMotion = LidMotionMailbox()
    private var arbiter: SharedArbiter?
    private var hub: EventHub?
    private var lid: LidCoordinator?
    private var lidService: LidAngleService?
    private var usb: USBCoordinator?
    private var power: PowerCoordinator?
    // Phase C
    private var tamper: TamperPipeline?
    private var motionTap: MotionSampleTap?
    private let lidAngles = LidAngleMailbox()
    private var scriptedAccel: ScriptedAccelerometer?
    private var antiTheft: AntiTheftCoordinator?
    private var visual: VisualCoordinator?
    /// EnergyPolicy inputs (main actor mirror of the power / lid queues).
    private var system = SystemContext()
    /// The clamshell state (registry at launch, then the clamshell messages). EnergyPolicy's "lid closed" uses
    /// only this: an las-based "closed" would stop the las itself (Slap Mode's lid guard is then its only
    /// consumer) and nothing but a clamshell message could restart it.
    private var clamshellClosed = false
    /// AppleClamshellCausesSleep / message bit1: closing sleeps the Mac (no external display). In clamshell mode
    /// (closed, no sleep) Slap Mode keeps the accelerometer: §12 drops it only when the lid is closed and the Mac
    /// will sleep.
    private var clamshellCausesSleep = false
    /// las present (registry match at launch; false with SLAPPER_NO_SENSORS).
    private var lidAvailable = false
    private var appliedLid: (running: Bool, hz: Double)?
    private var usbMonitoring = false
    private var lastEnergyLine: String?
    private var lastMenuLabelLog = -Double.infinity
    private var serviceIntervalUS = 0
    /// True between our accel.start() and accel.stop(): the sensor may be awake because of us.
    private var sensorRunning = false
    private var launched = false
    private var didShutdown = false
    private var signalSources: [DispatchSourceSignal] = []
    private var pendingSettingsLog: (base: SlapperSettings, item: DispatchWorkItem)?
    /// Orphan detection (see SensorOwnerMarker): checked once, before our first wake.
    private let markerURL: URL
    private var orphanChecked = false
    private var orphanRestorePending = false
    private var loggedSentinelPID: pid_t?
    private var markerWritten = false
    private var markerRestoreUS: Int32?
    // Packs
    private var currentPack: (id: String, pack: SoundPack)?
    private var packGeneration = 0
    private var previewTrim: DispatchWorkItem?
    private var importsInFlight = 0
    // UI and debug
    private var openWindowAction: OpenWindowAction?
    private var openSettingsAction: OpenSettingsAction?
    private var onboardingDecided = false
    private var lastMenuLabel: String?
    private var debugTimers: [DispatchSourceTimer] = []
    /// Check runs only (SLAPPER_DEFAULTS_SUITE): undo AppKit's window-frame writes to the app's real domain.
    private let standardDefaultsGuard: StandardDefaultsGuard?

    init(model: SlapperModel, environment: AppEnvironment, storeDescription: String, log: LineLogger) {
        self.model = model
        self.environment = environment
        self.storeDescription = storeDescription
        self.log = log
        markerURL = SensorOwnerMarker.defaultURL(applicationSupport: environment.applicationSupport)
        standardDefaultsGuard = StandardDefaultsGuard(environment: environment, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    /// Decoded-audio cache (Settings › 關於／除錯).
    var cachedAudioBytes: Int { sound?.cachedBytes ?? 0 }

    // MARK: - Lifecycle

    /// SIGTERM/SIGINT/SIGHUP → NSApp.terminate, so applicationWillTerminate restores the sensor.
    /// (Default dispositions would kill the process without running it.)
    func installSignalHandlers() {
        guard signalSources.isEmpty else { return }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler(handler: Self.onMain { [weak self] in self?.handleSignal(sig) })
            source.resume()
            signalSources.append(source)
        }
    }

    func launch() {
        guard !launched else { return }
        launched = true
        installSignalHandlers()          // idempotent; normally already done in applicationWillFinishLaunching
        HardwareLog.handler = Self.hardwareLogHandler(log)   // wake/restore results, sentinel pid → slapper.log
        let env = environment
        let settings = model.settings
        let info = Bundle.main.infoDictionary ?? [:]
        log.log("=== Slapper \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?")) launch pid=\(getpid()) bundle=\(Bundle.main.bundlePath)")
        log.log("environment muted=\(env.muted) noSensors=\(env.noSensors) skipOnboarding=\(env.skipOnboarding) flashDryRun=\(env.flashDryRun) store=\(storeDescription) support=\(env.applicationSupport.path)\(env.supportOverridden ? " (SLAPPER_SUPPORT_DIR)" : "")")
        log.log("environment (phase C) safeMode=\(env.safeMode) systemChanges=\(SystemChangePolicy.disabledReason.map { "no-op (\($0))" } ?? "enabled") systemDryRun=\(env.systemDryRun) selfieDryRun=\(env.selfieDryRun) motionCuesDryRun=\(env.motionCuesDryRun) lidEffectsDryRun=\(env.lidEffectsDryRun) restoreJournal=\(RestoreJournalStore.defaultURL().path) intruderPhotos=\(IntruderCamera.defaultDirectory().path)")
        log.log("settings (phase C) \(Self.describePhaseC(settings))")
        if model.migratedFromV1 {
            log.log("settings migrated from v1 (\(model.migratedFromM1Defaults ? "no settings.v1 document, slapCount present: M1 defaults" : "settings.v1 kept")): slap.enabled=\(settings.slap.enabled) slap.packID=\(settings.slap.packID) slap.sensitivity=\(Self.num(settings.slap.sensitivity)) slap.cooldown=\(Self.num(settings.slap.cooldown)) general.masterVolume=\(Self.num(settings.general.masterVolume)) onboardingCompletedVersion=\(settings.general.onboardingCompletedVersion)")
        }
        log.log("settings \(Self.describe(settings)) lifetimeSlaps=\(model.lifetimeSlaps) log=\(log.fileURL.path)")
        armAutoQuit()

        if env.muted {
            model.setNotice(AppNotice(id: "muted", kind: .info, text: "靜音中：這次啟動不會發出任何聲音。"))
        }
        if env.noSensors {
            model.setNotice(AppNotice(id: "no-sensors", kind: .info,
                                      text: "測試模式：感測器已停用，不會偵測拍打和動作。"))
        }

        let engine = SoundEngine()
        engine.masterVolume = env.muted ? 0 : 1      // master is applied per request (SlapPlanner)
        engine.idleSuspendSeconds = settings.advanced.audioIdleSuspendOnBattery
        engine.cacheLimitBytes = Self.audioCacheLimitBytes
        sound = engine

        let flash = env.flashDryRun ? ScreenFlashController.dryRun() : ScreenFlashController()
        flash.userStrength = settings.slap.comboFlashStrength
        self.flash = flash

        let arbiter = SharedArbiter(config: ArbiterConfig(settings: settings.advanced), launchedAt: MonotonicClock.now())
        self.arbiter = arbiter
        let queue: DispatchQueue
        var service: AccelerometerService?
        if env.noSensors {
            queue = DispatchQueue(label: "slapper.pipeline", qos: .userInteractive)
            log.log("sensors disabled by SLAPPER_NO_SENSORS: no accelerometer, no sentinel, no lid angle sensor, no USB or power monitors; injected events only")
        } else {
            let s = AccelerometerService(intervalUS: Int32(settings.advanced.reportIntervalUS))
            serviceIntervalUS = settings.advanced.reportIntervalUS
            queue = s.queue
            service = s
        }
        let tamper = TamperPipeline(config: TamperConfig(settings: settings.antiTheft),
                                    onTamper: Self.tamperSink { [weak self] reason, t in
                                        self?.antiTheft?.tamperDetected(reason, at: t)
                                    })
        self.tamper = tamper
        let motionTap = MotionSampleTap(onBatch: Self.mainBatch { [weak self] batch in self?.visual?.motionSamples(batch) })
        self.motionTap = motionTap
        let pipeline = SlapPipeline(queue: queue, sound: engine,
                                    config: PipelineConfig(settings: settings, muted: env.muted),
                                    log: log, arbiter: arbiter, ids: ids, lidMotion: lidMotion,
                                    tamper: tamper, motionTap: motionTap,
                                    hidIdle: Self.hidIdleSource(noSensors: env.noSensors),
                                    onOutcome: Self.onMainAsync { [weak self] outcome in self?.handleOutcome(outcome) },
                                    onFlash: Self.onMainAsync { [weak self] intent in self?.showFlash(intent) })
        self.pipeline = pipeline
        launchEventModes(settings: settings, engine: engine, arbiter: arbiter)
        if let service {
            pipeline.attach(to: service)
            service.onStateChange = Self.onMain { [weak self] state in self?.handleState(state) }
            service.onBeforeWake = Self.sentinelGuard(log: log)
            SensorSentinel.onChange = Self.onMain { [weak self] in self?.syncSentinelModel() }
            accel = service
        }
        model.onSettingsChange = { [weak self] new, old in self?.settingsChanged(new: new, old: old) }
        model.handler = self
        model.phaseC = self
        launchPhaseC(engine: engine, arbiter: arbiter, tamper: tamper, motionTap: motionTap)

        let support = env.applicationSupport
        packService = PackService(roots: PackLibrary.defaultRoots(environment: env.raw,
                                                                  bundleResourceURL: Bundle.main.resourceURL,
                                                                  applicationSupport: support),
                                  userRoot: PackLibrary.userPacksDirectory(applicationSupport: support),
                                  sound: engine)
        rescanPacks(thenLoad: true, reason: "launch")

        if let service {
            // Also when nothing needs the sensor: one our previous run left awake must not keep streaming.
            checkForOrphan(service)      // queued on the service queue, so it runs before any start()
        }
        updateEnergy(reason: "launch")
        if !env.noSensors, !sensorRunning {
            log.log("sensor not started: no consumer (\(Self.describeAccelDemand(settings)))")
        }
        armDebugToggles()
        armDebugEvents()
        armDebugActions()
        logMenuLabelIfChanged()
        logWindows(after: 2)
    }

    /// Idempotent; called from applicationWillTerminate (and the signal fallback).
    func shutdown(reason: String) {
        guard !didShutdown else { return }
        didShutdown = true
        log.log("shutdown (\(reason))")
        for t in debugTimers { t.cancel() }
        debugTimers.removeAll()
        // Phase C first: siren → system volume → wallpaper → keep-awake guard (AntiTheftCoordinator.shutdown),
        // then the overlays; the M1 sensor restore stays last.
        antiTheft?.shutdown()
        visual?.shutdown()
        scriptedAccel?.stop()
        flash?.cancel()
        sound?.cancelDelayed(channel: nil)
        // Phase B listeners (read-only): stop them before the accelerometer's synchronous restore.
        lid?.shutdown()
        if let lidService {
            lidService.stop()
            log.log("lid sensor stopped (\(Self.describe(lidService.stats)))")
        }
        if usbMonitoring { usb?.setMonitoring(false) }
        usb?.shutdown()
        power?.stop()
        if sensorRunning, let accel {
            sensorRunning = false
            pipeline?.setActive(false)
            accel.stop()                 // also runs after a still-queued orphan restore (same queue)
            log.log("sensor stopped and restored (\(model.stats.samples) samples, \(Int(model.stats.rateHz.rounded())) Hz)")
        } else if orphanRestorePending, let accel {
            accel.queue.sync {}          // let the queued orphan restore finish before the process exits
            log.log("waited for the orphan restore")
        }
        removeMarker()
        if accel != nil { dismissSentinel() }
        sound?.shutdown()
        if let guardDefaults = standardDefaultsGuard {
            let undo = guardDefaults.restore()
            func list(_ keys: [String]) -> String { keys.isEmpty ? "none" : keys.joined(separator: ", ") }
            log.log("check run: UI-state keys this run wrote in \(guardDefaults.domain): removed \(list(undo.removed)); restored \(list(undo.restored)); left alone (changed since by another process) \(list(undo.keptForeign))")
        }
        log.log("shutdown complete")
    }

    /// Opening Slapper again while it runs (double-click in Finder, `open`, Spotlight): there is no Dock window to
    /// show, so open Settings instead of doing nothing (AppDelegate.applicationShouldHandleReopen).
    func openSettingsFromReopen() {
        guard let openSettingsAction else {
            log.log("reopen: settings not available yet (menu-bar item not shown yet)")
            return
        }
        log.log("reopen: opening settings")
        WindowPresenter.openSettings(openSettingsAction)
    }

    /// The MenuBarExtra label appeared (first scene content at launch): remember openWindow for later and open
    /// the onboarding window on a first launch (OnboardingFlow.shouldShow; SLAPPER_SKIP_ONBOARDING=1 never).
    func menuBarLabelAppeared(openWindow: OpenWindowAction, openSettings: OpenSettingsAction) {
        openWindowAction = openWindow
        openSettingsAction = openSettings
        guard !onboardingDecided else { return }
        onboardingDecided = true
        let settings = model.settings
        if OnboardingFlow.shouldShow(settings: settings, environment: environment.raw) {
            log.log("onboarding: opening the welcome window (completed version \(settings.general.onboardingCompletedVersion) < \(OnboardingFlow.currentVersion))")
            DispatchQueue.main.async(execute: Self.onMain { [weak self] in
                if let open = self?.openWindowAction { WindowPresenter.openOnboarding(open) }
            })
        } else if environment.skipOnboarding {
            log.log("onboarding: skipped by SLAPPER_SKIP_ONBOARDING")
        } else {
            log.log("onboarding: not needed (completed version \(settings.general.onboardingCompletedVersion))")
        }
    }

    // MARK: - SlapperModelHandler

    func modelRescanPacks() {
        rescanPacks(thenLoad: true, reason: "rescan")
    }

    func modelImportPacks(_ urls: [URL], suggestedName: String) {
        guard let packService else { return }
        importsInFlight += 1
        model.importStatus = "匯入中…（\(urls.count) 個項目）"
        log.log("import requested items=\(urls.count) name=\"\(suggestedName)\" first=\(urls.first?.path ?? "-")")
        let done = Self.onMainAsync { [weak self] (outcome: PackImportOutcome) in self?.importFinished(outcome) }
        packService.queue.async { done(packService.importPacks(urls, suggestedName: suggestedName)) }
    }

    func modelRemovePack(id: String) {
        guard let packService else { return }
        log.log("remove requested pack=\(id)")
        let done = Self.onMainAsync { [weak self] (result: Result<PackIndexSnapshot, PackServiceError>) in
            self?.removeFinished(id: id, result)
        }
        packService.queue.async { done(packService.removePack(id: id)) }
    }

    func modelPreviewSlapPack(id: String) {
        guard let packService, let pipeline else { return }
        let settings = model.settings
        let activeID = currentPack?.id
        log.log("preview requested pack=\(id)\(environment.muted ? " (muted: logged, not played)" : "")")
        let trim = Self.onMainAsync { [weak self] (_: Bool) in self?.scheduleCacheTrim() }
        let log = self.log
        packService.queue.async {
            switch packService.previewPlan(id: id, settings: settings) {
            case .success(let plan):
                pipeline.playPreview(plan, packID: id)
                if id != activeID { trim(true) }
            case .failure(let error):
                log.log("preview pack=\(id) failed: \(error.text)")
            }
        }
    }

    func modelSlapTestChanged(running: Bool) {
        pipeline?.setSlapTest(running)
        log.log(running ? "slap test started" : "slap test stopped (hits=\(model.slapTest.detectedHits))")
        updateEnergy(reason: running ? "slap test started" : "slap test stopped")
    }

    func modelCounterReset(lifetimeBefore: Int, sessionBefore: Int) {
        log.log("slap count reset (lifetime was \(lifetimeBefore), session \(sessionBefore))")
        logMenuLabelIfChanged()
    }

    func modelSettingsReset(includingCounter: Bool) {
        flushSettingsLog()
        log.log("all settings reset to defaults (onboarding state kept, counter \(includingCounter ? "cleared" : "kept")): \(Self.describe(model.settings))")
    }

    func modelOnboardingFinished(intent: OnboardingIntent) {
        log.log("onboarding finished intent=\(intent.rawValue) slap.enabled=\(model.settings.slap.enabled) antiTheft.enabled=\(model.settings.antiTheft.enabled) completedVersion=\(model.settings.general.onboardingCompletedVersion)")
    }

    func modelPreview(_ ref: SoundRef, defaultKey: String, modePackID: String) {
        log.log("preview requested slot key=\(defaultKey) ref=\(EventHub.describe(ref, mode: modePackID))\(environment.muted ? " (muted: logged, not played)" : "")")
        hub?.preview(ref, defaultKey: defaultKey, modePackID: modePackID)
    }

    // MARK: - Pipeline results

    private func handleOutcome(_ outcome: PipelineOutcome) {
        model.apply(outcome)
        switch outcome {
        case .accepted:
            logMenuLabelIfChanged()
        case .slapTestHit(let peakG):
            if model.slapTest.running {
                log.log(String(format: "slap test hit #%d peak=%.3fg", model.slapTest.detectedHits, peakG))
            }
        default:
            break
        }
    }

    private func showFlash(_ intent: FlashIntent) {
        guard let flash, model.settings.slap.comboFlash, !didShutdown else { return }
        let opacity = flash.flash(intent)
        let note = opacity > 0 ? (environment.flashDryRun ? " (dry run: no window)" : "") : " (dropped: rate limit or no screen)"
        log.log(String(format: "flash opacity=%.3f tier=%d strength=%.2f user=%.2f", opacity, intent.tier, intent.strength,
                       flash.userStrength) + note)
    }

    // MARK: - Packs

    private func rescanPacks(thenLoad: Bool, reason: String) {
        guard let packService else { return }
        let done = Self.onMainAsync { [weak self] (index: PackIndexSnapshot) in
            guard let self else { return }
            self.publish(index, reason: reason)
            if thenLoad { self.loadSlapPack(reason: reason) }
            self.refreshEventSounds(rescanned: true, reason: reason)
        }
        packService.queue.async { done(packService.rescan()) }
    }

    private func publish(_ index: PackIndexSnapshot, reason: String) {
        if model.packs != index.summaries { model.packs = index.summaries }
        if model.packIssues != index.issues { model.packIssues = index.issues }
        log.log("packs scanned (\(reason)): \(index.summaries.count) packs [\(index.summaries.map(\.id).joined(separator: ","))], \(index.issues.count) issues")
        for issue in index.issues { log.log("pack issue \(issue.directory.lastPathComponent): \(issue.message)") }
        if index.issues.isEmpty {
            model.removeNotice(id: "pack-issues")
        } else {
            model.setNotice(AppNotice(id: "pack-issues", kind: .warning, text: "\(index.issues.count) 個音效包無法載入。",
                                      action: .showPacksSettings))
        }
    }

    /// Loads settings.slap.packID (with fallbacks) on the pack queue; the latest request wins.
    private func loadSlapPack(reason: String) {
        guard let packService else { return }
        packGeneration += 1
        let generation = packGeneration
        let requested = model.settings.slap.packID
        let done = Self.onMainAsync { [weak self] (load: SlapPackLoad) in
            self?.slapPackLoaded(load, generation: generation, reason: reason)
        }
        packService.queue.async { done(packService.loadSlapPack(requested)) }
    }

    private func slapPackLoaded(_ load: SlapPackLoad, generation: Int, reason: String) {
        guard generation == packGeneration, !didShutdown else { return }
        guard let id = load.id, let pack = load.pack else {
            currentPack = nil
            pipeline?.setPlanner(pack: nil, packID: nil, options: nil)
            log.log("pack load failed (\(reason)) requested=\(load.requested): \(load.failure ?? "?")")
            model.setNotice(AppNotice(id: "pack", kind: .error, text: "沒有可用的拍打音效包，拍打不會出聲。",
                                      action: .showPacksSettings))
            return
        }
        currentPack = (id, pack)
        let options = SlapPlannerOptions(settings: model.settings, packID: id, pack: pack)
        pipeline?.setPlanner(pack: pack, packID: id, options: options)
        let budget = load.decodedFiles < load.totalFiles
            ? " (preload budget: \(load.totalFiles - load.decodedFiles) clips decode when first played)" : ""
        log.log("pack loaded id=\(id) name=\(load.name ?? pack.manifest.name) files=\(load.decodedFiles)/\(load.totalFiles)\(budget) mode=\(options.playMode.rawValue) cachedBytes=\(load.cachedBytes) requested=\(load.requested) (\(reason)) dir=\(pack.directory.path)")
        if id != load.requested {
            model.setNotice(AppNotice(id: "pack", kind: .warning,
                                      text: "找不到可用的音效包「\(load.requested)」，暫時改用「\(load.name ?? id)」。",
                                      action: .showPacksSettings))
        } else {
            model.removeNotice(id: "pack")
        }
        if let problem = load.preloadProblem {
            log.log("pack '\(id)' preload error: \(problem)")
            model.setNotice(AppNotice(id: "pack-preload", kind: .warning, text: "「\(load.name ?? id)」有部分音效無法載入。",
                                      action: .openLogFolder))
        } else {
            model.removeNotice(id: "pack-preload")
        }
    }

    private func scheduleCacheTrim() {
        previewTrim?.cancel()
        guard let packService else { return }
        let log = self.log
        let item = DispatchWorkItem(block: Self.onMain { [weak self] in
            self?.previewTrim = nil
            packService.queue.async { log.log("audio cache trimmed after preview: \(packService.trimCache()) bytes") }
        })
        previewTrim = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewTrimDelay, execute: item)
    }

    private func importFinished(_ outcome: PackImportOutcome) {
        importsInFlight = max(0, importsInFlight - 1)
        switch outcome {
        case .imported(let plan, let result, let index):
            publish(index, reason: "import")
            refreshEventSounds(rescanned: true, reason: "import")
            let skipped = plan.skipped + result.failed
            var text = "已匯入「\(plan.name)」：\(result.written.count) 個音效"
            if let first = skipped.first {
                text += "，略過 \(skipped.count) 個（\(first.source.lastPathComponent)：\(first.reason)）"
            }
            text += "。可以在上面的清單選用。"
            model.importStatus = text
            log.log("import ok id=\(result.packID) name=\"\(plan.name)\" written=\(result.written.count) skipped=\(plan.skipped.count) failed=\(result.failed.count) groups=[\(plan.manifest.groups.keys.sorted().joined(separator: ","))] dir=\(result.directory.path)")
            for s in skipped { log.log("import skipped \(s.source.lastPathComponent): \(s.reason)") }
        case .failed(let plan, let error, let index):
            publish(index, reason: "import failed")
            model.importStatus = "匯入失敗：\(error)"
            log.log("import failed name=\"\(plan?.name ?? "-")\": \(error)")
        }
    }

    private func removeFinished(id: String, _ result: Result<PackIndexSnapshot, PackServiceError>) {
        switch result {
        case .success(let index):
            publish(index, reason: "remove")
            refreshEventSounds(rescanned: true, reason: "remove")
            log.log("pack removed (moved to the Trash) id=\(id)")
            if model.settings.slap.packID == id {
                model.update { $0.slap.packID = PackFormat.defaultSlapPackID }     // reloads through settingsChanged
            }
        case .failure(let error):
            log.log("remove pack=\(id) failed: \(error.text)")
            model.importStatus = "無法刪除：\(error.text)"
        }
    }

    // MARK: - Sensor

    /// EnergyPolicy (docs/ARCHITECTURE.md §5.1, §12), re-evaluated on every relevant change: the accelerometer
    /// through the M1 paths below (start / stop / setInterval only), the las rate, the USB monitor and the
    /// audio idle policy. Logged when the outcome changes.
    private func updateEnergy(reason: String) {
        let settings = model.settings
        var context = system
        context.slapTestActive = model.slapTest.running
        var accelContext = context
        accelContext.asleep = false          // M1 owns sleep: off while asleep, re-woken by the service on didWake
        accelContext.lidClosed = context.lidClosed && clamshellCausesSleep
        let accelReq = EnergyPolicy.accel(settings, accelContext)
        let lidReq = EnergyPolicy.lid(settings, context)
        pipeline?.setDetectorWanted(EnergyPolicy.slapDetectorRuns(settings, accelContext))
        let shown = environment.noSensors ? [] : accelReq.reasons
        if model.live.accelReasons != shown { model.live.accelReasons = shown }
        let line = "accelerometer \(accelReq.running ? "on \(accelReq.intervalUS)us" : "off") [\(accelReq.reasons.joined(separator: "、"))]; lid sensor \(lidReq.running ? "\(Self.num(lidReq.pollHz)) Hz" : "off") [\(lidReq.reasons.joined(separator: "、"))]\(environment.noSensors ? " (SLAPPER_NO_SENSORS: not applied to hardware)" : "")"
        if line != lastEnergyLine {
            lastEnergyLine = line
            log.log("energy (\(reason)): " + line)
        }
        applyLid(lidReq)
        applyUSBMonitoring(settings)
        visual?.update(settings: settings, context: context, reason: reason)
        let idle = EnergyPolicy.audioIdleSuspend(settings, onExternalPower: context.onExternalPower)
        if let sound, sound.idleSuspendSeconds != idle { sound.idleSuspendSeconds = idle }
        guard !environment.noSensors else { return }
        if accelReq.running {
            if !sensorRunning {
                startSensor(reason: reason, intervalUS: Int(accelReq.intervalUS))
            } else if Int(accelReq.intervalUS) != serviceIntervalUS, let accel {
                serviceIntervalUS = Int(accelReq.intervalUS)
                accel.setInterval(accelReq.intervalUS)
                log.log("sensor interval -> \(serviceIntervalUS)us (\(reason))")
            }
        } else {
            stopSensor(reason: reason)
        }
    }

    private func applyLid(_ req: LidRequirement) {
        guard let lid else { return }
        let running = req.running && (lidAvailable || environment.noSensors)
        if let applied = appliedLid, applied.running == running, applied.hz == req.pollHz { return }
        appliedLid = (running, req.pollHz)
        lid.setRequirement(running: running, pollHz: req.pollHz)
    }

    /// The USB monitor runs while USB Moaner is on, Slap Mode (a plug's jolt must be able to suppress the slap), or
    /// Anti-Theft with 插拔 USB 裝置時觸發 on (event-driven: no cost while nothing is plugged).
    nonisolated static func usbMonitoringReason(_ settings: SlapperSettings) -> String? {
        if settings.usb.enabled { return "USB Moaner" }
        if settings.antiTheft.enabled && settings.antiTheft.usbTriggers { return "Anti-Theft USB trigger" }
        if settings.slap.enabled { return "plug-jolt guard for Slap Mode" }
        return nil
    }

    private func applyUSBMonitoring(_ settings: SlapperSettings) {
        guard let usb, !environment.noSensors else { return }
        let reason = Self.usbMonitoringReason(settings)
        let want = reason != nil
        guard want != usbMonitoring else { return }
        usbMonitoring = want
        if want {
            let baseline = usb.setMonitoring(true) ?? []
            log.log("usb monitor on (\(reason ?? "")): baseline \(baseline.count) device(s), never an event")
        } else {
            usb.setMonitoring(false)
            log.log("usb monitor off (USB Moaner, Slap Mode and Anti-Theft's USB trigger off)")
        }
    }

    private func startSensor(reason: String, intervalUS interval: Int) {
        guard let accel, let pipeline, !sensorRunning else { return }
        pipeline.reset()
        pipeline.setActive(true)
        sensorRunning = true
        log.log("sensor start (\(reason)) interval=\(interval)us")
        writeMarker(restore: nil)        // restore value unknown until start() has measured it
        accel.start()
        if interval != serviceIntervalUS {
            serviceIntervalUS = interval
            accel.setInterval(Int32(serviceIntervalUS))
        }
        model.live.accel = accel.state
    }

    private func stopSensor(reason: String) {
        guard let accel, let pipeline, sensorRunning else { return }
        sensorRunning = false
        pipeline.setActive(false)        // late samples (already queued) must not count as slaps
        accel.stop()                     // synchronous restore (pre-existing rate, else ReportInterval=0)
        let st = model.stats
        log.log(String(format: "sensor stopped (%@) after %d samples, %.0f Hz, %d drops, %d gaps", reason, st.samples,
                       st.rateHz, st.drops, st.gaps))
        removeMarker()
        dismissSentinel()                // sensor already restored: the sentinel must not write again
        model.live.accel = accel.state
        model.stats = SensorStats()
        model.live.accelRateHz = 0
    }

    private func handleState(_ state: AccelState) {
        if !sensorRunning {
            switch state {
            case .starting, .streaming, .stalled:
                // Delivered asynchronously after our synchronous stop(): stale, the sensor is off by contract.
                log.log("ignoring stale sensor state after stop: \(Self.describe(state))")
                return
            case .stopped, .failed:
                break
            }
        }
        if state != model.live.accel { log.log("sensor state: \(Self.describe(state))") }
        model.live.accel = state
        if case .failed = state {
            // The raw reason (IOKit codes …) is in the log ("sensor state: failed …" above); the banner stays plain.
            model.setNotice(AppNotice(id: "sensor", kind: .error,
                                      text: "讀不到動作感測器。請結束 Slapper 再重新打開；還是不行的話，這台 Mac 可能不支援。",
                                      action: .openLogFolder))
        } else {
            model.removeNotice(id: "sensor")
        }
        syncSentinelModel()
        logMenuLabelIfChanged()
    }

    /// The service's onBeforeWake: before every wake write a sentinel must be live and know the current
    /// restore value; otherwise the wake is vetoed. Runs on the accelerometer queue, never on the main actor.
    nonisolated static func sentinelGuard(log: LineLogger) -> (Int32) -> Bool {
        return { restore in
            let ok = SensorSentinel.ensure(restoreIntervalUS: restore)
            if !ok { log.log("sentinel could not be started: the accelerometer is not woken") }
            return ok
        }
    }

    /// Mirrors SensorSentinel into the model, and its restore value into the owner marker. Runs on main
    /// after every sentinel change (spawn, update, dismiss, unexpected exit / respawn) and state change.
    private func syncSentinelModel() {
        let restore = SensorSentinel.restoreIntervalUS          // nil: none live
        let pid = SensorSentinel.pid
        let running = restore != nil
        if running != model.sentinelRunning || restore != model.sentinelRestoreUS || pid != loggedSentinelPID {
            log.log(running ? "sentinel live: pid \(pid.map { String($0) } ?? "?"), restore=\(restore ?? 0)us"
                            : "sentinel: none live")
            loggedSentinelPID = pid
        }
        model.sentinelRunning = running
        model.sentinelRestoreUS = restore
        // After a wake attempt the sentinel must be live; before it (measuring) there is none yet.
        let afterWake: Bool
        switch model.live.accel {
        case .streaming, .stalled, .failed: afterWake = true
        case .starting, .stopped: afterWake = false
        }
        if sensorRunning && afterWake && !running {
            model.setNotice(AppNotice(id: "sentinel", kind: .error, text: "背景安全程式沒有啟動，為了安全，先不開啟感測器。請結束 Slapper 再重新打開。",
                                      action: .openLogFolder))
        } else {
            model.removeNotice(id: "sentinel")
        }
        if sensorRunning, let restore, !markerWritten || markerRestoreUS != restore { writeMarker(restore: restore) }
    }

    private func dismissSentinel() {
        let live = SensorSentinel.pid != nil
        SensorSentinel.dismiss()
        if live { log.log("sentinel dismissed") }
        syncSentinelModel()
    }

    // MARK: - Orphan detection

    /// Once per launch (sensor needed or not), before our first wake: a marker left by a dead owner means the
    /// sensor may still be streaming for nobody (app and sentinel both killed). Restore what it recorded.
    private func checkForOrphan(_ accel: AccelerometerService) {
        guard !orphanChecked else { return }
        orphanChecked = true
        guard let marker = SensorOwnerMarker.load(from: markerURL) else {
            if SensorOwnerMarker.remove(at: markerURL) { log.log("orphan check: removed an unreadable owner marker") }
            return
        }
        if marker.pid == getpid() { return }
        if marker.ownerAlive {
            log.log("orphan check: owner pid \(marker.pid) is still running; not touching the sensor")
            return
        }
        log.log("orphan check: stale owner marker (pid \(marker.pid), restore=\(marker.restoreIntervalUS.map { "\($0)us" } ?? "unknown"))")
        // The marker stays until the restore below has run, so a quit or crash before that leaves it for the
        // next launch; shutdown() waits for this block (orphanRestorePending).
        orphanRestorePending = true
        accel.queue.async(execute: Self.orphanRestore(marker: marker, url: markerURL, log: log,
                                                      done: Self.onMain { [weak self] in self?.orphanRestorePending = false }))
    }

    /// Runs on the service queue ahead of start(), so start() measures the restored state. Deletes the stale
    /// marker once the sensor is known off or restored, and only if the file still is that marker (our own
    /// start may have replaced it meanwhile); a failed restore keeps it for the next launch.
    nonisolated static func orphanRestore(marker: SensorOwnerMarker, url: URL, log: LineLogger,
                                          done: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        return {
            defer { done() }
            let restoreUS = marker.restoreIntervalUS ?? 0
            let rate = AccelDriver.measuredStreamingRate(window: 0.4)
            var handled = true
            if rate < 1 {
                log.log("orphan check: sensor is off (the sentinel restored it); nothing to do")
            } else {
                let r = AccelDriver.restore(intervalUS: restoreUS)
                handled = r.allOK
                log.log(String(format: "orphan check: pid %d left the sensor streaming (%.0f events/s); restore ReportInterval=%d: %@",
                               marker.pid, rate, restoreUS, r.description))
            }
            if handled, SensorOwnerMarker.load(from: url) == marker {
                SensorOwnerMarker.remove(at: url)
                log.log("orphan check: stale owner marker removed")
            } else if !handled {
                log.log("orphan check: restore failed; keeping the stale marker for the next launch")
            }
        }
    }

    private func writeMarker(restore: Int32?) {
        do {
            try SensorOwnerMarker.current(restoreIntervalUS: restore).save(to: markerURL)
            markerWritten = true
            markerRestoreUS = restore
        } catch {
            log.log("owner marker write failed: \(error)")
        }
    }

    /// Removes the marker if it is ours (never another live instance's).
    private func removeMarker() {
        markerWritten = false
        markerRestoreUS = nil
        guard let m = SensorOwnerMarker.load(from: markerURL), m.pid == getpid() else { return }
        SensorOwnerMarker.remove(at: markerURL)
    }

    // MARK: - Phase C

    /// Anti-Theft (journal recovery first, then the controller and the lock monitor) and the visual effects.
    private func launchPhaseC(engine: SoundEngine, arbiter: SharedArbiter, tamper: TamperPipeline, motionTap: MotionSampleTap) {
        guard let hub else { return }
        let at = AntiTheftCoordinator(environment: environment, model: model, sound: engine, hub: hub, resolvers: resolvers,
                                      arbiter: arbiter, tamper: tamper, log: log,
                                      onPhase: { [weak self] phase in self?.antiTheftPhaseChanged(phase) },
                                      onLock: { [weak self] locked in self?.screenLockChanged(locked) })
        antiTheft = at
        at.launch()
        system.antiTheft = at.phase
        system.screenLocked = at.screenLocked
        visual = VisualCoordinator(environment: environment, model: model, log: log, motionTap: motionTap,
                                   lidAngles: lidAngles, previewCreak: { [weak self] in
                                       guard let self else { return }
                                       let s = self.model.settings
                                       self.model.preview(.pack(id: s.lid.creakPackID, key: EventKey.lidCreak),
                                                          defaultKey: EventKey.lidCreak, modePackID: s.lid.creakPackID)
                                   })
        if environment.noSensors, let pipeline {
            scriptedAccel = ScriptedAccelerometer(queue: pipeline.queue, log: log) { sample in pipeline.handle(sample) }
        }
    }

    private func antiTheftPhaseChanged(_ phase: AntiTheftPhase) {
        guard !didShutdown else { return }
        system.antiTheft = phase
        if phase == .alarming {
            // Alarm exclusivity (EventArbiter): everything but the alarm is suppressed from now on; lines and flashes
            // already scheduled are dropped too.
            sound?.cancelDelayed(channel: .announcer)
            flash?.cancel()
            log.log("alarm: arbiter alarm exclusivity on (slaps, USB, lid, charger sounds suppressed); waiting announcer lines and the combo flash cancelled")
        }
        updateEnergy(reason: "anti-theft \(phase.rawValue)")
        logMenuLabelIfChanged()
    }

    /// SLAPPER_DEBUG_EVENTS lowpower.on / lowpower.off (the next real power-source snapshot replaces it).
    private func scriptedLowPowerMode(_ on: Bool) {
        guard !didShutdown, system.lowPowerMode != on else { return }
        system.lowPowerMode = on
        updateEnergy(reason: on ? "Low Power Mode on (scripted)" : "Low Power Mode off (scripted)")
    }

    private func screenLockChanged(_ locked: Bool) {
        guard !didShutdown, system.screenLocked != locked else { return }
        system.screenLocked = locked
        updateEnergy(reason: locked ? "screen locked" : "screen unlocked")
    }

    // PhaseCModelHandler

    func modelArmAntiTheftNow() { antiTheft?.armNow() }
    func modelDisarmAntiTheft() async { await antiTheft?.disarm() }
    func modelRequestCameraAccess() async { await antiTheft?.requestCameraAccess() }
    func modelSetKeepAwake(_ on: Bool) async { await antiTheft?.setKeepAwake(on) }
    func modelRepairKeepAwake() async { await antiTheft?.repairKeepAwake() }
    func modelTestSiren() { antiTheft?.testSiren() }
    func modelRequestScreenRecording() { visual?.requestScreenRecording() }
    func modelRecenterMotionCues() { visual?.recenterMotionCues() }
    func modelPlayLidEffectPreview() { visual?.playLidEffectPreview() }
    func modelTestSelfie() async { await antiTheft?.testSelfie() }

    nonisolated static func describePhaseC(_ s: SlapperSettings) -> String {
        let a = s.antiTheft, m = s.motionCues, l = s.lidEffects
        return "antiTheft.enabled=\(a.enabled) armOnLock=\(a.armOnLock) delay=\(num(a.armingDelay))s sensitivity=\(num(a.sensitivity)) lid=\(a.lidTriggers) unplug=\(a.powerUnplugTriggers) usb=\(a.usbTriggers) siren=\(a.siren.rawValue) volumeOverride=\(a.overrideSystemVolume) escalate=\(a.escalateOnTouch) maxAlarm=\(num(a.maxAlarmSeconds))s wallpaper=\(a.swapWallpaper) selfie=\(a.selfieEnabled) keepAwake=\(a.keepAwakeLidClosed) motionCues.enabled=\(m.enabled) look=\(m.look.rawValue) motionCues.lowPower=\(m.runInLowPowerMode) lidEffects.enabled=\(l.enabled) style=\(l.style.rawValue) lidEffects.lowPower=\(l.runInLowPowerMode) usb.followSlapPack=\(s.usb.followSlapPack) usbModePack=\(s.usbModePackID)"
    }

    // MARK: - Event modes (phase B)

    /// EventHub + Lid / USB / Power coordinators. With SLAPPER_NO_SENSORS none of the hardware services exists
    /// (no IOKit at all); the coordinators still run for scripted events.
    private func launchEventModes(settings: SlapperSettings, engine: SoundEngine, arbiter: SharedArbiter) {
        let env = environment
        let hub = EventHub(settings: settings, sound: engine, resolvers: resolvers, arbiter: arbiter, ids: ids, log: log,
                           muted: env.muted, readsRegistry: !env.noSensors,
                           onAntiTheftTrigger: Self.tamperSink { [weak self] reason, _ in
                               self?.antiTheft?.externalTrigger(reason)
                           },
                           onUSB: Self.onMainAsync { [weak self] report in self?.handleUSBReport(report) })
        self.hub = hub
        if !env.noSensors {
            lidAvailable = LidAngleService.isPresent()
            if lidAvailable {
                lidService = LidAngleService()
            } else {
                model.live.lid = .unavailable
            }
            log.log("lid angle sensor (las): \(lidAvailable ? "present (read-only: GetReport polling)" : "not found on this Mac (lid features hidden)")")
        }
        let lid = LidCoordinator(service: lidService,
                                 queue: lidService?.queue ?? DispatchQueue(label: "slapper.lid.scripted", qos: .userInteractive),
                                 hub: hub, sound: engine, resolvers: resolvers, motion: lidMotion, settings: settings,
                                 log: log, muted: env.muted,
                                 wakeState: env.noSensors ? nil : Self.registryWakeState,
                                 onLive: Self.onMainAsync { [weak self] update in self?.handleLidLive(update) },
                                 onState: Self.onMainAsync { [weak self] state in self?.handleLidState(state) })
        self.lid = lid
        lid.attach(tamper: self.tamper, angles: lidAngles)
        let usb = USBCoordinator(monitor: env.noSensors ? nil : USBDeviceMonitor(), hub: hub, log: log)
        self.usb = usb
        let power = PowerCoordinator(sensors: !env.noSensors, hub: hub, lid: lid, usb: usb, log: log,
                                     onUpdate: Self.onMainAsync { [weak self] update in self?.handlePower(update) })
        self.power = power
        if let clamshell = power.start() {
            clamshellClosed = clamshell.closed
            clamshellCausesSleep = clamshell.causesSleep
            system.lidClosed = clamshell.closed
        }
        if !env.noSensors && !(power.systemPowerRegistered && power.powerSourceRegistered) {
            model.setNotice(AppNotice(id: "power", kind: .warning,
                                      text: "讀不到充電器和睡眠狀態，充電器音效暫時無法使用。",
                                      action: .openLogFolder))
        }
    }

    /// The open filter's registry inputs (read-only IOPMrootDomain reads, on the las queue).
    nonisolated static let registryWakeState: @Sendable () -> LidWakeState = {
        LidWakeState(capabilities: SystemPowerMonitor.systemCapabilities(),
                     clamshellClosed: SystemPowerMonitor.clamshellState()?.closed)
    }

    /// Rebuilds the event modes' resolver after a pack scan (manifests only), then keeps the files of the enabled
    /// event modes decoded. On the pack queue.
    private func refreshEventSounds(rescanned: Bool, reason: String) {
        guard let packService else { return }
        let settings = model.settings
        let resolvers = self.resolvers
        let log = self.log
        packService.queue.async {
            let resolver: SoundResolver
            if rescanned || resolvers.current == nil {
                resolver = SoundResolver(packs: packService.eventPacks())
                resolvers.set(resolver)
            } else {
                resolver = resolvers.current!
            }
            let urls = EventSoundDemand.urls(settings, resolver: resolver)
            let r = packService.setEventURLs(urls)
            log.log("event sounds (\(reason)): \(resolver.packs.count) packs indexed, \(EventSoundDemand.slots(settings).count) enabled slot(s), \(r.decoded)/\(r.total) files decoded\(r.problem.map { "; problem: \($0)" } ?? "")")
        }
    }

    private func handleLidLive(_ u: LidLiveUpdate) {
        guard !didShutdown else { return }
        let angle = u.angle.map { ($0 * 10).rounded() / 10 }
        let shown = Self.displayedLidAngle(shown: model.live.lidAngle, reading: angle)
        if model.live.lidAngle != shown { model.live.lidAngle = shown }
        if model.live.lidPhase != u.phase { model.live.lidPhase = u.phase }
        var changed = false
        if system.lidMoving != u.moving {
            system.lidMoving = u.moving
            changed = true
        }
        let below = { (a: Double?) in a.map { $0 < EnergyPolicy.lidTrackingBelowAngle } ?? false }
        if below(system.lidAngle) != below(angle) { changed = true }
        system.lidAngle = angle
        if changed { updateEnergy(reason: "lid") }
        visual?.lidMoved()
        logMenuLabelIfChanged()
    }

    /// The whole-degree angle the UI shows (menu bar, panel, 開合蓋 tab): it changes only once the reading is
    /// ≥ 0.75° away from the shown value, so a lid at rest near x.5° (report 7 noise ±0.05°) does not flip between
    /// two numbers; a moving lid still updates every 1°.
    nonisolated static let angleDisplayHysteresis = 0.75

    nonisolated static func displayedLidAngle(shown: Double?, reading: Double?) -> Double? {
        guard let reading, reading.isFinite else { return nil }
        let whole = reading.rounded()
        guard let shown, shown.isFinite, shown == shown.rounded() else { return whole }
        return abs(reading - shown) >= angleDisplayHysteresis ? whole : shown
    }

    private func handleLidState(_ state: LidServiceState) {
        guard !didShutdown, lidAvailable else { return }
        model.live.lid = state
        if case .failed(let why) = state {
            // The raw reason goes to the log only; the banner stays plain.
            if !model.notices.contains(where: { $0.id == "lid" }) { log.log("lid sensor failed: \(why)") }
            model.setNotice(AppNotice(id: "lid", kind: .warning, text: "讀不到蓋子角度，稍後會自動重試。", action: .openLogFolder))
        } else {
            model.removeNotice(id: "lid")
        }
    }

    private func handlePower(_ update: PowerUpdate) {
        guard !didShutdown else { return }
        switch update {
        case .snapshot(let snapshot):
            if model.live.power != snapshot { model.live.power = snapshot }
            guard system.onExternalPower != snapshot.onExternalPower || system.lowPowerMode != snapshot.lowPowerMode else { return }
            system.onExternalPower = snapshot.onExternalPower
            system.lowPowerMode = snapshot.lowPowerMode
            updateEnergy(reason: snapshot.onExternalPower ? "on AC" : "on battery")
        case .sleep(let asleep):
            system.asleep = asleep
            updateEnergy(reason: asleep ? "willSleep" : "didWake")
        case .clamshell(let closed, let causesSleep):
            clamshellClosed = closed
            let sleepChanged = clamshellCausesSleep != causesSleep
            clamshellCausesSleep = causesSleep
            guard system.lidClosed != closed || sleepChanged else { return }
            system.lidClosed = closed
            updateEnergy(reason: closed ? "clamshell closed\(causesSleep ? "" : " (clamshell mode: no sleep)")" : "clamshell open")
        case .clamshellSleeps(let causesSleep):
            guard clamshellCausesSleep != causesSleep else { return }
            clamshellCausesSleep = causesSleep
            updateEnergy(reason: causesSleep ? "closing the lid sleeps again" : "clamshell mode (lid closed, no sleep)")
        }
    }

    /// Recent devices ("最近插入的裝置") and learn mode ("學習下一個裝置": the next attached device becomes a draft).
    private func handleUSBReport(_ report: USBBurstReport) {
        guard !didShutdown else { return }
        let date = Date()
        var recent = model.recentUSBDevices
        for device in report.burst.devices {
            recent.append(RecentUSBDevice(device: device, edge: report.burst.edge, date: date,
                                          matchedRuleID: report.matchedRuleIDs[device.entryID]))
        }
        if recent.count > Self.recentUSBLimit { recent.removeFirst(recent.count - Self.recentUSBLimit) }
        model.recentUSBDevices = recent
        guard model.learnNextUSBDevice, report.burst.edge == .attached,
              let device = Self.learnCandidate(report.burst.devices) else { return }
        let draft = USBIdentity.learnedRule(for: device)
        model.learnedRuleDraft = draft
        model.learnNextUSBDevice = false
        log.log("usb learn mode captured \(EventHub.brief(device)) → draft rule \"\(draft.name)\" (\(Self.describe(draft.match)))")
    }

    static let recentUSBLimit = 32

    /// The device a learned rule is for: the first that is neither a hub nor a billboard, else the first.
    nonisolated static func learnCandidate(_ devices: [USBDeviceInfo]) -> USBDeviceInfo? {
        devices.first { !USBCategorizer.isHub($0) && !USBCategorizer.isBillboard($0) } ?? devices.first
    }

    nonisolated static func describe(_ m: USBMatch) -> String {
        var parts: [String] = []
        if let v = m.vendorID { parts.append(String(format: "vid=%04X", v)) }
        if let p = m.productID { parts.append(String(format: "pid=%04X", p)) }
        if m.serial != nil { parts.append("serial=<set>") }
        if let n = m.productName { parts.append("name=\"\(n)\"") }
        if let c = m.category { parts.append("category=\(c.rawValue)") }
        return parts.isEmpty ? "match anything" : parts.joined(separator: " ")
    }

    nonisolated static func describe(_ s: LidServiceStats) -> String {
        String(format: "%d polls, %d failed, GetReport p50 %.2f ms max %.2f ms", s.polls, s.failedPolls,
               s.latencyP50MS, s.latencyMaxMS)
    }

    nonisolated static func describeAccelDemand(_ s: SlapperSettings) -> String {
        s.slap.enabled ? "Slap Mode on but the lid is closed and the Mac will sleep" : "Slap Mode off and no slap test"
    }

    /// A short reason for the energy log line.
    nonisolated static func energyReason(new: SlapperSettings, old: SlapperSettings) -> String {
        if new.slap.enabled != old.slap.enabled { return new.slap.enabled ? "Slap Mode on" : "Slap Mode off" }
        if new.lid != old.lid { return "lid settings" }
        if new.usb.enabled != old.usb.enabled { return new.usb.enabled ? "USB Moaner on" : "USB Moaner off" }
        if new.general.menuBarDisplay != old.general.menuBarDisplay { return "menu bar display" }
        if new.antiTheft.enabled != old.antiTheft.enabled { return new.antiTheft.enabled ? "Anti-Theft Mode on" : "Anti-Theft Mode off" }
        if new.motionCues.enabled != old.motionCues.enabled { return new.motionCues.enabled ? "Motion Cues on" : "Motion Cues off" }
        if new.lidEffects != old.lidEffects { return "lid effects settings" }
        if new.motionCues != old.motionCues { return "motion cues settings" }
        if new.antiTheft != old.antiTheft { return "anti-theft settings" }
        if new.advanced != old.advanced { return "advanced settings" }
        return "settings"
    }

    // MARK: - Settings

    private func settingsChanged(new: SlapperSettings, old: SlapperSettings) {
        logSettingsChange(old: old, new: new)
        let config = PipelineConfig(settings: new, muted: environment.muted)
        if config != PipelineConfig(settings: old, muted: environment.muted) { pipeline?.apply(config) }
        if new.slap.packID != old.slap.packID {
            loadSlapPack(reason: "pack changed")
        } else if let current = currentPack {
            let options = SlapPlannerOptions(settings: new, packID: current.id, pack: current.pack)
            if options != SlapPlannerOptions(settings: old, packID: current.id, pack: current.pack) {
                pipeline?.updatePlannerOptions(options)
            }
        }
        if new.slap.comboFlashStrength != old.slap.comboFlashStrength { flash?.userStrength = new.slap.comboFlashStrength }
        if old.slap.comboFlash && !new.slap.comboFlash { flash?.cancel() }
        if old.slap.comboAnnouncer && !new.slap.comboAnnouncer { sound?.cancelDelayed(channel: .announcer) }
        // Learn mode belongs to USB Moaner: turning it off cancels a pending "learn next device" (the monitor may
        // stop with it, and the banner would wait forever).
        if old.usb.enabled && !new.usb.enabled && model.learnNextUSBDevice {
            model.learnNextUSBDevice = false
            log.log("usb learn mode cancelled (USB Moaner off)")
        }
        // Phase B: the event modes and the arbiter follow the settings; EnergyPolicy decides the sensors.
        hub?.apply(new)
        lid?.apply(new)
        // Phase C: Anti-Theft (controller, tamper thresholds, siren, keep-awake); the overlays follow updateEnergy.
        antiTheft?.apply(new: new, old: old)
        let arbiterConfig = ArbiterConfig(settings: new.advanced)
        if arbiterConfig != ArbiterConfig(settings: old.advanced) { arbiter?.config = arbiterConfig }
        if EventSoundDemand.slots(new) != EventSoundDemand.slots(old) {
            refreshEventSounds(rescanned: false, reason: "settings")
        }
        updateEnergy(reason: Self.energyReason(new: new, old: old))
        logMenuLabelIfChanged()
    }

    /// Slider drags produce a stream of changes: those are logged once the slider rests; anything else at once.
    private func logSettingsChange(old: SlapperSettings, new: SlapperSettings) {
        let changes = Self.diff(old, new)
        guard !changes.isEmpty else { return }
        let sliderOnly = changes.allSatisfy { change in Self.sliderKeys.contains { change.hasPrefix($0) } || change.hasSuffix(".gain") }
        if sliderOnly {
            let base = pendingSettingsLog?.base ?? old
            pendingSettingsLog?.item.cancel()
            let item = DispatchWorkItem(block: Self.onMain { [weak self] in self?.flushSettingsLog() })
            pendingSettingsLog = (base, item)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: item)
        } else {
            flushSettingsLog()
            log.log("settings changed: " + changes.joined(separator: " "))
        }
    }

    private func flushSettingsLog() {
        guard let pending = pendingSettingsLog else { return }
        pending.item.cancel()
        pendingSettingsLog = nil
        let changes = Self.diff(pending.base, model.settings)
        if !changes.isEmpty { log.log("settings changed: " + changes.joined(separator: " ")) }
    }

    private static let sliderKeys = ["general.masterVolume=", "slap.sensitivity=", "slap.cooldown=", "slap.comboFlashStrength="]

    /// The live angle changes the label continuously: those changes are logged at most every 2 s.
    private func logMenuLabelIfChanged() {
        let text = model.menuBarText
        let label = "\(model.menuBarSymbol)|\(text ?? "")"
        guard label != lastMenuLabel else { return }
        let symbolChanged = lastMenuLabel.map { !$0.hasPrefix(model.menuBarSymbol + "|") } ?? true
        let now = MonotonicClock.now()
        if model.settings.general.menuBarDisplay == .lidAngle, !symbolChanged, now - lastMenuLabelLog < 2 { return }
        lastMenuLabel = label
        lastMenuLabelLog = now
        log.log("menu label symbol=\(model.menuBarSymbol) text=\(text.map { "\"\($0)\"" } ?? "nil (icon only)")")
    }

    // MARK: - Termination helpers

    private func handleSignal(_ sig: Int32) {
        log.log("signal \(sig) -> NSApp.terminate")
        NSApp.terminate(nil)
        // terminate() only returns if termination was deferred or cancelled; make sure we still go away cleanly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: Self.onMain { [weak self] in
            self?.shutdown(reason: "signal \(sig) fallback")
            exit(0)
        })
    }

    /// SLAPPER_AUTOQUIT_SECONDS > 0: quit through NSApp.terminate after N seconds (automated checks).
    private func armAutoQuit() {
        guard let secs = environment.raw["SLAPPER_AUTOQUIT_SECONDS"].flatMap(Double.init),
              secs > 0, secs.isFinite else { return }
        log.log("auto-quit armed: \(secs)s")
        DispatchQueue.main.asyncAfter(deadline: .now() + secs, execute: Self.onMain { [weak self] in
            self?.logVisibleWindows()
            self?.log.log("auto-quit fired -> NSApp.terminate")
            NSApp.terminate(nil)
        })
    }

    /// Visible windows (titles) for the log: shows whether the onboarding / settings windows are up.
    private func logWindows(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: Self.onMain { [weak self] in
            self?.logVisibleWindows()
        })
    }

    private func logVisibleWindows() {
        let titles = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }.map { "\"\($0.title)\"" }
        log.log("visible windows: \(titles.isEmpty ? "none" : titles.joined(separator: ", ")) activation=\(NSApp.activationPolicy() == .regular ? "regular" : "accessory")")
    }

    /// SLAPPER_DEBUG_TOGGLE_AT="3,9" (seconds after launch): flips slap.enabled at each listed time through the
    /// same path as the menu toggle (persisted, sensor start/stop, sentinel spawn/dismiss), so the
    /// disable/enable lifecycle can be checked without driving the UI.
    private func armDebugToggles() {
        guard let spec = environment.raw["SLAPPER_DEBUG_TOGGLE_AT"], !spec.isEmpty else { return }
        let times = spec.split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 > 0 && $0.isFinite }
        let d0 = DispatchTime.now()
        for secs in times {
            log.log("debug toggle armed: \(secs)s")
            debugTimers.append(Self.scheduleOnce(on: .main, at: d0 + secs, Self.onMain { [weak self] in
                guard let self, !self.didShutdown else { return }
                let next = !self.model.settings.slap.enabled
                self.log.log("debug toggle fired -> slap.enabled=\(next)")
                self.model.update { $0.slap.enabled = next }
            }))
        }
    }

    /// SLAPPER_DEBUG_EVENTS (DebugEventScript), each item at its nominal time t0 + at, on the queue of the path the
    /// hardware would take: impacts → the slap pipeline (skipping detector, typing and own-playback gate; not the
    /// lid gate, arbiter, cooldown or planner); usb → the USB coordinator as raw edges (coalescer, enrichment);
    /// lid.angle → the lid coordinator (estimator, detector, creak); lid.open/close and power.connect/disconnect →
    /// the EventHub as ready events; power.ac/battery, clamshell, sleep, wake → the power coordinator.
    private func armDebugEvents() {
        guard let spec = environment.debugEvents, let pipeline else { return }
        let script = DebugEventScript.parse(spec)
        for error in script.errors { log.log("debug events: \(error)") }
        let t0 = MonotonicClock.now()
        let d0 = DispatchTime.now()
        for item in script.items {
            let at = t0 + item.at
            let action: (queue: DispatchQueue, body: @Sendable () -> Void)?
            var detail = ""
            switch (item.kind, item.lidAngle, item.extra) {
            case (.impact(var event)?, _, _):
                event.time = at
                detail = String(format: " intensity=%.2f tier=%@", event.intensity, event.tier.rawValue)
                action = (pipeline.queue, Self.injector(pipeline, event))
            case (.usb(let burst)?, _, _):
                guard let usb, let device = burst.devices.first else { action = nil; break }
                let edge = burst.edge
                action = (usb.queue, { usb.injectRaw(edge, device, at: at) })
            case (.screenLock(let locked)?, _, _):
                action = (.main, Self.onMain { [weak self] in self?.antiTheft?.injectLock(locked) })
            case (.tamper(let reason)?, _, _):
                action = (.main, Self.onMain { [weak self] in self?.antiTheft?.injectTamper(reason) })
            case (.lid?, _, _), (.power?, _, _):
                guard let hub, let kind = item.kind else { action = nil; break }
                action = (hub.queue, { hub.post(kind, time: at, source: .debug) })
            case (.sleep(let edge)?, _, _):
                guard let power else { action = nil; break }
                let event: SystemPowerEvent = edge == .willSleep ? .willSleep : .hasPoweredOn
                action = (power.queue, { power.injectSystem(event) })
            case (nil, let angle?, _):
                guard let lid else { action = nil; break }
                action = (lid.queue, { lid.injectAngle(angle) })
            case (nil, nil, .powerSnapshot(let snapshot)?):
                guard let power else { action = nil; break }
                action = (power.queue, { power.injectSnapshot(snapshot) })
            case (nil, nil, .clamshell(let closed)?):
                guard let power else { action = nil; break }
                action = (power.queue, { power.injectSystem(.clamshell(closed: closed, causesSleep: false)) })
            case (nil, nil, .lowPowerMode(let on)?):
                action = (.main, Self.onMain { [weak self] in self?.scriptedLowPowerMode(on) })
            case (nil, nil, .accel(let x, let y, let z, let hold)?):
                guard let scripted = scriptedAccel else {
                    log.log("debug event ignored (accel needs SLAPPER_NO_SENSORS: real samples are live): \(item.raw)")
                    continue
                }
                action = (scripted.queue, { scripted.apply(x: x, y: y, z: z, hold: hold) })
            case (nil, nil, nil):
                action = nil
            }
            guard let action else {
                log.log("debug event ignored (no route): \(item.raw)")
                continue
            }
            log.log("debug event armed: \(item.raw)\(detail)")
            debugTimers.append(Self.scheduleOnce(on: action.queue, at: d0 + item.at, action.body))
        }
    }

    /// SLAPPER_DEBUG_ACTIONS: model actions at given times (DebugActions.swift), through the UI's own calls.
    private func armDebugActions() {
        guard let spec = environment.debugActions else { return }
        let (actions, errors) = DebugAction.parse(spec)
        for error in errors { log.log("debug actions: \(error)") }
        // Strict timers (asyncAfter runs long delays ≈ 5 % late), so actions keep their place among the events.
        let d0 = DispatchTime.now()
        for action in actions {
            log.log("debug action armed: \(action.raw)")
            debugTimers.append(Self.scheduleOnce(on: .main, at: d0 + action.at, Self.onMain { [weak self] in
                guard let self, !self.didShutdown else { return }
                self.log.log("debug action fired: \(action.raw)")
                self.perform(action.kind)
            }))
        }
    }

    private func perform(_ kind: DebugAction.Kind) {
        switch kind {
        case .importPath(let path):
            let urls = [URL(fileURLWithPath: path)]
            model.importPacks(urls, suggestedName: PackListLogic.suggestedImportName(for: urls))
        case .select(let id):
            model.update { $0.slap.packID = id }
        case .preview(let id):
            model.previewSlapPack(id: id ?? model.settings.slap.packID)
        case .slapTestStart:
            model.startSlapTest()
        case .slapTestStop:
            model.stopSlapTest()
        case .resetAll(let counter):
            model.resetAllSettings(includingCounter: counter)
        case .resetCount:
            model.resetCount()
        case .finishOnboarding(let intent):
            model.finishOnboarding(intent: intent)
        case .showOnboarding:
            model.showOnboardingAgain()
            if let openWindowAction { WindowPresenter.openOnboarding(openWindowAction) }
        case .rescan:
            model.rescanPacks()
        case .settings(let tab):
            if let openSettingsAction { WindowPresenter.openSettings(openSettingsAction, tab: tab) }
            logWindows(after: 1)
        case .usbLearn(let on):
            model.learnNextUSBDevice = on
            if !on { model.learnedRuleDraft = nil }
            log.log("usb learn mode \(on ? "armed: the next attached device opens a rule draft" : "cancelled")")
        case .usbLearnSave:
            guard let draft = model.learnedRuleDraft else {
                log.log("usb learn: nothing captured yet, no rule saved")
                return
            }
            model.addRule(draft)                 // what the rule editor's 建立規則 does for a learned draft
            model.learnedRuleDraft = nil
            model.learnNextUSBDevice = false
            log.log("usb learn: rule \"\(draft.name)\" saved (\(Self.describe(draft.match))); \(model.settings.usb.rules.count) rule(s)")
        case .previewSlot(let key):
            let s = model.settings
            switch key {
            case EventKey.usbAttach, EventKey.usbDetach:
                model.preview(.packDefault, defaultKey: key, modePackID: s.usbModePackID)
            case EventKey.lidOpen:
                model.preview(s.lid.openSound, defaultKey: key, modePackID: EventSlot.lidPackID)
            case EventKey.lidClose:
                model.preview(s.lid.closeSound, defaultKey: key, modePackID: EventSlot.lidPackID)
            case EventKey.lidCreak:
                model.preview(.pack(id: s.lid.creakPackID, key: key), defaultKey: key, modePackID: s.lid.creakPackID)
            case EventKey.powerConnect:
                model.preview(s.power.connectSound, defaultKey: key, modePackID: EventSlot.powerPackID)
            default:
                model.preview(s.power.disconnectSound, defaultKey: key, modePackID: EventSlot.powerPackID)
            }
        case .antiTheftArm:
            model.armAntiTheftNow()
        case .antiTheftDisarm:
            Task { @MainActor [model] in await model.disarmAntiTheft() }
        case .keepAwake(let on):
            Task { @MainActor [model] in await model.setKeepAwake(on) }
        case .keepAwakeRepair:
            Task { @MainActor [model] in await model.repairKeepAwake() }
        case .testSiren:
            model.testSiren()
        case .testSelfie:
            Task { @MainActor [model] in await model.testSelfie() }
        case .motionCuesRecenter:
            model.recenterMotionCues()
        case .motionCuesReset:
            model.resetMotionCues()
        case .lidEffectsPreview:
            model.playLidEffectPreview()
        case .setting(let key, let on):
            model.update { s in
                switch key {
                case "slap.enabled": s.slap.enabled = on
                case "usb.enabled": s.usb.enabled = on
                case "usb.followSlapPack": s.usb.followSlapPack = on
                case "antiTheft.enabled": s.antiTheft.enabled = on
                case "antiTheft.usbTriggers": s.antiTheft.usbTriggers = on
                case "motionCues.enabled": s.motionCues.enabled = on
                case "motionCues.runInLowPowerMode": s.motionCues.runInLowPowerMode = on
                case "lidEffects.enabled": s.lidEffects.enabled = on
                case "lidEffects.runInLowPowerMode": s.lidEffects.runInLowPowerMode = on
                case "lid.creakEnabled": s.lid.creakEnabled = on
                case "lid.openCloseEnabled": s.lid.openCloseEnabled = on
                case "power.enabled": s.power.enabled = on
                case "usb.playOnAttach": s.usb.playOnAttach = on
                case "usb.playOnDetach": s.usb.playOnDetach = on
                case "antiTheft.playArmCues": s.antiTheft.playArmCues = on
                case "antiTheft.motionTriggers": s.antiTheft.motionTriggers = on
                default: break
                }
            }
        }
    }

    // MARK: - Isolation helpers
    //
    // Closures handed to SlapHardware/Dispatch are built in these nonisolated functions, so they carry no
    // inferred @MainActor isolation (and no runtime isolation assertion) when another module invokes them.

    /// Runs `body` on the main actor: synchronously if already on the main thread, else via the main queue.
    nonisolated static func onMain<T: Sendable>(_ body: @escaping @MainActor @Sendable (T) -> Void) -> (T) -> Void {
        return { value in
            if Thread.isMainThread {
                MainActor.assumeIsolated { body(value) }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { body(value) } }
            }
        }
    }

    nonisolated static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) -> @Sendable () -> Void {
        return {
            if Thread.isMainThread {
                MainActor.assumeIsolated { body() }
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
            }
        }
    }

    /// Timer handler on the pipeline queue (DispatchSourceHandler is not @Sendable: a closure formed on the main
    /// actor would carry a main-actor isolation check and trap there).
    nonisolated static func injector(_ pipeline: SlapPipeline, _ event: ImpactEvent) -> @Sendable () -> Void {
        return { pipeline.inject(event) }
    }

    /// A one-shot strict timer on `queue` (scripted events); the handler is wrapped here, outside the main actor.
    nonisolated static func scheduleOnce(on queue: DispatchQueue, at deadline: DispatchTime,
                                         _ body: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { body() }
        timer.schedule(deadline: deadline, repeating: .never, leeway: .milliseconds(1))
        timer.resume()
        return timer
    }

    /// SlapHardware logs from its own queue (and the main thread): a plain nonisolated closure.
    nonisolated static func hardwareLogHandler(_ log: LineLogger) -> (String) -> Void {
        return { line in log.log("hw: " + line) }
    }

    /// The typing gate's input: HIDIdleTime, or nothing with SLAPPER_NO_SENSORS (scripted samples never read
    /// IOKit).
    nonisolated static func hidIdleSource(noSensors: Bool) -> @Sendable () -> Double? {
        if noSensors { return { nil } }
        return { HIDActivity.secondsSinceLastInput() }
    }

    /// TamperPipeline / EventHub → Anti-Theft: the reason and its time, always deferred to the main queue.
    nonisolated static func tamperSink(_ body: @escaping @MainActor @Sendable (TamperReason, Double) -> Void)
        -> @Sendable (TamperReason, Double) -> Void {
        return { reason, t in DispatchQueue.main.async { MainActor.assumeIsolated { body(reason, t) } } }
    }

    /// MotionSampleTap already delivers on the main queue.
    nonisolated static func mainBatch(_ body: @escaping @MainActor @Sendable ([IMUSample]) -> Void) -> @Sendable ([IMUSample]) -> Void {
        return { batch in MainActor.assumeIsolated { body(batch) } }
    }

    /// Always defers to the main queue (keeps the accelerometer queue from ever blocking on the UI).
    nonisolated static func onMainAsync<T: Sendable>(_ body: @escaping @MainActor @Sendable (T) -> Void) -> @Sendable (T) -> Void {
        return { value in DispatchQueue.main.async { MainActor.assumeIsolated { body(value) } } }
    }

    // MARK: - Descriptions (log)

    static func describe(_ s: AccelState) -> String {
        switch s {
        case .stopped: "stopped"
        case .starting: "starting"
        case .streaming(let hz): String(format: "streaming %.0f Hz", hz)
        case .stalled: "stalled"
        case .failed(let why): "failed: \(why)"
        }
    }

    static func describe(_ s: SlapperSettings) -> String {
        "slap.enabled=\(s.slap.enabled) sensitivity=\(num(s.slap.sensitivity)) (\(String(format: "%.3f", SensitivityScale.thresholdG(slider: s.slap.sensitivity, engine: s.advanced.detectorEngine)))g \(s.advanced.detectorEngine.rawValue)) cooldown=\(num(s.slap.cooldown))s pack=\(s.slap.packID) playModeOverride=\(s.slap.playModeOverride?.rawValue ?? "nil") volume=\(num(s.general.masterVolume)) dynamicVolume=\(s.general.dynamicVolume) announcer=\(s.slap.comboAnnouncer) flash=\(s.slap.comboFlash) menuBar=\(s.general.menuBarDisplay.rawValue) onboarding=\(s.general.onboardingCompletedVersion) interval=\(s.advanced.reportIntervalUS)us"
    }

    /// Changed leaves as "path=value" (sorted), from the settings' JSON (arrays and SoundRefs compared whole).
    static func diff(_ a: SlapperSettings, _ b: SlapperSettings) -> [String] {
        guard a != b else { return [] }
        let fa = flatten(a), fb = flatten(b)
        return Set(fa.keys).union(fb.keys).sorted().compactMap { key in
            fa[key] == fb[key] ? nil : "\(key)=\(fb[key] ?? "nil")"
        }
    }

    private static func flatten(_ s: SlapperSettings) -> [String: String] {
        guard let data = SettingsCodecV2.encode(s),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        func walk(_ value: Any, _ path: String) {
            if let dict = value as? [String: Any], !(dict.count == 1 && path.hasSuffix("Sound")) {
                for (k, v) in dict { walk(v, path.isEmpty ? k : "\(path).\(k)") }
            } else if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                out[path] = num(n.doubleValue)
            } else if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) {
                out[path] = String(decoding: data, as: UTF8.self)
            } else {
                out[path] = "\(value)"
            }
        }
        walk(root, "")
        return out
    }

    nonisolated static func num(_ x: Double) -> String {
        let r = (x * 1000).rounded() / 1000
        return r == r.rounded() ? String(Int(r)) : String(r)
    }
}
