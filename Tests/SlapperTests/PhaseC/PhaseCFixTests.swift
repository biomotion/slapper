// PhaseCFixTests.swift — the phase C review fixes in the app, on simulated devices and fakes only: keep-awake through a
// fake KeepAwakeBackend (no admin prompt, no osascript, no pmset), the idle-sleep assertion through a fake backend, the
// test selfie through a fake capture, Anti-Theft on the dry-run controller (SLAPPER_SAFE_MODE, SLAPPER_MUTE,
// SLAPPER_SYSTEM_DRY_RUN, SLAPPER_NO_SENSORS) with a temporary journal. Nothing here changes the Mac.
import Foundation
import Testing
import SlapCore
@preconcurrency import SlapHardware
@testable import Slapper
@testable import SlapSecurity

/// KeepAwakeGuard stand-in. `enable()` waits for `answer()` (the admin prompt), then the "guard" holds SleepDisabled.
@MainActor
final class FakeKeepAwake {
    var refusal: String?
    var active = false
    var sleepDisabled: Bool? = false
    /// disable() withdraws a pending prompt (enable throws userCancelled), as KeepAwakeGuard does.
    var withdrawsPrompt = false
    /// disable() of a running guard turns SleepDisabled back off (false: a killed / unreachable guard).
    var releaseRestoresSleep = true
    var enableError: Error?
    private(set) var enableCalls = 0
    private(set) var disableCalls = 0
    private var prompt: CheckedContinuation<Void, Error>?

    var promptOpen: Bool { prompt != nil }

    var backend: KeepAwakeBackend {
        KeepAwakeBackend(refusal: { [unowned self] in self.refusal },
                         enable: { [unowned self] in try await self.enable() },
                         disable: { [unowned self] in self.disable() },
                         isActive: { [unowned self] in self.active },
                         sleepDisabled: { [unowned self] in self.sleepDisabled },
                         needsRepair: { [unowned self] flag in self.sleepDisabled == true && !self.active && flag },
                         repair: { [unowned self] in self.sleepDisabled = false })
    }

    private func enable() async throws {
        enableCalls += 1
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in prompt = c }
        if let enableError { throw enableError }
        active = true
        sleepDisabled = true
    }

    func answer() {
        prompt?.resume()
        prompt = nil
    }

    private func disable() {
        disableCalls += 1
        if withdrawsPrompt, let p = prompt {
            prompt = nil
            p.resume(throwing: KeepAwakeError.userCancelled)
        }
        if active {
            active = false
            if releaseRestoresSleep { sleepDisabled = false }
        }
    }
}

@MainActor
private func keepAwakeRig(_ fake: FakeKeepAwake,
                          _ configure: @escaping (inout SlapperSettings) -> Void = { _ in }) -> AntiTheftRig {
    let rig = AntiTheftRig { s in
        s.antiTheft.armOnLock = false
        configure(&s)
    }
    rig.coordinator.keepAwake = fake.backend
    rig.launch()
    return rig
}

@MainActor
private func settle(_ seconds: Double = 0.1) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

