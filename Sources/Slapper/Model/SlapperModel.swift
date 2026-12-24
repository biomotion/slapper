// SlapperModel.swift — the v2 app model (contract: owned by A-app in phase A, B-app in B, C-app in C).
//
// Replaced M1's AppModel. UI packages (A-ui, B-ui, C-ui) build their views against THIS API only. Stored,
// observable state is real; actions either act on the settings directly or forward to the controller
// (`handler`, AppController). Phase C actions (Anti-Theft, Motion Cues, Lid Effects) go to `phaseC` (also the
// AppController: its AntiTheftCoordinator / VisualCoordinator); without one (view tests) they do nothing.
// The UI and the coordinators both build against these members; adding is fine.
//
// Persistence: settings as one JSON document under SettingsCodecV2.key ("settings.v2", migrated once from
// M1's "settings.v1", which is never modified), the lifetime counter under "slapCount" (as in M1). The store is
// UserDefaults.standard, or the SLAPPER_DEFAULTS_SUITE suite for automated checks (AppServices).
import Foundation
import Observation
import AppKit
import ServiceManagement
import SwiftUI
import SlapCore
@preconcurrency import SlapHardware

// MARK: - Supporting state types

/// Live, non-persisted status shown in the menu panel and settings.
struct LiveStatus: Equatable {
    var accel: AccelState = .stopped
    var accelRateHz: Double = 0
    /// Why the accelerometer runs (EnergyPolicy reasons), for the about/debug page.
    var accelReasons: [String] = []
    var lid: LidServiceState = .stopped
    var lidAngle: Double? = nil
    var lidPhase: LidPhase? = nil
    var power: PowerSourceSnapshot? = nil
    var antiTheft: AntiTheftPhase = .disabled
    var alarmLevel: Int = 0
    var lastImpact: ImpactSummary? = nil
    var lastReject: RejectSummary? = nil
    var comboCount: Int = 0
    var comboTier: Int = 0
    /// Escalation heat 0...1 of the current slap pack (nil when the pack does not escalate).
    var escalationHeat: Double? = nil
}

enum PermissionStatus: String, Equatable {
    case notNeeded, unknown, granted, denied
}

struct PermissionsState: Equatable {
    var screenRecording: PermissionStatus = .notNeeded
    var camera: PermissionStatus = .notNeeded
    /// KeepAwakeGuard running (pmset disablesleep 1 by us).
    var keepAwakeActive = false
    /// SleepDisabled is on but no guard runs (left over after a reboot) — show the repair banner.
    var keepAwakeNeedsRepair = false
}

enum OnboardingStep: Int, CaseIterable, Equatable {
    case welcome, intent, slapTest, done
}

struct SlapTestState: Equatable {
    var running = false
    var detectedHits = 0
    var lastPeakG: Double? = nil
    /// Live gravity-removed |a| for the meter (≈20 Hz updates).
    var liveG: Double = 0
}

/// A USB device seen in this session (learn mode / "最近插入的裝置").
struct RecentUSBDevice: Identifiable, Equatable {
    var id: UInt64 { device.entryID }
    var device: USBDeviceInfo
    var edge: USBEdge
    var date: Date
    /// The rule that played for it, if any.
    var matchedRuleID: UUID?
}

enum NoticeAction: Equatable {
    case openScreenRecordingSettings, openLoginItemsSettings, repairKeepAwake, showPacksSettings, openLogFolder
    /// Opens Settings › 防盜 (phase C fix: keep-awake switched off at launch).
    case showAntiTheftSettings
}

/// 測試拍照 (Settings › 防盜 › 入侵者自拍): one still into the intruder folder.
enum SelfieTestState: Equatable {
    case idle, running
    case saved(URL)
    /// Why no photo was taken (shown under the button).
    case failed(String)
}

/// A banner in the menu panel / settings (muted run, pack problem, sentinel error, permission missing …).
struct AppNotice: Identifiable, Equatable {
    enum Kind: Equatable { case info, warning, error }
    var id: String
    var kind: Kind
    var text: String
    var action: NoticeAction? = nil
}

// MARK: - Controller seam

