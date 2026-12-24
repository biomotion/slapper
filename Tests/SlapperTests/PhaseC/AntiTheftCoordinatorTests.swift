// AntiTheftCoordinatorTests.swift — (C-app) the Anti-Theft wiring end to end on SIMULATED devices: an injected
// environment (SLAPPER_NO_SENSORS, SLAPPER_SAFE_MODE, SLAPPER_MUTE, SLAPPER_SYSTEM_DRY_RUN) and a temporary journal,
// so the controller is AntiTheftController.dryRun: the volume, the desktop and keep-awake are fakes next to the
// journal, the siren only logs (muted), Touch ID / the camera / the admin prompt are refused before they are called.
// The real lock state is never read (no ScreenLockMonitor with SLAPPER_NO_SENSORS).
import Foundation
import Testing
import SlapCore
@testable import Slapper
@testable import SlapSecurity

@MainActor
final class AntiTheftRig {
    let folder: URL
    let log = TestLog("antitheft")
    let sound = RecordingSound()
    let model: SlapperModel
    let arbiter = SharedArbiter(config: ArbiterConfig(), launchedAt: -1000)
    let tamper: TamperPipeline
    let hub: EventHub
    let coordinator: AntiTheftCoordinator
    var journalURL: URL { coordinator.journalURL }

    /// The idle-sleep assertion's fake backend (no power-management call from a test).
    let idleSleep = FakeIdleSleep()

    init(_ configure: (inout SlapperSettings) -> Void = { _ in }, prepare: (URL) -> Void = { _ in },
         extraEnvironment: [String: String] = [:]) {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("slapper-tests-\(getpid())-antitheft-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let journal = folder.appendingPathComponent("support/Slapper/restore-journal.json")
        try? FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        prepare(journal)
        let env = AppEnvironment(["SLAPPER_NO_SENSORS": "1", "SLAPPER_SAFE_MODE": "1", "SLAPPER_MUTE": "1",
                                  "SLAPPER_SYSTEM_DRY_RUN": "1"].merging(extraEnvironment) { $1 })
        model = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: log.logger.fileURL)
        model.update { s in
            s.antiTheft.enabled = true
            s.antiTheft.armingDelay = 0
            configure(&s)
        }
        let sink = Sink<TamperReason>()
        tamper = TamperPipeline(config: TamperConfig(settings: model.settings.antiTheft), onTamper: { r, _ in sink.closure(r) })
        hub = EventHub(settings: model.settings, sound: sound, resolvers: TestPacks.box(), arbiter: arbiter, ids: EventIDs(),
                       log: log.logger, muted: true, readsRegistry: false, onUSB: { _ in })
        coordinator = AntiTheftCoordinator(environment: env, model: model, sound: sound, hub: hub, resolvers: TestPacks.box(),
                                           arbiter: arbiter, tamper: tamper, log: log.logger, journalURL: journal,
                                           onPhase: { _ in }, onLock: { _ in })
        model.onSettingsChange = { [coordinator] new, old in coordinator.apply(new: new, old: old) }
        coordinator.idleSleep = IdleSleepAssertion(backend: idleSleep.backend)
    }

    func launch() {
        coordinator.launch()
    }