@MainActor
@Suite("Phase C fixes: keep-awake (fake KeepAwakeBackend)", .serialized)
struct KeepAwakeFixTests {
    @Test("Anti-Theft Mode off while the admin prompt is open: the guard that starts anyway is released, the switch stays off")
    func antiTheftOffDuringPrompt() async {
        let fake = FakeKeepAwake()
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        #expect(fake.promptOpen && rig.coordinator.keepAwakeBusy)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == true)      // journal first
        rig.model.update { $0.antiTheft.enabled = false }
        #expect(fake.disableCalls == 1)                                     // the prompt is withdrawn at once
        fake.answer()                                                       // …but the password went through
        await task.value
        await settle()
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed && !rig.model.settings.antiTheft.enabled)
        #expect(!fake.active && fake.sleepDisabled == false && fake.disableCalls == 2)
        #expect(rig.log.lines(containing: "keep-awake: on (released when").isEmpty, "\(rig.log.lines(containing: "keep-awake"))")
        #expect(!rig.log.lines(containing: "the approval came back after Anti-Theft Mode off").isEmpty)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.model.permissions.keepAwakeActive)
    }

    @Test("withdrawn prompt (KeepAwakeGuard cancels enable): no warning, journal cleared, switch off")
    func withdrawnPrompt() async {
        let fake = FakeKeepAwake()
        fake.withdrawsPrompt = true
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        rig.model.resetAllSettings(includingCounter: false)                 // not armed: resets Anti-Theft Mode too
        await task.value
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed && !fake.active)
        #expect(!rig.log.lines(containing: "withdrawn (Anti-Theft Mode off)").isEmpty, "\(rig.log.lines(containing: "keep-awake"))")
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.model.notices.contains { $0.id == "keepawake" && $0.kind == .warning })
    }

    @Test("switch off: the journal flag is cleared only once SleepDisabled reads 0 again")
    func flagWaitsForSleepRestored() async {
        let fake = FakeKeepAwake()
        fake.releaseRestoresSleep = false                                   // the guard needs a moment
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        fake.answer()
        await task.value
        #expect(rig.model.settings.antiTheft.keepAwakeLidClosed && rig.model.permissions.keepAwakeActive)
        await rig.coordinator.setKeepAwake(false)
        await settle(0.3)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == true)      // still 1: kept
        fake.sleepDisabled = false                                          // the guard ran pmset -a disablesleep 0
        for _ in 0..<50 where RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == true { await settle(0.1) }
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.log.lines(containing: "keep-awake: SleepDisabled back to 0 (switch off)").isEmpty)
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed)
    }

    @Test("the guard dies and SleepDisabled stays 1: 還原睡眠設定 is offered, the flag stays — never 「已自動關閉」")
    func guardKilledSleepStuck() async {
        let fake = FakeKeepAwake()
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        fake.answer()
        await task.value
        fake.active = false                                                 // SIGKILLed guard: SleepDisabled stays 1
        rig.coordinator.checkKeepAwakeGuard()
        await settle(1)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == true)      // not cleared while polling
        #expect(!rig.model.notices.contains { $0.text.contains("已自動關閉") })
        // The poll lasts keepAwakeReleaseWait (3 s); the main actor is shared with the view tests, so allow slack.
        for _ in 0..<100 where !rig.model.permissions.keepAwakeNeedsRepair { await settle(0.1) }
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == true)
        #expect(rig.model.permissions.keepAwakeNeedsRepair)
        #expect(rig.model.notices.contains(AntiTheftCoordinator.keepAwakeRepairNotice))
        #expect(!rig.model.notices.contains { $0.text.contains("已自動關閉") })
        #expect(!rig.log.lines(containing: "SleepDisabled still 1").isEmpty)
        // The notice's button repairs it (fake: no prompt), and everything clears.
        await rig.coordinator.repairKeepAwake()
        #expect(!rig.model.permissions.keepAwakeNeedsRepair && RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.model.notices.contains { $0.id == "keepawake-repair" })
    }

    @Test("the guard ends by itself and sleep is back: 「已自動關閉」, journal cleared")
    func guardEndedNormally() async {
        let fake = FakeKeepAwake()
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        fake.answer()
        await task.value
        fake.active = false
        fake.sleepDisabled = false                                          // low battery: the guard restored it
        rig.coordinator.checkKeepAwakeGuard()
        await settle()
        #expect(rig.model.notices.contains { $0.id == "keepawake" && $0.text.contains("已自動關閉") })
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.model.permissions.keepAwakeNeedsRepair)
    }

    @Test("SleepDisabled was the user's own setting before: it stays 1 after the release and the flag still clears")
    func userOwnSleepDisabled() async {
        let fake = FakeKeepAwake()
        fake.sleepDisabled = true
        fake.releaseRestoresSleep = false
        let rig = keepAwakeRig(fake)
        defer { rig.cleanUp() }
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        fake.answer()
        await task.value
        await rig.coordinator.setKeepAwake(false)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive != true)
        #expect(!rig.model.notices.contains { $0.id == "keepawake-repair" })
    }

    @Test("launch: a switch left on is turned off WITH a notice (approval lasts one run); turning Anti-Theft on clears 先打開…")
    func launchNoticeAndAntiTheftOn() async {
        let fake = FakeKeepAwake()
        let rig = keepAwakeRig(fake) { $0.antiTheft.keepAwakeLidClosed = true }
        defer { rig.cleanUp() }
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed)
        #expect(rig.model.notices.contains(AntiTheftCoordinator.keepAwakeOffAtLaunchNotice))
        #expect(AntiTheftCoordinator.keepAwakeOffAtLaunchNotice.action == .showAntiTheftSettings)
        rig.model.update { $0.antiTheft.enabled = false }
        await rig.coordinator.setKeepAwake(true)
        #expect(rig.model.notices.contains { $0.text == "先打開防盜模式，才能使用「闔蓋不睡」。" } && fake.enableCalls == 0)
        rig.model.update { $0.antiTheft.enabled = true }
        #expect(!rig.model.notices.contains { $0.id == "keepawake" })
    }

    @Test("quit while the prompt is open: the prompt is withdrawn, nothing is kept")
    func quitDuringPrompt() async {
        let fake = FakeKeepAwake()
        fake.withdrawsPrompt = true
        let rig = keepAwakeRig(fake)
        let task = Task { @MainActor in await rig.coordinator.setKeepAwake(true) }
        await settle()
        rig.coordinator.shutdown()
        await task.value
        #expect(fake.disableCalls >= 1 && !fake.active)
        #expect(!rig.model.settings.antiTheft.keepAwakeLidClosed)
        rig.cleanUp()
    }
}