/// What the model forwards to the app controller (audio, sensors, pack index, import). Main actor only.
@MainActor
protocol SlapperModelHandler: AnyObject {
    func modelRescanPacks()
    func modelImportPacks(_ urls: [URL], suggestedName: String)
    func modelRemovePack(id: String)
    func modelPreviewSlapPack(id: String)
    /// The onboarding slap test started or stopped (sensor demand, pipeline test flag).
    func modelSlapTestChanged(running: Bool)
    /// Logging hooks (the model itself already applied the change).
    func modelCounterReset(lifetimeBefore: Int, sessionBefore: Int)
    func modelSettingsReset(includingCounter: Bool)
    func modelOnboardingFinished(intent: OnboardingIntent)
    /// A sound-slot preview (USB, open/close, creak, charger): resolved and played on the events queue.
    func modelPreview(_ ref: SoundRef, defaultKey: String, modePackID: String)
}

/// Phase C actions (C-app): Anti-Theft, Keep Awake, the camera, Screen Recording, Motion Cues, Lid Effects.
/// A separate protocol, so the Phase A/B test handlers stay as they are. Main actor only.
@MainActor
protocol PhaseCModelHandler: AnyObject {
    func modelArmAntiTheftNow()
    func modelDisarmAntiTheft() async
    func modelRequestCameraAccess() async
    func modelSetKeepAwake(_ on: Bool) async
    func modelRepairKeepAwake() async
    func modelTestSiren()
    func modelRequestScreenRecording()
    func modelRecenterMotionCues()
    func modelPlayLidEffectPreview()
    /// 測試拍照 (added in the phase C fixes; default: nothing).
    func modelTestSelfie() async
}

extension PhaseCModelHandler {
    func modelTestSelfie() async {}
}

// MARK: - Model

@MainActor
@Observable
final class SlapperModel {
    /// UserDefaults key of the lifetime counter (M1).
    static let slapCountKey = "slapCount"

    /// Persisted settings (SettingsCodecV2, UserDefaults "settings.v2").
    private(set) var settings = SlapperSettings()
    /// Lifetime slap counter (UserDefaults "slapCount", as in M1; survives Reset All Settings by default).
    private(set) var lifetimeSlaps = 0
    /// Slaps since launch.
    private(set) var sessionSlaps = 0
    var live = LiveStatus()
    var stats = SensorStats()
    var packs: [PackSummary] = []
    var packIssues: [PackLoadIssue] = []
    var recentUSBDevices: [RecentUSBDevice] = []
    /// Learn mode: the next attached device opens the rule editor pre-filled (USBIdentity.learnedMatch).
    var learnNextUSBDevice = false
    /// Set by the coordinator when learn mode captured a device; the USB tab shows the editor for it.
    var learnedRuleDraft: USBDeviceRule? = nil
    var permissions = PermissionsState()
    var onboardingStep: OnboardingStep = .welcome
    var slapTest = SlapTestState()
    var notices: [AppNotice] = []
    /// 測試拍照's last result (Settings › 防盜).
    var selfieTest: SelfieTestState = .idle
    /// Import in progress / last result line (音效包 tab).
    var importStatus: String? = nil
    /// SLAPPER_MUTE=1: output forced silent for this run (never persisted).
    let muted: Bool
    let logFileURL: URL

    // MARK: Added in A-app

    /// The crash sentinel (M1) as last reported by SensorSentinel: live, and the value it would restore.
    var sentinelRunning = false
    var sentinelRestoreUS: Int32? = nil
    /// True when this launch migrated "settings.v1" into "settings.v2" (logged by the controller).
    @ObservationIgnored private(set) var migratedFromV1 = false
    /// The migration had no "settings.v1" document: an M1 install with only "slapCount" (M1 defaults migrated).
    @ObservationIgnored private(set) var migratedFromM1Defaults = false
    /// The controller (audio, sensors, packs). Weak: AppServices owns both.
    @ObservationIgnored weak var handler: (any SlapperModelHandler)?
    /// Phase C actions (the same AppController). Weak.
    @ObservationIgnored weak var phaseC: (any PhaseCModelHandler)?
    @ObservationIgnored private let store: any KeyValueStore

    /// Called after every effective settings change (new, old). Set by the controller.
    @ObservationIgnored var onSettingsChange: ((SlapperSettings, SlapperSettings) -> Void)?

