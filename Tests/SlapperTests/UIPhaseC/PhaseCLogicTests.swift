// PhaseCLogicTests.swift — (C-ui) the pure decisions and formatters behind the 防盜 / 暈車輔助 / 畫面效果 tabs and the
// new menu rows: labels, picker choices, permission rows, preview math (progress, frame, playback, transform)
// and the Motion Cues band layout. No window, no system call. Tests named "(after merge)" check the UX pass's final
// wording of strings owned by the other two packages (L10n, menu panel, onboarding, about); they pass once all three
// are merged.
import AppKit
import Foundation
import QuartzCore
import Testing
@testable import Slapper
import SlapCore

@Suite("C-ui logic")
@MainActor
struct PhaseCLogicTests {
    // MARK: Formatters

    @Test("durations, seconds, points, counts")
    func formatters() {
        #expect(L10n.duration(0) == "立刻")
        #expect(L10n.duration(5) == "5 秒")
        #expect(L10n.duration(10) == "10 秒")
        #expect(L10n.duration(60) == "1 分鐘")
        #expect(L10n.duration(90) == "1 分 30 秒")
        #expect(L10n.duration(120) == "2 分鐘")
        #expect(L10n.duration(600) == "10 分鐘")
        #expect(L10n.duration(.nan) == "—")
        #expect(L10n.shortSeconds(1.5) == "1.5 秒")
        #expect(L10n.shortSeconds(2) == "2 秒")
        #expect(L10n.shortSeconds(0.5) == "0.5 秒")
        #expect(L10n.points(42) == "42 pt")
        #expect(L10n.dotsPerSide(8) == "每側 8 顆")
        #expect(L10n.photoCount(3) == "3 張")
        #expect(L10n.multiplier(1) == "100%" && L10n.multiplier(1.5) == "150%")
    }