@MainActor
@Suite("Phase C fixes: Anti-Theft wiring (simulated devices)", .serialized)
struct AntiTheftFixTests {
    @Test("the siren ignores the master volume: 0 % still sounds at 0.70 (level 1); a master change does not restart it")
    func sirenIgnoresMasterVolume() async throws {
        let rig = AntiTheftRig { $0.general.masterVolume = 0 }
        defer { rig.cleanUp() }
        rig.launch()
        rig.coordinator.testSiren()
        #expect(!rig.log.lines(containing: "siren loop start (test) file=alarm/alarm-siren1_01.caf key=alarm.siren1 level=1 gain=0.70").isEmpty,
                "\(rig.log.lines(containing: "siren"))")
        rig.coordinator.siren.shutdown()
        rig.coordinator.armNow()
        try await Task.sleep(nanoseconds: 2_200_000_000)
        rig.coordinator.injectTamper(.motion(peakG: 0.3, tiltDegrees: 0))
        #expect(rig.coordinator.phase == .alarming)
        let starts = rig.log.lines(containing: "siren loop start file=").count
        #expect(!rig.log.lines(containing: "level=1 gain=0.70").isEmpty)
        rig.model.update { $0.general.masterVolume = 0.5 }                  // the menu's 音量 slider
        #expect(rig.log.lines(containing: "siren loop start file=").count == starts)
        #expect(AntiTheftSettingsTab.sirenTestWarning(volume: 0, muted: false).contains("不受主音量"))
    }

    @Test("armed / alarming: Reset All Settings and the onboarding never switch Anti-Theft off; idle they do")
    func protectionKeptWhileArmed() async throws {
        let rig = AntiTheftRig()
        defer { rig.cleanUp() }
        rig.launch()
        rig.coordinator.armNow()
        #expect(rig.coordinator.phase == .armed && rig.model.antiTheftProtecting)
        rig.model.update { $0.antiTheft.sensitivity = 0.9 }
        rig.model.resetAllSettings(includingCounter: false)
        #expect(rig.model.settings.antiTheft.enabled && rig.model.settings.antiTheft.sensitivity == 0.9)
        #expect(rig.coordinator.phase == .armed)
        #expect(rig.model.settings.slap == SlapperSettings().slap)          // everything else was reset
        rig.model.finishOnboarding(intent: .slap)
        #expect(rig.model.settings.antiTheft.enabled && rig.coordinator.phase == .armed && rig.model.settings.slap.enabled)
        try await Task.sleep(nanoseconds: 2_200_000_000)
        rig.coordinator.injectTamper(.motion(peakG: 0.3, tiltDegrees: 0))
        #expect(rig.coordinator.phase == .alarming)
        rig.model.resetAllSettings(includingCounter: false)
        #expect(rig.coordinator.phase == .alarming && rig.model.settings.antiTheft.enabled)
        rig.coordinator.injectLock(true)
        rig.coordinator.injectLock(false)                                   // the owner unlocks: idle
        #expect(rig.coordinator.phase == .idle && !rig.model.antiTheftProtecting)
        rig.model.finishOnboarding(intent: .slap)
        #expect(!rig.model.settings.antiTheft.enabled && rig.coordinator.phase == .disabled)
    }

    @Test("idle-sleep assertion: held while arming / armed / alarming, released on disarm and at quit")
    func idleSleepWhileArmed() async throws {
        let rig = AntiTheftRig { $0.antiTheft.armingDelay = 5 }
        rig.launch()
        #expect(!rig.idleSleep.held)
        rig.coordinator.injectLock(true)
        #expect(rig.coordinator.phase == .arming && rig.idleSleep.held && rig.idleSleep.created == 1)
        rig.coordinator.injectLock(false)
        #expect(rig.coordinator.phase == .idle && !rig.idleSleep.held)
        rig.coordinator.armNow()
        #expect(rig.idleSleep.held && rig.idleSleep.created == 2)
        #expect(!rig.log.lines(containing: "idle-sleep assertion on (PreventUserIdleSystemSleep").isEmpty)
        rig.cleanUp()                                                       // shutdown
        #expect(!rig.idleSleep.held && rig.idleSleep.released == 2)
    }

    @Test("測試拍照: never the camera under SLAPPER_SAFE_MODE; with SLAPPER_SELFIE_DRY_RUN one still is saved")
    func testSelfie() async throws {
        let safe = AntiTheftRig { $0.antiTheft.selfieEnabled = true }
        defer { safe.cleanUp() }
        let calls = Sink<Bool>()
        safe.coordinator.captureTestSelfie = { _, _ in calls.closure(true); return [] }
        safe.launch()
        await safe.coordinator.testSelfie()
        #expect(calls.all.isEmpty && safe.model.selfieTest == .failed("自動檢查中，不會使用相機。"))
        #expect(!safe.log.lines(containing: "selfie test: the camera is not used (SLAPPER_SAFE_MODE)").isEmpty)

        let dry = AntiTheftRig({ $0.antiTheft.selfieEnabled = true }, extraEnvironment: ["SLAPPER_SELFIE_DRY_RUN": "1"])
        defer { dry.cleanUp() }
        let photo = dry.folder.appendingPathComponent("photos/20261019-120000-1.jpg")
        try FileManager.default.createDirectory(at: photo.deletingLastPathComponent(), withIntermediateDirectories: true)
        dry.coordinator.captureTestSelfie = { _, _ in
            try? Data([0xFF, 0xD8, 0xFF]).write(to: photo)
            return [photo]
        }
        dry.launch()
        await dry.coordinator.testSelfie()
        #expect(dry.model.selfieTest == .saved(photo))
        #expect(AntiTheftUILogic.selfieTestText(dry.model.selfieTest) == "已存成 20261019-120000-1.jpg")
        // Never while the alarm's own burst may use the camera.
        dry.coordinator.armNow()
        try await Task.sleep(nanoseconds: 2_200_000_000)
        dry.coordinator.injectTamper(.motion(peakG: 0.3, tiltDegrees: 0))
        await dry.coordinator.testSelfie()
        #expect(dry.model.selfieTest == .failed("警報響起中，等警報停止後再試。"))
    }

    @Test("USB monitor: on for USB Moaner, Slap Mode, or Anti-Theft with its USB trigger (the onboarding's 防盜 choice)")
    func usbMonitoringReason() {
        var s = SlapperSettings()
        s.slap.enabled = false
        #expect(AppController.usbMonitoringReason(s) == nil)
        s.antiTheft.enabled = true
        #expect(AppController.usbMonitoringReason(s) == nil)               // trigger off (default)
        s.antiTheft.usbTriggers = true
        #expect(AppController.usbMonitoringReason(s) == "Anti-Theft USB trigger")
        s.antiTheft.enabled = false
        #expect(AppController.usbMonitoringReason(s) == nil)
        s.slap.enabled = true
        #expect(AppController.usbMonitoringReason(s) == "plug-jolt guard for Slap Mode")
        s.usb.enabled = true
        #expect(AppController.usbMonitoringReason(s) == "USB Moaner")
        // What finishOnboarding(.antiTheft) leaves, with the trigger switched on.
        let model = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: TestLog("usb").logger.fileURL)
        model.finishOnboarding(intent: .antiTheft)
        model.update { $0.antiTheft.usbTriggers = true }
        #expect(AppController.usbMonitoringReason(model.settings) == "Anti-Theft USB trigger")
    }
}