    /// Loads "settings.v2" (lenient), or migrates "settings.v1" once and persists the result as v2 (v1 stays),
    /// or starts from the defaults (SettingsCodecV2.launch).
    ///
    /// An M1 install that never changed a setting has no "settings.v1" document but does have "slapCount"; it is
    /// migrated from M1's defaults (AppSettings()), so an existing user keeps M1's behaviour where v2 has the same
    /// field (e.g. cooldown 0.75 s) and does not see the onboarding again. A fresh install writes its defaults
    /// as "settings.v2" right away, so its own "slapCount" never makes a later launch take it for an M1 install.
    init(store: any KeyValueStore, muted: Bool, logFileURL: URL) {
        self.store = store
        self.muted = muted
        self.logFileURL = logFileURL
        let v2Data = store.data(forKey: SettingsCodecV2.key)
        let v1 = store.data(forKey: SettingsCodecV2.legacyKey).map { SettingsCodec.decode($0) }
        let launch = SettingsCodecV2.launch(v2Data: v2Data, v1: v1,
                                            hasLegacyCounter: store.object(forKey: Self.slapCountKey) != nil)
        settings = launch.settings
        migratedFromV1 = launch.migrated
        migratedFromM1Defaults = launch.fromM1Defaults
        if launch.persist, let data = SettingsCodecV2.encode(launch.settings) {
            store.set(data, forKey: SettingsCodecV2.key)
        }
        lifetimeSlaps = max(0, store.integer(forKey: Self.slapCountKey))
    }

    // MARK: Settings

    /// Applies a change, sanitises, persists and notifies — only if something actually changed.
    func update(_ change: (inout SlapperSettings) -> Void) {
        var next = settings
        change(&next)
        next = next.sanitized()
        guard next != settings else { return }
        let old = settings
        settings = next
        if let data = SettingsCodecV2.encode(next) { store.set(data, forKey: SettingsCodecV2.key) }
        onSettingsChange?(next, old)
    }

    /// Two-way binding for views: `Toggle("USB", isOn: model.binding(\.usb.enabled))`.
    func binding<T>(_ keyPath: WritableKeyPath<SlapperSettings, T>) -> Binding<T> {
        Binding(get: { self.settings[keyPath: keyPath] },
                set: { value in self.update { $0[keyPath: keyPath] = value } })
    }

    /// Volume actually used for playback (0 while muted).
    var effectiveMasterVolume: Double { muted ? 0 : settings.general.masterVolume }

    /// Text after the menu-bar icon per general.menuBarDisplay ("400", "104°"), nil for icon only.
    var menuBarText: String? {
        switch settings.general.menuBarDisplay {
        case .slapCount: L10n.count(lifetimeSlaps)
        case .lidAngle: live.lidAngle.map { "\(Int($0.rounded()))°" } ?? "—°"
        case .iconOnly: nil
        }
    }

    /// SF Symbol for the menu-bar item (M1 rules + alarm state).
    var menuBarSymbol: String {
        if live.antiTheft == .alarming { return "light.beacon.max.fill" }
        if !settings.slap.enabled && !slapTest.running { return "hand.raised.slash" }
        switch live.accel {
        case .failed: return "exclamationmark.triangle.fill"
        case .stalled: return "hand.raised"
        default: return "hand.raised.fill"
        }
    }

    // MARK: Counters and reset

    func resetCount() {
        let before = (lifetimeSlaps, sessionSlaps)
        lifetimeSlaps = 0
        sessionSlaps = 0
        store.set(0, forKey: Self.slapCountKey)
        live.lastImpact = nil
        live.lastReject = nil
        handler?.modelCounterReset(lifetimeBefore: before.0, sessionBefore: before.1)
    }

    /// Anti-Theft is counting down, armed or alarming (倒數中／警戒中／警報中): turning it off (or weakening it) needs
    /// 解除警戒… (Touch ID / password) first, so the settings actions below never switch it off on their own. The
    /// menu panel also asks before 結束 Slapper while this is true (quitting disarms).
    var antiTheftProtecting: Bool { AntiTheftUILogic.canDisarm(live.antiTheft) }