    @Test("anti-theft status line per phase: 待命中 / 倒數中 / 警戒中 / 警報中 (after merge)")
    func antiTheftStatus() {
        var s = AntiTheftSettings()
        #expect(L10n.antiTheftStatus(phase: .disabled, level: 0, settings: s) == "鎖定螢幕後有人動電腦就響警笛")
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: s) == "待命中：鎖定螢幕 10 秒後開始警戒")
        #expect(L10n.antiTheftStatus(phase: .arming, level: 0, settings: s) == "倒數中：10 秒後開始警戒")
        #expect(L10n.antiTheftStatus(phase: .armed, level: 0, settings: s) == "警戒中：有人動電腦就會響")
        #expect(L10n.antiTheftStatus(phase: .alarming, level: 3, settings: s) == "警報中！第 3 級")
        #expect(L10n.antiTheftStatus(phase: .alarming, level: 0, settings: s) == "警報中！")
        s.armingDelay = 0
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: s) == "待命中：鎖定螢幕就開始警戒")
        s.armOnLock = false
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: s) == "待命中：按「立即開始警戒」才會開始")
        #expect(AntiTheftPhase.allCases.map(L10n.antiTheftPhase) == ["關閉", "待命中", "倒數中", "警戒中", "警報中"])
        for p in AntiTheftPhase.allCases {
            #expect(!L10n.antiTheftStatus(phase: p, level: 1, settings: AntiTheftSettings()).contains("武裝"))
        }
    }

    @Test("siren, look, style, sensitivity labels are distinct and complete (after merge)")
    func labels() {
        #expect(Set(AlarmSiren.allCases.map { L10n.siren($0) }).count == AlarmSiren.allCases.count)
        #expect(L10n.siren(.siren3) == "警笛 3：汽車防盜器")
        #expect(L10n.siren(.siren3, builtInPack: false) == "警笛 3")
        #expect(L10n.siren(.voicePack) == "用拍打音效包的聲音")
        #expect(Set(MotionCueLook.allCases.map(L10n.motionCueLook)).count == 4)
        #expect(MotionCueLook.allCases.map(L10n.motionCueLookEnglish) == ["Lava", "Ice", "Beacon", "Simple"])
        #expect(L10n.motionCueLookDescription(.simple).contains("螢幕錄製"))
        #expect(MotionCueSensitivity.allCases.map(L10n.motionCueSensitivity) == ["溫和", "平衡", "靈敏"])
        #expect(MotionCueSensitivity.allCases.allSatisfy { !L10n.motionCueSensitivityDescription($0).contains("×") })
        #expect(LidEffectStyle.allCases.map(L10n.lidEffectStyle) == ["無", "流動", "暮色", "薄霧"])
        #expect(LidEffectStyle.allCases.compactMap(L10n.lidEffectStyleEnglish) == ["Drift", "Dusk", "Mist"])
        #expect(L10n.lidEffectStyleDescription(.none) == "沒有畫面效果。")
        #expect(L10n.lidEffectCustomization(.custom) == "自訂" && L10n.lidEffectCustomization(.defaults) == "預設")
    }

    // MARK: Anti-Theft

    @Test("picker choices keep a stored value that is not in the list")
    func choices() {
        #expect(AntiTheftUILogic.armingDelayChoices(current: 10) == [0, 5, 10, 30, 60])
        #expect(AntiTheftUILogic.armingDelayChoices(current: 45) == [0, 5, 10, 30, 45, 60])
        #expect(AntiTheftUILogic.armingDelayChoices(current: 120) == [0, 5, 10, 30, 60, 120])
        #expect(AntiTheftUILogic.armingDelayChoices(current: 999) == [0, 5, 10, 30, 60])   // outside 0…300
        #expect(AntiTheftUILogic.armingDelayChoices(current: .nan) == [0, 5, 10, 30, 60])
        #expect(AntiTheftUILogic.maxAlarmChoices(current: 120) == [30, 60, 120, 300, 600])
        #expect(AntiTheftUILogic.maxAlarmChoices(current: 15) == [15, 30, 60, 120, 300, 600])
        // The defaults are offered as they are.
        #expect(AntiTheftUILogic.armingDelayChoices.contains(AntiTheftSettings().armingDelay))
        #expect(AntiTheftUILogic.maxAlarmChoices.contains(AntiTheftSettings().maxAlarmSeconds))
    }

    @Test("arm / disarm availability per phase")
    func armDisarm() {
        #expect(AntiTheftPhase.allCases.filter(AntiTheftUILogic.canArmNow) == [.idle])
        #expect(AntiTheftPhase.allCases.filter(AntiTheftUILogic.canDisarm) == [.arming, .armed, .alarming])
    }

    @Test("tamper readout follows TamperConfig's documented mapping (geometric, monotonic)")
    func tamper() {
        let lo = AntiTheftUILogic.tamperThresholds(sensitivity: 0)
        let hi = AntiTheftUILogic.tamperThresholds(sensitivity: 1)
        let mid = AntiTheftUILogic.tamperThresholds(sensitivity: 0.5)
        #expect(abs(lo.linearG - 0.25) < 1e-12 && abs(lo.tiltDegrees - 20) < 1e-12)
        #expect(abs(hi.linearG - 0.02) < 1e-12 && abs(hi.tiltDegrees - 3) < 1e-12)
        #expect(abs(mid.linearG - (0.25 * 0.02).squareRoot()) < 1e-12)
        #expect(abs(mid.tiltDegrees - (20.0 * 3).squareRoot()) < 1e-12)
        var prev = lo
        for k in 1...20 {
            let t = AntiTheftUILogic.tamperThresholds(sensitivity: Double(k) / 20)
            #expect(t.linearG < prev.linearG && t.tiltDegrees < prev.tiltDegrees)
            prev = t
        }
        #expect(AntiTheftUILogic.tamperThresholds(sensitivity: 3).linearG == hi.linearG)
        #expect(L10n.tamperReadout(0.5) == "適中 · 約 0.071 g 或傾斜 8°")
        #expect(L10n.tamperSensitivity(0) == "很遲鈍" && L10n.tamperSensitivity(1) == "很敏感")
    }

    @Test("siren and voice pack candidates, fallback note")
    func sirenPacks() {
        let packs = Fixture.packs()
        let sirens = AntiTheftUILogic.sirenPacks(packs, current: "alarm").map(\.id)
        #expect(sirens == ["alarm"])
        let voices = AntiTheftUILogic.voicePacks(packs, current: "whiny").map(\.id)
        #expect(voices.contains("whiny") && voices.contains("scream") && voices.contains("custom-cat"))
        #expect(!voices.contains("alarm") && !voices.contains("usb") && !voices.contains("lid") && !voices.contains("creak"))
        // A custom siren pack with only siren1.
        let custom = PackSummary(id: "custom-horn", name: "喇叭", category: .custom, playMode: .random,
                                 keys: ["alarm.siren1"], fileCount: 1, source: .user, directory: Fixture.customDir)
        #expect(AntiTheftUILogic.sirenPacks(packs + [custom], current: "alarm").map(\.id) == ["alarm", "custom-horn"])
        #expect(AntiTheftUILogic.sirenFallbackNote(siren: .siren1, pack: custom) == nil)
        #expect(AntiTheftUILogic.sirenFallbackNote(siren: .siren2, pack: custom) == "「喇叭」沒有「警笛 2」，會改用內建「防盜警報」的同一種警笛。")
        #expect(AntiTheftUILogic.sirenFallbackNote(siren: .voicePack, pack: custom) == nil)
        #expect(AntiTheftUILogic.sirenFallbackNote(siren: .siren2, pack: packs.first { $0.id == "alarm" }) == nil)
        #expect(AntiTheftUILogic.sirenKey(.siren2) == "alarm.siren2" && AntiTheftUILogic.sirenKey(.voicePack) == nil)
    }

    @Test("wallpaper choice, camera prompt and warnings, keep-awake status")
    func wallpaperCameraKeepAwake() {
        #expect(AntiTheftUILogic.wallpaper(path: nil, fileExists: { _ in true }) == .generated)
        #expect(AntiTheftUILogic.wallpaper(path: "  ", fileExists: { _ in true }) == .generated)
        #expect(AntiTheftUILogic.wallpaper(path: "/x/a.png", fileExists: { _ in true }) == .custom(URL(fileURLWithPath: "/x/a.png")))
        #expect(AntiTheftUILogic.wallpaper(path: "/x/a.png", fileExists: { _ in false }) == .missing("/x/a.png"))

        #expect(AntiTheftUILogic.shouldRequestCamera(turningOn: true, status: .notNeeded))
        #expect(AntiTheftUILogic.shouldRequestCamera(turningOn: true, status: .unknown))
        #expect(!AntiTheftUILogic.shouldRequestCamera(turningOn: true, status: .granted))
        #expect(!AntiTheftUILogic.shouldRequestCamera(turningOn: true, status: .denied))
        #expect(!AntiTheftUILogic.shouldRequestCamera(turningOn: false, status: .unknown))
        #expect(AntiTheftUILogic.cameraWarning(selfieEnabled: false, status: .denied) == nil)
        #expect(AntiTheftUILogic.cameraWarning(selfieEnabled: true, status: .granted) == nil)
        #expect(AntiTheftUILogic.cameraWarning(selfieEnabled: true, status: .denied)?.contains("不會拍照") == true)
        #expect(AntiTheftUILogic.cameraWarning(selfieEnabled: true, status: .unknown)?.contains("允許使用相機") == true)

        #expect(AntiTheftUILogic.keepAwakeStatus(enabled: true, active: true, phase: .armed).contains("生效中"))
        #expect(AntiTheftUILogic.keepAwakeStatus(enabled: false, active: false, phase: .armed).hasPrefix("關閉"))
        #expect(AntiTheftUILogic.keepAwakeStatus(enabled: true, active: true, phase: .alarming).contains("防盜繼續偵測"))
        for phase in AntiTheftPhase.allCases {
            #expect(AntiTheftUILogic.keepAwakeStatus(enabled: true, active: false, phase: phase).contains("沒有生效"))
        }
        #expect(AntiTheftSettingsTab.delayPhrase(0) == "立刻" && AntiTheftSettingsTab.delayPhrase(30) == "30 秒後")
        #expect(AntiTheftSettingsTab.sirenTestWarning(volume: 0.8, muted: false).contains("80%"))
        #expect(AntiTheftSettingsTab.sirenTestWarning(volume: 0.8, muted: true) == "靜音中，不會真的發出聲音。")
        #expect(AntiTheftSettingsTab.keepAwakeWarning.contains("過熱") && AntiTheftSettingsTab.keepAwakeWarning.contains("管理員密碼"))
        #expect(AntiTheftSettingsTab.keepAwakeWarning.contains("不只警戒時"))
        #expect(AntiTheftUILogic.keepAwakeStatus(enabled: true, active: false, phase: .idle) == "已打開，但目前沒有生效，闔上蓋子會照常睡眠。")
    }

    @Test("UX pass: wallpaper title, triggers lock, no-trigger warning, the 打開後的預設 line, iCloud Drive check")
    func uxPassLogic() {
        #expect(AntiTheftSettingsTab.wallpaperTitle(.generated) == "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）")
        #expect(AntiTheftSettingsTab.wallpaperTitle(.missing("/x.png")) == "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）")
        #expect(AntiTheftSettingsTab.wallpaperTitle(.custom(URL(fileURLWithPath: "/a/b/我的.png"))) == "自訂圖片：我的.png")
        #expect(AntiTheftPhase.allCases.filter(AntiTheftUILogic.triggersLocked) == [.arming, .armed, .alarming])
        var s = AntiTheftSettings()
        #expect(!AntiTheftUILogic.noTriggers(s, lidAvailable: true) && !AntiTheftUILogic.noTriggers(s, lidAvailable: false))
        s.motionTriggers = false
        #expect(!AntiTheftUILogic.noTriggers(s, lidAvailable: true))
        #expect(AntiTheftUILogic.noTriggers(s, lidAvailable: false))            // the lid switch alone cannot fire
        s.lidTriggers = false
        #expect(AntiTheftUILogic.noTriggers(s, lidAvailable: true))
        s.usbTriggers = true
        #expect(!AntiTheftUILogic.noTriggers(s, lidAvailable: true))
        s.usbTriggers = false
        s.powerUnplugTriggers = true
        #expect(!AntiTheftUILogic.noTriggers(s, lidAvailable: true))
        // 打開後的預設 (exact with the shipped settings; honest once the user changed them).
        #expect(AntiTheftUILogic.whenOnSummary(AntiTheftSettings())
                == "打開後的預設：鎖定螢幕 10 秒後開始警戒、鎖定畫面換成警報桌布、警報時調大系統音量。打開後都可以調整。")
        var changed = AntiTheftSettings()
        changed.armingDelay = 30
        changed.swapWallpaper = false
        #expect(AntiTheftUILogic.whenOnSummary(changed) == "打開後：鎖定螢幕 30 秒後開始警戒、警報時調大系統音量。打開後都可以調整。")
        changed.armOnLock = false
        changed.overrideSystemVolume = false
        #expect(AntiTheftUILogic.whenOnSummary(changed) == "打開後：按「立即開始警戒」才會開始。打開後都可以調整。")
        changed = AntiTheftSettings()
        changed.armingDelay = 0
        #expect(AntiTheftUILogic.whenOnSummary(changed).hasPrefix("打開後：鎖定螢幕就開始警戒、"))
        // iCloud Drive: a read-only folder check, never under an automated run.
        let home = URL(fileURLWithPath: "/Users/someone")
        var asked: [String] = []
        let found = AntiTheftUILogic.iCloudDriveFound(environment: [:], home: home, isDirectory: { asked.append($0.path); return true })
        #expect(found == true && asked == ["/Users/someone/Library/Mobile Documents/com~apple~CloudDocs"])
        #expect(AntiTheftUILogic.iCloudDriveFound(environment: [:], home: home, isDirectory: { _ in false }) == false)
        for automated in [["SLAPPER_SAFE_MODE": "1"], ["SLAPPER_SELFIE_DRY_RUN": "yes"], ["SLAPPER_INTRUDER_DIR": "/tmp/x"]] {
            #expect(AntiTheftUILogic.iCloudDriveFound(environment: automated, home: home, isDirectory: { _ in Issue.record("checked"); return true }) == nil)
        }
        #expect(AntiTheftUILogic.iCloudDriveFound(environment: ["SLAPPER_SAFE_MODE": "0"], home: home, isDirectory: { _ in true }) == true)
        var overridden: [String] = []
        #expect(AntiTheftUILogic.iCloudDriveFound(environment: ["SLAPPER_SAFE_MODE": "1", "SLAPPER_ICLOUD_DIR": "/tmp/cloud"], home: home,
                                                  isDirectory: { overridden.append($0.path); return false }) == false)
        #expect(overridden == ["/tmp/cloud"])
    }

    // MARK: Permissions, Motion Cues, Lid Effects

    @Test("screen recording is needed by a Lid Effects style or the Simple look only")
    func screenRecording() {
        var s = SlapperSettings()
        #expect(!PermissionUILogic.screenRecordingNeeded(s))
        s.lidEffects.enabled = true
        #expect(PermissionUILogic.screenRecordingNeeded(s))
        s.lidEffects.style = .none
        #expect(!PermissionUILogic.screenRecordingNeeded(s))
        s.motionCues.enabled = true
        #expect(!PermissionUILogic.screenRecordingNeeded(s))
        s.motionCues.look = .simple
        #expect(PermissionUILogic.screenRecordingNeeded(s))
        #expect(PermissionUILogic.screenRecording(needed: false, status: .denied) == .notNeeded)
        #expect(PermissionUILogic.screenRecording(needed: true, status: .granted) == .granted)
        #expect(PermissionUILogic.screenRecording(needed: true, status: .denied) == .denied)
        #expect(PermissionUILogic.screenRecording(needed: true, status: .unknown) == .ask)
        #expect(PermissionUILogic.screenRecording(needed: true, status: .notNeeded) == .ask)
        #expect(Set([PermissionUILogic.State.notNeeded, .granted, .ask, .denied].map(L10n.screenRecordingStatus)).count == 4)
    }

    @Test("Motion Cues: reset availability, paused notes, needs Screen Recording")
    func motionCues() {
        var m = MotionCuesSettings()
        #expect(MotionCuesUILogic.isDefault(m))
        m.enabled = true
        #expect(MotionCuesUILogic.isDefault(m))
        m.size = 30
        #expect(!MotionCuesUILogic.isDefault(m))
        #expect(MotionCueLook.allCases.filter(MotionCuesUILogic.needsScreenRecording) == [.simple])
        var s = SlapperSettings()
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: true, lidClosed: true) == nil)
        s.motionCues.enabled = true
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: false, lidClosed: false) == nil)
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: true, lidClosed: false)?.contains("低耗電") == true)
        #expect(MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: false, lidClosed: true)?.contains("內建螢幕") == true)
        for note in [MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: true, lidClosed: false),
                     MotionCuesUILogic.pausedNote(settings: s, lowPowerMode: false, lidClosed: true)] {
            #expect(note?.hasPrefix("暫停中：") == true, "\(String(describing: note))")
        }
        #expect(MotionCuesUILogic.sizeRange == SettingsLimits.motionCueSize && MotionCuesUILogic.dotsRange == SettingsLimits.motionCueDotsPerSide)
    }

    @Test("Lid Effects: effective params (defaults vs custom), paused notes")
    func lidEffects() {
        var fx = LidEffectsSettings()
        #expect(LidEffectsUILogic.effectiveParams(fx) == LidEffectStyleParams.builtIn(.drift))
        fx.custom.tilt = 2
        fx.custom.blur = 0.5
        fx.custom.shade = 0
        #expect(LidEffectsUILogic.effectiveParams(fx) == LidEffectStyleParams.builtIn(.drift))   // Defaults ignore custom
        fx.customization = .custom
        let p = LidEffectsUILogic.effectiveParams(fx)!
        #expect(abs(p.maxTiltDegrees - 144) < 1e-9 && abs(p.blurStrength - 0.425) < 1e-9 && p.maxShade == 0)
        #expect(LidEffectsUILogic.effectiveParams(fx, style: LidEffectStyle.none) == nil)
        var s = SlapperSettings()
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: true) == nil)
        s.lidEffects.enabled = true
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: false) == nil)
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: true)?.contains("低耗電") == true)
        s.motionCues.enabled = true
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: false)?.contains("暈車輔助") == true)
        // The UI's rule matches EnergyPolicy's mutual exclusion.
        #expect(!EnergyPolicy.lidEffectsActive(s, SystemContext()))
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: false) == "暫停中：暈車輔助開著（兩者不能同時使用）。關掉暈車輔助就會恢復。")
        // The legacy style None no longer reads as "nothing to say": it is a pause with its reason.
        s.lidEffects.style = .none
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: true) == "暫停中：還沒有選樣式。")
        s.lidEffects.enabled = false
        #expect(LidEffectsUILogic.pausedNote(settings: s, lowPowerMode: true) == nil)
        #expect(LidEffectsUILogic.engageRange == SettingsLimits.lidEffectsEngageAngle)
        #expect(LidEffectsUILogic.multiplierRange == SettingsLimits.lidEffectsMultiplier)
    }

    // MARK: Preview math

    @Test("progress: engage → 0, closed → 1, linear between, clamped, NaN-safe")
    func progress() {
        typealias M = LidEffectPreviewMath
        #expect(M.progress(angle: 90, engageAngle: 90) == 0)
        #expect(M.progress(angle: 120, engageAngle: 90) == 0)
        #expect(M.progress(angle: 3, engageAngle: 90) == 1)
        #expect(M.progress(angle: 0, engageAngle: 90) == 1)
        #expect(abs(M.progress(angle: 46.5, engageAngle: 90) - 0.5) < 1e-12)
        #expect(M.progress(angle: .nan, engageAngle: 90) == 0)
        #expect(M.progress(angle: 10, engageAngle: 2) == 0)
        for a in stride(from: 0.0, through: 130, by: 5) {
            let p = M.progress(angle: a, engageAngle: 90)
            #expect(abs(M.progress(angle: M.angle(forProgress: p, engageAngle: 90), engageAngle: 90) - p) < 1e-9)
        }
        #expect(M.smoothstep(0) == 0 && M.smoothstep(1) == 1 && M.smoothstep(0.5) == 0.5)
        #expect(M.smoothstep(-1) == 0 && M.smoothstep(2) == 1)
        var prev = -1.0
        for k in 0...20 {
            let v = M.smoothstep(Double(k) / 20)
            #expect(v >= prev)
            prev = v
        }
    }

    @Test("frame: the style constants at full progress, scaled by i, custom multipliers, hidden for None")
    func frame() {
        typealias M = LidEffectPreviewMath
        var fx = LidEffectsSettings()
        for style in [LidEffectStyle.drift, .dusk, .mist] {
            fx.style = style
            let b = LidEffectStyleParams.builtIn(style)!
            let f = M.frame(i: 1, settings: fx)
            #expect(abs(f.tiltDegrees - b.maxTiltDegrees) < 1e-9)
            #expect(abs(f.blurOpacity - min(1, b.blurStrength)) < 1e-9)
            #expect(abs(f.shadeOpacity - b.maxShade) < 1e-9)
            #expect(abs(f.featherFraction - 0.22) < 1e-9)
            #expect(f.blurLayers.map(\.radiusFraction) == [0.007, 0.018, 0.038])
            let half = M.frame(i: 0.5, settings: fx)
            #expect(abs(half.tiltDegrees - b.maxTiltDegrees / 2) < 1e-9)
            #expect(abs(half.shadeOpacity - b.maxShade / 2) < 1e-9)
            #expect(M.frame(i: 0, settings: fx) == .hidden)
        }
        fx.style = .mist
        #expect(M.frame(i: 1, settings: fx).blurOpacity == 1)                 // 1.30 capped
        #expect(abs(M.frame(i: 0.5, settings: fx).blurOpacity - 0.65) < 1e-9)
        fx.style = .none
        #expect(M.frame(i: 1, settings: fx) == .hidden)
        fx.style = .dusk
        fx.customization = .custom
        fx.custom.tilt = 2
        fx.custom.shade = 2
        let c = M.frame(i: 1, settings: fx)
        #expect(c.tiltDegrees == M.maxPreviewTilt)                            // 156° would flip over
        #expect(c.shadeOpacity == 1)
        fx.custom = LidEffectParams()
        fx.custom.blur = 0
        #expect(M.frame(i: 1, settings: fx).blurOpacity == 0)
        // Angle-driven frames: open above the engage angle, deepest when closed.
        fx = LidEffectsSettings()
        #expect(M.frame(angle: 104, settings: fx) == .hidden)
        #expect(M.frame(angle: 3, settings: fx).progress == 1)
        #expect(M.frame(angle: 60, settings: fx).tiltDegrees < M.frame(angle: 30, settings: fx).tiltDegrees)
    }

    @Test("▶ playback goes 0 → 1, holds, back to 0, then ends")
    func playback() {
        typealias M = LidEffectPreviewMath
        #expect(M.playback(elapsed: 0) == 0)
        #expect(abs(M.playback(elapsed: M.playClose / 2)! - 0.5) < 1e-9)
        #expect(M.playback(elapsed: M.playClose + 0.1) == 1)
        #expect(M.playback(elapsed: M.playClose + M.playHold + M.playOpen / 2).map { abs($0 - 0.5) < 1e-9 } == true)
        #expect(M.playback(elapsed: M.playDuration) == nil)
        #expect(M.playback(elapsed: -1) == nil && M.playback(elapsed: .nan) == nil)
        var values: [Double] = []
        for k in 0..<100 { if let v = M.playback(elapsed: Double(k) * M.playDuration / 100) { values.append(v) } }
        let peak = values.firstIndex(of: 1)!
        #expect(zip(values[..<peak], values[1...peak]).allSatisfy { $0 <= $1 })
        let after = values[peak...]
        #expect(zip(after, after.dropFirst()).allSatisfy { $0 >= $1 })
        #expect(M.playDuration > 2 && M.playDuration < 4)
    }

    @Test("tilt transform: bottom edge fixed, top edge recedes and narrows, stays centred")
    func transform() {
        typealias M = LidEffectPreviewMath
        let size = CGSize(width: 250, height: 156)
        #expect(CATransform3DIsIdentity(M.transform(tiltDegrees: 0, size: size)))
        let t = M.transform(tiltDegrees: 72, size: size)
        let bl = M.apply(t, to: CGPoint(x: 0, y: size.height)), br = M.apply(t, to: CGPoint(x: size.width, y: size.height))
        #expect(abs(bl.x) < 1e-6 && abs(bl.y - size.height) < 1e-6 && abs(br.x - size.width) < 1e-6)
        let tl = M.apply(t, to: .zero), tr = M.apply(t, to: CGPoint(x: size.width, y: 0))
        #expect(tl.y > 100 && tl.y < size.height)                              // folded down towards the hinge
        #expect(tr.x - tl.x < size.width * 0.75)                               // narrower: perspective
        #expect(abs((tl.x + tr.x) / 2 - size.width / 2) < 1e-6)
        // More tilt folds further.
        let t30 = M.apply(M.transform(tiltDegrees: 30, size: size), to: .zero)
        #expect(t30.y < tl.y && t30.y > 0)
    }

    @Test("Motion Cues preview layout: bands, count, bounds, visibility, determinism")
    func bandLayout() {
        typealias L = MotionCuePreviewLayout
        #expect(abs(L.innerEdge(spread: 0.5) - 0.15) < 1e-12)
        #expect(abs(L.innerEdge(spread: 0) - 0.03) < 1e-12)
        #expect(abs(L.innerEdge(spread: 1) - 0.288) < 1e-12)
        var m = MotionCuesSettings()
        let dots = L.dots(m)
        #expect(dots.count == 16)
        #expect(dots.filter { $0.side == .left }.count == 8)
        let inner = L.innerEdge(spread: m.spread)
        for d in dots {
            let fromEdge = d.side == .left ? d.x : 1 - d.x
            #expect(fromEdge >= L.outerEdge - 1e-9 && fromEdge <= inner + 1e-9)
            #expect(d.y >= 0.035 - 1e-9 && d.y <= 0.965 + 1e-9)
            #expect(d.opacity > 0 && d.opacity <= m.visibility + 1e-9)
        }
        #expect(L.dots(m) == dots)
        m.dotsPerSide = 16
        m.visibility = 0.3
        #expect(L.dots(m).count == 32 && L.dots(m).allSatisfy { $0.opacity <= 0.3 + 1e-9 })
        m.dotsPerSide = 40
        #expect(L.dots(m).count == 32)                                        // clamped like sanitized()
    }

    // MARK: Menu, tabs, onboarding, about

    @Test("menu subtitles for Motion Cues and Lid Effects (after merge)")
    func menuSubtitles() {
        var s = SlapperSettings()
        #expect(MenuPanelLogic.motionCuesSubtitle(s) == "螢幕兩側的圓點跟著車子動")
        s.motionCues.enabled = true
        s.motionCues.look = .ice
        #expect(MenuPanelLogic.motionCuesSubtitle(s) == "螢幕兩側的圓點跟著車子動 · 冰晶")
        s = SlapperSettings()
        #expect(MenuPanelLogic.lidEffectsSubtitle(s, screenRecording: .notNeeded) == "闔上蓋子時桌面跟著往後倒")
        s.lidEffects.enabled = true
        #expect(MenuPanelLogic.lidEffectsSubtitle(s, screenRecording: .unknown) == "需要螢幕錄製權限")
        #expect(MenuPanelLogic.lidEffectsSubtitle(s, screenRecording: .granted) == "闔上蓋子時桌面往後倒 · 流動")
        s.motionCues.enabled = true
        #expect(MenuPanelLogic.lidEffectsSubtitle(s, screenRecording: .granted) == "暫停中：暈車輔助開著")
        s.motionCues.enabled = false
        s.lidEffects.style = .none
        #expect(MenuPanelLogic.lidEffectsSubtitle(s, screenRecording: .granted) == "暫停中：還沒有選樣式")
    }

    @Test("settings tabs: order, titles, symbols, debug-action names")
    func tabs() {
        #expect(SettingsTab.allCases == [.general, .slap, .packs, .usb, .lid, .power, .antiTheft, .motionCues, .lidEffects, .about])
        #expect(SettingsTab.antiTheft.title == "防盜" && SettingsTab.motionCues.title == "暈車輔助" && SettingsTab.lidEffects.title == "畫面效果")
        for t in SettingsTab.allCases { #expect(Symbols.exists(t.symbol), "missing SF Symbol \(t.symbol)") }
        let parsed = DebugAction.parse("settings=antiTheft@1,settings=motionCues@2,settings=lidEffects@3")
        #expect(parsed.errors.isEmpty)
        #expect(parsed.actions.map(\.kind) == [.settings(.antiTheft), .settings(.motionCues), .settings(.lidEffects)])
    }

    @Test("ten tabs fit the settings toolbar at its width (estimate with the toolbar label font)")
    func tabBarFits() {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let widths = SettingsTab.allCases.map { tab -> CGFloat in
            let w = (tab.title as NSString).size(withAttributes: [.font: font]).width
            return max(w + 18, 48)                       // label + item padding; icon-only minimum
        }
        let total = widths.reduce(0, +) + CGFloat(SettingsTab.allCases.count - 1) * 2
        #expect(total < SettingsRootView.width - 40, "toolbar items \(total) pt for a \(SettingsRootView.width) pt window")
    }

    @Test("SF Symbols used by the new views exist")
    func symbols() {
        for name in ["lock.shield", "lock.shield.fill", "light.beacon.max.fill", "car.fill", "wand.and.stars", "pause.circle",
                     "speaker.wave.3.fill", "play.fill", "checkmark.circle.fill", "largecircle.fill.circle", "hand.raised.fill"] {
            #expect(Symbols.exists(name), "missing SF Symbol \(name)")
        }
        for p in AntiTheftPhase.allCases { #expect(Symbols.exists(AntiTheftStatusLine.symbol(p))) }
    }

    @Test("onboarding: picking Anti-Theft explains lock-to-start; summaries say it is on (after merge)")
    func onboarding() {
        #expect(OnboardingView.antiTheftHint(armingDelay: 10).contains("鎖定螢幕（⌃⌘Q）10 秒後開始警戒"))
        #expect(OnboardingView.antiTheftHint(armingDelay: 0).contains("鎖定螢幕（⌃⌘Q）立刻開始警戒"))
        #expect(OnboardingView.antiTheftHint(armingDelay: 10).contains("Touch ID"))
        #expect(OnboardingView.doneSummary(intent: .antiTheft, slapTestPassed: true).contains("防盜模式已打開"))
        #expect(OnboardingView.doneSummary(intent: .antiTheft, slapTestPassed: true).contains("拍打模式先關閉"))
        #expect(OnboardingView.doneSummary(intent: .both, slapTestPassed: false).contains("拍打模式和防盜模式都已打開"))
        #expect(!OnboardingView.doneSummary(intent: .both, slapTestPassed: true).contains("之後的版本"))
        for intent in OnboardingIntent.allCases {
            #expect(!OnboardingView.doneSummary(intent: intent, slapTestPassed: true).contains("武裝"))
        }
        #expect(!OnboardingView.antiTheftHint(armingDelay: 10).contains("武裝"))
    }

    @Test("about tab: anti-theft and permission texts (after merge)")
    func about() {
        #expect(AboutDebugTab.antiTheftText(phase: .alarming, level: 2) == "警報中（第 2 級）")
        #expect(AboutDebugTab.antiTheftText(phase: .armed, level: 0) == "警戒中")
        var p = PermissionsState()
        #expect(AboutDebugTab.keepAwakeText(p) == "未生效")
        p.keepAwakeActive = true
        #expect(AboutDebugTab.keepAwakeText(p) == "生效中")
        p.keepAwakeNeedsRepair = true
        #expect(AboutDebugTab.keepAwakeText(p) == "需要還原睡眠設定")
        #expect(Set([PermissionStatus.notNeeded, .unknown, .granted, .denied].map(AboutDebugTab.permissionText)).count == 4)
    }

    @Test("privacy pane URLs")
    func privacyPanes() {
        #expect(PrivacyPane.screenRecording.url?.absoluteString.hasSuffix("Privacy_ScreenCapture") == true)
        #expect(PrivacyPane.camera.url?.absoluteString.hasSuffix("Privacy_Camera") == true)
    }
}