@Suite("Phase C fixes: environment and UI logic")
struct PhaseCFixLogicTests {
    @Test("SLAPPER_SAFE_MODE implies every overlay dry run (no window, no ScreenCaptureKit in a check)")
    func safeModeImpliesDryRuns() {
        let safe = AppEnvironment(["SLAPPER_SAFE_MODE": "1"])
        #expect(safe.safeMode && safe.flashDryRun && safe.motionCuesDryRun && safe.lidEffectsDryRun)
        let lenient = AppEnvironment(["SLAPPER_SAFE_MODE": "yes please"])
        #expect(lenient.flashDryRun && lenient.motionCuesDryRun && lenient.lidEffectsDryRun)
        let plain = AppEnvironment([:])
        #expect(!plain.flashDryRun && !plain.motionCuesDryRun && !plain.lidEffectsDryRun)
        let one = AppEnvironment(["SLAPPER_LIDFX_DRY_RUN": "1"])
        #expect(one.lidEffectsDryRun && !one.motionCuesDryRun && !one.safeMode)
    }

    @Test("keep-awake switch needs Anti-Theft Mode on (switching off always works); 測試拍照 rules and text")
    @MainActor func antiTheftTabLogic() {
        #expect(!AntiTheftUILogic.keepAwakeSwitchEnabled(antiTheftEnabled: false, keepAwakeOn: false))
        #expect(AntiTheftUILogic.keepAwakeSwitchEnabled(antiTheftEnabled: false, keepAwakeOn: true))
        #expect(AntiTheftUILogic.keepAwakeSwitchEnabled(antiTheftEnabled: true, keepAwakeOn: false))
        #expect(AntiTheftUILogic.canTestSelfie(selfieEnabled: true, camera: .granted, test: .idle, phase: .idle))
        #expect(!AntiTheftUILogic.canTestSelfie(selfieEnabled: true, camera: .unknown, test: .idle, phase: .idle))
        #expect(!AntiTheftUILogic.canTestSelfie(selfieEnabled: false, camera: .granted, test: .idle, phase: .idle))
        #expect(!AntiTheftUILogic.canTestSelfie(selfieEnabled: true, camera: .granted, test: .running, phase: .idle))
        #expect(!AntiTheftUILogic.canTestSelfie(selfieEnabled: true, camera: .granted, test: .idle, phase: .alarming))
        #expect(AntiTheftUILogic.selfieTestText(.idle) == nil && AntiTheftUILogic.selfieTestText(.running) == "拍照中…")
        #expect(AntiTheftUILogic.selfieTestText(.failed("x")) == "x")
        #expect(L10n.noticeAction(.showAntiTheftSettings) == "打開防盜設定")
        #expect(AntiTheftSettingsTab.idleSleepCaption.contains("不會自己睡眠") && AntiTheftSettingsTab.idleSleepCaption.contains("比較耗電"))
    }