    /// "Reset All Settings": SlapperSettings.resetAll(); also the counter when `includingCounter`. While Anti-Theft
    /// protects the Mac (antiTheftProtecting) its settings are kept as they are: only 解除警戒… turns it off.
    func resetAllSettings(includingCounter: Bool) {
        let keepAntiTheft = antiTheftProtecting
        update { s in
            let antiTheft = s.antiTheft
            s = s.resetAll()
            if keepAntiTheft { s.antiTheft = antiTheft }
        }
        if includingCounter { resetCount() }
        handler?.modelSettingsReset(includingCounter: includingCounter)
    }

    // MARK: Packs

    func rescanPacks() { handler?.modelRescanPacks() }

    /// Drag-and-drop / NSOpenPanel result → PackImportPlanner + PackImporter on a background task.
    func importPacks(_ urls: [URL], suggestedName: String) {
        guard !urls.isEmpty else { return }
        handler?.modelImportPacks(urls, suggestedName: suggestedName)
    }

    /// User packs only (moved to the Trash).
    func removePack(id: String) {
        guard packs.first(where: { $0.id == id })?.isDeletable == true else { return }
        handler?.modelRemovePack(id: id)
    }

    func revealPack(id: String) {
        guard let pack = packs.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([pack.directory])
    }

    /// Preview a slap pack (SlapPlanner.preview) at the master volume.
    func previewSlapPack(id: String) { handler?.modelPreviewSlapPack(id: id) }

    /// Preview a sound slot (USB rule, lid, charger, siren …).
    /// Volume = the slot's mode volume × master (muted runs: logged only). Loop keys (lid.creak) play their file
    /// once, never as a loop.
    func preview(_ ref: SoundRef, defaultKey: String, modePackID: String) {
        handler?.modelPreview(ref, defaultKey: defaultKey, modePackID: modePackID)
    }

    func acknowledgeWarning(packID: String) {
        update { s in
            if !s.general.acknowledgedPackWarnings.contains(packID) { s.general.acknowledgedPackWarnings.append(packID) }
        }
    }

    // MARK: Onboarding

    func startSlapTest() {
        guard !slapTest.running else { return }
        slapTest = SlapTestState(running: true)
        handler?.modelSlapTestChanged(running: true)
    }

    func stopSlapTest() {
        guard slapTest.running else { return }
        slapTest.running = false
        slapTest.liveG = 0
        handler?.modelSlapTestChanged(running: false)
    }

    /// Applies the intent (slap / antiTheft / both → mode switches) and marks onboarding version 1 complete. While
    /// Anti-Theft protects the Mac (antiTheftProtecting) the intent never switches it off. On a re-run the view
    /// pre-selects the intent matching the current switches (OnboardingFlow.preselectedIntent).
    func finishOnboarding(intent: OnboardingIntent) {
        let keepAntiTheft = antiTheftProtecting
        update { s in
            s.general.onboardingIntent = intent
            s.general.onboardingCompletedVersion = max(s.general.onboardingCompletedVersion, OnboardingFlow.currentVersion)
            s.slap.enabled = intent != .antiTheft
            s.antiTheft.enabled = intent != .slap || (keepAntiTheft && s.antiTheft.enabled)
        }
        onboardingStep = .done
        handler?.modelOnboardingFinished(intent: intent)
    }

    func showOnboardingAgain() {
        stopSlapTest()
        slapTest = SlapTestState()
        onboardingStep = .welcome
    }

    // MARK: Pipeline results (controller → model, main actor)

    func apply(_ outcome: PipelineOutcome) {
        switch outcome {
        case .accepted(let summary, let state):
            lifetimeSlaps += 1
            sessionSlaps += 1
            store.set(lifetimeSlaps, forKey: Self.slapCountKey)
            live.lastImpact = summary
            applyModeState(state)
        case .rejected(let reject):
            live.lastReject = reject
        case .stats(let s):
            stats = s
            live.accelRateHz = s.rateHz
        case .modeState(let state):
            applyModeState(state)
        case .slapTestHit(let peakG):
            guard slapTest.running else { return }
            slapTest.detectedHits += 1
            slapTest.lastPeakG = max(slapTest.lastPeakG ?? 0, peakG)
        case .slapTestLevel(let g):
            guard slapTest.running else { return }
            slapTest.liveG = g
        }
    }

    private func applyModeState(_ state: SlapModeState) {
        if live.comboCount != state.comboCount { live.comboCount = state.comboCount }
        if live.comboTier != state.comboTier { live.comboTier = state.comboTier }
        if live.escalationHeat != state.escalationHeat { live.escalationHeat = state.escalationHeat }
    }