    func waitPhase(_ phase: AntiTheftPhase, timeout: Double = 4) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while coordinator.phase != phase, Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        return coordinator.phase == phase
    }

    func cleanUp() {
        coordinator.shutdown()
        KeepAwakeGuard.stateDirectory = nil
        KeepAwakeGuard.onLog = nil
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Records the idle-sleep assertion calls instead of IOPMAssertionCreateWithName.
@MainActor
final class FakeIdleSleep {
    private(set) var created = 0
    private(set) var released = 0
    var held: Bool { created > released }
    var backend: IdleSleepAssertion.Backend {
        IdleSleepAssertion.Backend(create: { [unowned self] _ in self.created += 1; return UInt32(self.created) },
                                   release: { [unowned self] _ in self.released += 1 })
    }
}

@MainActor
@Suite("AntiTheftCoordinator on simulated devices (phase C)", .serialized)
struct AntiTheftCoordinatorTests {
    @Test("lock → armed → touches → louder → unlock: journal first, every simulated change restored, arbiter exclusive")
    func fullCycle() async throws {
        let rig = AntiTheftRig()
        defer { rig.cleanUp() }
        rig.launch()
        #expect(rig.coordinator.phase == .idle && rig.model.live.antiTheft == .idle)
        #expect(!rig.log.lines(containing: "restore journal: nothing to recover").isEmpty)
        rig.coordinator.injectLock(true)                                    // no monitor: straight to lockChanged
        #expect(rig.coordinator.phase == .armed)
        #expect(rig.tamper.isMonitoring)
        let journal = try #require(RestoreJournalStore.load(from: rig.journalURL))
        #expect(journal.wallpapers.count == 2 && journal.volume == nil)    // armed: wallpapers journaled first
        // Settling: a touch in the first 2 s is ignored.
        rig.coordinator.injectTamper(.motion(peakG: 0.3, tiltDegrees: 0))
        #expect(rig.coordinator.phase == .armed)
        try await Task.sleep(nanoseconds: 2_200_000_000)
        rig.coordinator.injectTamper(.motion(peakG: 0.3, tiltDegrees: 0))
        #expect(rig.coordinator.phase == .alarming && rig.model.live.alarmLevel == 1)
        #expect(rig.arbiter.impactSuppression(at: MonotonicClock.now()) == ArbiterReason.alarm)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.volume == DryRunSystemVolume.initialState)
        #expect(!rig.log.lines(containing: "siren loop start file=alarm/alarm-siren1_01.caf").isEmpty)
        #expect(rig.sound.loopStarts.isEmpty)                               // muted: the engine is never called
        try await Task.sleep(nanoseconds: 1_100_000_000)
        rig.coordinator.tamperDetected(.lidMoved(degrees: 6.5), at: MonotonicClock.now())
        #expect(rig.model.live.alarmLevel == 2)
        #expect(!rig.log.lines(containing: "siren level 2").isEmpty)
        // USB / charger triggers count only when switched on (off by default).
        rig.coordinator.externalTrigger(.usbChanged)
        #expect(!rig.log.lines(containing: "ignored (USB triggers off)").isEmpty)
        rig.coordinator.injectLock(false)
        #expect(rig.coordinator.phase == .idle && rig.model.live.alarmLevel == 0)
        #expect(rig.arbiter.impactSuppression(at: MonotonicClock.now()) == nil)
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
        let device = DryRunSystemVolume(directory: rig.journalURL.deletingLastPathComponent()).state
        #expect(device == DryRunSystemVolume.initialState)
        #expect(!rig.tamper.isMonitoring)
        #expect(!rig.log.lines(containing: "siren loop stop").isEmpty)
    }

    @Test("triggers are ignored unless armed; Anti-Theft off from the settings restores and disables")
    func externalAndDisable() async throws {
        let rig = AntiTheftRig { $0.antiTheft.usbTriggers = true }
        defer { rig.cleanUp() }
        rig.launch()
        rig.coordinator.externalTrigger(.usbChanged)                        // idle: nothing
        #expect(rig.coordinator.phase == .idle)
        rig.coordinator.armNow()
        #expect(rig.coordinator.phase == .armed)
        try await Task.sleep(nanoseconds: 2_200_000_000)
        rig.coordinator.externalTrigger(.usbChanged)
        #expect(rig.coordinator.phase == .alarming)
        rig.model.update { $0.antiTheft.enabled = false }
        #expect(rig.coordinator.phase == .disabled)
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
    }

    @Test("Touch ID, the camera, keep-awake enable and repair are refused before anything is called")
    func promptsRefused() async {
        let rig = AntiTheftRig()
        defer { rig.cleanUp() }
        rig.launch()
        #expect(rig.coordinator.promptRefusal == "SLAPPER_SAFE_MODE")
        rig.coordinator.armNow()
        await rig.coordinator.disarm()
        #expect(rig.coordinator.phase == .armed)
        #expect(!rig.log.lines(containing: "owner authentication refused without a sheet").isEmpty)
        await rig.coordinator.setKeepAwake(true)
        #expect(!rig.log.lines(containing: "keep-awake: enable refused (SLAPPER_SAFE_MODE); KeepAwakeGuard.enable() not called").isEmpty)
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed && !rig.model.permissions.keepAwakeActive)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        await rig.coordinator.repairKeepAwake()
        #expect(!rig.log.lines(containing: "repair refused (SLAPPER_SAFE_MODE)").isEmpty)
        await rig.coordinator.requestCameraAccess()
        #expect(!rig.log.lines(containing: "camera permission not requested").isEmpty)
    }

    @Test("a keep-awake switch left on by an earlier run is turned off at launch (no prompt)")
    func keepAwakeOffAtLaunch() {
        let rig = AntiTheftRig { $0.antiTheft.keepAwakeLidClosed = true }
        defer { rig.cleanUp() }
        rig.launch()
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed)
        #expect(!rig.log.lines(containing: "switch turned off at launch").isEmpty)
    }

    @Test("launch recovers a journal a killed dry run left (simulated volume restored, journal removed)")
    func recoveryAtLaunch() {
        let rig = AntiTheftRig(prepare: { journal in
            let dir = journal.deletingLastPathComponent()
            let device = DryRunSystemVolume(directory: dir)
            #expect((try? device.override()) != nil)                       // the alarm left it loud
            #expect((try? RestoreJournalStore.save(RestoreJournal(ownerPID: 0x7FFF_FFF0, volume: DryRunSystemVolume.initialState),
                                                   to: journal)) != nil)
        })
        defer { rig.cleanUp() }
        rig.launch()
        #expect(!rig.log.lines(containing: "restore journal: dry run: restore journal of dead pid").isEmpty, "\(rig.log.lines)")
        #expect(!rig.log.lines(containing: "recovered volume").isEmpty)
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
        #expect(DryRunSystemVolume(directory: rig.journalURL.deletingLastPathComponent()).state == DryRunSystemVolume.initialState)
    }

    @Test("cues end to end: × master (0 % → volume 0), none after a countdown unlock, none with 提示音 off")
    func cues() async throws {
        let quiet = AntiTheftRig { $0.general.masterVolume = 0 }
        defer { quiet.cleanUp() }
        quiet.launch()
        quiet.coordinator.injectLock(true)                                   // delay 0: armed at once
        #expect(quiet.coordinator.phase == .armed)
        quiet.hub.queue.sync {}
        let armed = quiet.log.lines(containing: "anti-theft cue key=alarm.armed").last ?? ""
        #expect(armed.contains("volume=0.00"), "\(quiet.log.lines(containing: "anti-theft cue"))")
        quiet.coordinator.injectLock(false)
        quiet.hub.queue.sync {}
        #expect(!quiet.log.lines(containing: "anti-theft cue key=alarm.disarmed").isEmpty)

        // Unlocking during the countdown: restored, but no disarm cue (it never armed).
        let countdown = AntiTheftRig { $0.antiTheft.armingDelay = 10 }
        defer { countdown.cleanUp() }
        countdown.launch()
        countdown.coordinator.injectLock(true)
        #expect(countdown.coordinator.phase == .arming)
        countdown.coordinator.injectLock(false)
        #expect(countdown.coordinator.phase == .idle)
        countdown.hub.queue.sync {}
        #expect(countdown.log.lines(containing: "anti-theft cue key=").isEmpty, "\(countdown.log.lines(containing: "cue"))")

        // 開始／解除警戒時播提示音 off: the machine still asks, the hub logs verdict=off and plays nothing.
        let off = AntiTheftRig { $0.antiTheft.playArmCues = false }
        defer { off.cleanUp() }
        off.launch()
        off.coordinator.injectLock(true)
        off.coordinator.injectLock(false)
        off.hub.queue.sync {}
        let lines = off.log.lines(containing: "anti-theft cue key=")
        #expect(lines.count == 2 && lines.allSatisfy { $0.contains("verdict=off (arm/disarm cues off)") }, "\(lines)")
    }

    @Test("移動電腦時觸發 off: a motion tamper is ignored while armed, opening the lid still alarms")
    func motionTriggerOff() async throws {
        let rig = AntiTheftRig { $0.antiTheft.motionTriggers = false }
        defer { rig.cleanUp() }
        rig.launch()
        rig.coordinator.injectLock(true)                                    // delay 0: armed at once
        #expect(rig.coordinator.phase == .armed)
        try await Task.sleep(nanoseconds: 2_200_000_000)                    // past the settle window
        rig.coordinator.injectTamper(.motion(peakG: 0.5, tiltDegrees: 10))
        #expect(rig.coordinator.phase == .armed)
        rig.coordinator.tamperDetected(.lidMoved(degrees: 7), at: MonotonicClock.now())
        #expect(rig.coordinator.phase == .alarming)
        rig.coordinator.injectLock(false)
        #expect(rig.coordinator.phase == .idle)
    }

    @Test("test siren: level 1 for a few seconds (muted: logged), never while the alarm sounds")
    func testSiren() async throws {
        let rig = AntiTheftRig()
        defer { rig.cleanUp() }
        rig.launch()
        rig.coordinator.testSiren()
        #expect(!rig.log.lines(containing: "siren loop start (test)").isEmpty)
        #expect(rig.coordinator.siren.isSounding)
        rig.coordinator.testSiren()
        #expect(!rig.log.lines(containing: "siren test ignored").isEmpty)
        rig.coordinator.siren.shutdown()
        #expect(!rig.coordinator.siren.isSounding)
    }
}