    // Asserts the UX pass's final wording of WP1's menu subtitles and WP2's Screen Recording notice: passes once all
    // three packages are merged (in the WP3 worktree alone it still sees the old wording).
    @Test("Motion Cues Simple without Screen Recording says so; the Screen Recording notice names the right feature (after merge)")
    func screenRecordingTexts() {
        var s = SlapperSettings()
        s.motionCues.enabled = true
        s.motionCues.look = .simple
        #expect(MenuPanelLogic.motionCuesSubtitle(s, screenRecording: .unknown) == "需要螢幕錄製權限")
        #expect(MenuPanelLogic.motionCuesSubtitle(s, screenRecording: .denied) == "需要螢幕錄製權限")
        #expect(MenuPanelLogic.motionCuesSubtitle(s, screenRecording: .granted) == "螢幕兩側的圓點跟著車子動 · 簡約")
        s.motionCues.look = .lava
        #expect(MenuPanelLogic.motionCuesSubtitle(s, screenRecording: .unknown) == "螢幕兩側的圓點跟著車子動 · 熔岩")
        let fx = VisualCoordinator.screenRecordingNoticeText(s)
        #expect(fx.contains("✋") && fx.contains("「結束 Slapper」") && fx.contains("畫面效果") && !fx.contains("簡約"), "\(fx)")
        s.motionCues.look = .simple
        let simple = VisualCoordinator.screenRecordingNoticeText(s)
        #expect(simple.contains("「結束 Slapper」") && simple.contains("暈車輔助的「簡約」外觀") && !simple.contains("畫面效果"), "\(simple)")
        s.lidEffects.enabled = true
        #expect(VisualCoordinator.screenRecordingNoticeText(s).contains("畫面效果和暈車輔助的「簡約」外觀"))
    }