    // MARK: Notices

    /// Adds or replaces the notice with `notice.id`.
    func setNotice(_ notice: AppNotice) {
        if let i = notices.firstIndex(where: { $0.id == notice.id }) {
            if notices[i] != notice { notices[i] = notice }
        } else {
            notices.append(notice)
        }
    }

    func removeNotice(id: String) {
        if notices.contains(where: { $0.id == id }) { notices.removeAll { $0.id == id } }
    }

    // MARK: USB rules

    /// Appends the rule (a rule with the same id is replaced in place instead).
    func addRule(_ rule: USBDeviceRule) {
        update { s in
            if let i = s.usb.rules.firstIndex(where: { $0.id == rule.id }) { s.usb.rules[i] = rule } else { s.usb.rules.append(rule) }
        }
    }

    /// Replaces the rule with the same id (no-op if it is gone).
    func updateRule(_ rule: USBDeviceRule) {
        update { s in
            if let i = s.usb.rules.firstIndex(where: { $0.id == rule.id }) { s.usb.rules[i] = rule }
        }
    }

    func removeRule(id: UUID) {
        update { s in s.usb.rules.removeAll { $0.id == id } }
    }

    /// A rule draft for a recent device (USBIdentity.learnedMatch, name = product name).
    func ruleDraft(for device: RecentUSBDevice) -> USBDeviceRule {
        USBIdentity.learnedRule(for: device.device)
    }

    // MARK: Anti-Theft

    /// Menu / settings 「立即開始警戒」: the countdown starts now (armingDelay), the screen stays unlocked.
    func armAntiTheftNow() { phaseC?.modelArmAntiTheftNow() }
    /// OwnerAuthenticator (Touch ID / password) then disarm. live.antiTheft leaves arming/armed/alarming on success.
    func disarmAntiTheft() async { await phaseC?.modelDisarmAntiTheft() }
    /// Camera permission prompt (user action: switching 入侵者自拍 on). Updates permissions.camera.
    func requestCameraAccess() async { await phaseC?.modelRequestCameraAccess() }
    /// Admin prompt (explicit click only). On success settings.antiTheft.keepAwakeLidClosed = true and
    /// permissions.keepAwakeActive; off never prompts while the guard runs.
    func setKeepAwake(_ on: Bool) async { await phaseC?.modelSetKeepAwake(on) }
    func repairKeepAwake() async { await phaseC?.modelRepairKeepAwake() }
    /// A few seconds of the selected siren at level 1 and the alarm's own gain (the system volume is not touched).
    func testSiren() { phaseC?.modelTestSiren() }
    /// 測試拍照: one still with the front camera into the intruder folder (camera allowed; SLAPPER_SAFE_MODE never
    /// opens the camera). The result is `selfieTest`.
    func testSelfie() async { await phaseC?.modelTestSelfie() }

    // MARK: Visual

    func requestScreenRecording() { phaseC?.modelRequestScreenRecording() }
    func recenterMotionCues() { phaseC?.modelRecenterMotionCues() }
    /// Motion Cues back to the defaults; the on/off switch is kept.
    func resetMotionCues() {
        update { s in
            let on = s.motionCues.enabled
            s.motionCues = MotionCuesSettings()
            s.motionCues.enabled = on
        }
    }
    /// Lid Effects "▶ Play preview": the settings card animates progress 0 → 1 → 0 itself (no capture); the app logs
    /// it and previews the creak when it is part of the effect.
    func playLidEffectPreview() { phaseC?.modelPlayLidEffectPreview() }

    // MARK: Notices

    func perform(_ action: NoticeAction) {
        switch action {
        case .openLoginItemsSettings:
            SMAppService.openSystemSettingsLoginItems()
        case .openLogFolder:
            NSWorkspace.shared.activateFileViewerSelecting([logFileURL])
        case .showPacksSettings:
            SettingsNavigation.shared.tab = .packs      // the caller opens the window (it has openSettings)
        case .showAntiTheftSettings:
            SettingsNavigation.shared.tab = .antiTheft
        case .openScreenRecordingSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        case .repairKeepAwake:
            Task { @MainActor in await self.repairKeepAwake() }     // admin prompt: the notice's button was clicked
        }
    }
}