    @Test("Low Power Mode notes say 暫停中, point at the switch in 進階 and disappear when it is on")
    func lowPowerNotes() {
        var s = SlapperSettings()
        s.motionCues.enabled = true
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: true, lidClosed: false)
                == "暫停中：低耗電模式開著。要照常使用，請打開「進階 › 低耗電模式時照常運作」。")
        s.motionCues.runInLowPowerMode = true
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: true, lidClosed: false) == nil)
        var f = SlapperSettings()
        f.lidEffects.enabled = true
        #expect(LidEffectsUILogic.pausedNote(settings: f, lowPowerMode: true)
                == "暫停中：低耗電模式開著。要照常使用，請打開「進階 › 低耗電模式時照常運作」。")
        f.lidEffects.runInLowPowerMode = true
        #expect(LidEffectsUILogic.pausedNote(settings: f, lowPowerMode: true) == nil)
        // The settings document gains the two keys without a schema bump: an old document decodes them as off.
        let old = Data(#"{"motionCues":{"enabled":true},"lidEffects":{"enabled":true}}"#.utf8)
        let decoded = SettingsCodecV2.decode(old)
        #expect(decoded.motionCues.enabled && !decoded.motionCues.runInLowPowerMode && !decoded.lidEffects.runInLowPowerMode)
    }
}

@MainActor
@Suite("Phase C fixes: Lid Effects rest in the coordinator (dry run)", .serialized)
struct LidRestCoordinatorTests {
    @Test("a lid parked at 85° stops the render loop and the overlay; moving it restarts")
    func parkedLidStops() async {
        let rig = VisualRig { s in
            s.lidEffects.enabled = true
            s.lidEffects.style = .drift
        }
        defer { rig.visual.shutdown() }
        rig.update()
        #expect(await rig.waitFor("lid effects prepared"), "\(rig.log.lines)")
        // Up to 20 s: the rest is detected by the main-queue render timer, which other suites may hold for a while.
        for _ in 0..<200 where rig.log.lines(containing: "lid resting at").isEmpty {
            rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 85, velocity: 0))
            rig.visual.lidMoved()
            await rig.wait(0.1)
        }
        #expect(!rig.log.lines(containing: "lid effects: lid resting at 85.0°").isEmpty, "\(rig.log.lines)")
        // The 10 Hz updates at the same angle do not restart it…
        let folds = rig.log.lines(containing: "lid effects fold starts").count
        for _ in 0..<10 {
            rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 85.03, velocity: 0))
            rig.visual.lidMoved()
            await rig.wait(0.05)
        }
        #expect(rig.log.lines(containing: "lid effects fold starts").count == folds)
        // …closing does.
        for a in stride(from: 80.0, through: 40, by: -5) {
            rig.angles.update(LidReading(t: MonotonicClock.now(), angle: a, velocity: -50))
            rig.visual.lidMoved()
            await rig.wait(0.05)
        }
        #expect(await rig.waitFor("lid effects fold starts at 4") || rig.log.lines(containing: "lid effects fold starts").count > folds,
                "\(rig.log.lines(containing: "lid effects"))")
    }
}

@Suite("Phase C fixes: the slap detector pauses while only Anti-Theft needs the accelerometer")
struct DetectorGateTests {
    /// 800 Hz samples: gravity plus one damped 150 Hz, 1 g impulse at `hit`.
    static func samples(from t0: Double, seconds: Double, hit: Double) -> [IMUSample] {
        var out: [IMUSample] = []
        var k = 0
        while Double(k) / 800 < seconds {
            let t = t0 + Double(k) / 800
            var a = SIMD3<Double>(0.075, 0.004, -1.006)
            if t >= hit, t - hit < 0.25 {
                let r = t - hit
                a += SIMD3<Double>(0.2, 0.1, 0.975) * (exp(-r / 0.02) * cos(2 * Double.pi * 150 * r))
            }
            out.append(IMUSample(t: t, x: a.x, y: a.y, z: a.z, seq: UInt16(truncatingIfNeeded: k)))
            k += 1
        }
        return out
    }

    @Test("setDetectorWanted(false): a real hit in the samples is not detected; back on, it is (after a fresh start)")
    func gate() throws {
        func run(wanted: Bool) throws -> (accepted: Int, log: TestLog) {
            var s = SlapperSettings()
            s.slap.cooldown = 0.1
            let clock = TestClock(1000)
            let log = TestLog("gate")
            let outcomes = Sink<PipelineOutcome>()
            let queue = DispatchQueue(label: "test.gate")
            let lib = PackLibrary(roots: [PackRoot(url: TestPaths.builtInPacks, source: .builtIn)])
            let pack = try lib.pack(id: "whiny")
            let pipeline = SlapPipeline(queue: queue, sound: RecordingSound(), config: PipelineConfig(settings: s, muted: true),
                                        log: log.logger, arbiter: nil, lidMotion: nil, hidIdle: { 10 }, clock: clock.closure,
                                        onOutcome: outcomes.closure, onFlash: { _ in })
            pipeline.setPlanner(pack: pack, packID: "whiny", options: SlapPlannerOptions(settings: s, packID: "whiny", pack: pack))
            pipeline.setDetectorWanted(wanted)
            for sample in Self.samples(from: 1000, seconds: 3, hit: 1002) {
                clock.now = sample.t + 0.001
                queue.sync { pipeline.handle(sample) }
            }
            queue.sync {}
            let n = outcomes.all.filter { if case .accepted = $0 { true } else { false } }.count
            return (n, log)
        }
        let on = try run(wanted: true)
        let off = try run(wanted: false)
        #expect(on.accepted == 1, "\(on.log.lines)")
        #expect(off.accepted == 0 && !off.log.lines(containing: "slap detector paused").isEmpty, "\(off.log.lines)")
    }
}
