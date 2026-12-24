// FormattingTests.swift — L10n formatters and labels (Strings.swift, UI/L10n+*.swift), worded as in the glossary.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@Suite("A-ui formatting")
struct FormattingTests {
    @Test("cooldown readout: one decimal unless two are needed")
    func cooldown() {
        #expect(L10n.cooldown(1.0) == "1.0 秒")
        #expect(L10n.cooldown(0.1) == "0.1 秒")
        #expect(L10n.cooldown(3.0) == "3.0 秒")
        #expect(L10n.cooldown(0.35) == "0.35 秒")
        #expect(L10n.cooldown(0.75) == "0.75 秒")
        #expect(L10n.cooldown(1.45) == "1.45 秒")
        #expect(L10n.cooldown(0.1 + 3 * 0.05) == "0.25 秒")
        #expect(L10n.cooldown(.nan) == "— 秒")
    }

    @Test("threshold g readout")
    func thresholdG() {
        #expect(L10n.thresholdG(0.25) == "0.25 g")
        #expect(L10n.thresholdG(1.1) == "1.10 g")
        #expect(L10n.thresholdG(0.15) == "0.15 g")
        #expect(L10n.thresholdG(0.02) == "0.020 g")
        #expect(L10n.thresholdG(0.0512) == "0.051 g")
        #expect(L10n.thresholdG(.infinity) == "— g")
    }

    @Test("counts use thousands separators")
    func counts() {
        #expect(L10n.count(0) == "0")
        #expect(L10n.count(999) == "999")
        #expect(L10n.count(1000) == "1,000")
        #expect(L10n.count(1234567) == "1,234,567")
        #expect(L10n.count(-4200) == "-4,200")
        #expect(L10n.slapCounts(lifetime: 1234, session: 12) == "總計 1,234 次 · 本次 12 次")
        #expect(L10n.clipCount(20) == "20 個音效")
    }

    @Test("byte sizes are decimal like Finder")
    func bytes() {
        #expect(L10n.bytes(0) == "0 B")
        #expect(L10n.bytes(-5) == "0 B")
        #expect(L10n.bytes(980) == "980 B")
        #expect(L10n.bytes(12_345) == "12.3 KB")
        #expect(L10n.bytes(4_500_000) == "4.5 MB")
        #expect(L10n.bytes(999_990) == "1.0 MB")
        #expect(L10n.bytes(1_200_000_000) == "1.2 GB")
    }

    @Test("angle, percent, seconds (M1)")
    func misc() {
        #expect(L10n.angle(104.4) == "104°")
        #expect(L10n.angle(.nan) == "—°")
        #expect(L10n.percent(0.8) == "80%")
        #expect(L10n.percent(1.25) == "125%")
        #expect(L10n.seconds(0.75) == "0.75 秒")
        #expect(L10n.g(0.5) == "0.50 g")
    }

    @Test("preset anchors on the slider")
    func presetAnchor() {
        #expect(L10n.presetAnchor(slider: 0) == .veryHigh)
        #expect(L10n.presetAnchor(slider: 0.25) == .high)
        #expect(L10n.presetAnchor(slider: 0.5) == .medium)
        #expect(L10n.presetAnchor(slider: 0.75) == .low)
        #expect(L10n.presetAnchor(slider: 1) == .veryLow)
        #expect(L10n.presetAnchor(slider: 0.3) == nil)
        #expect(L10n.presetAnchor(slider: 0.254) == .high)
    }

    @Test("觸發力道 readout: plain words from the nearest preset, never g")
    func sensitivityWords() {
        #expect(SensitivityPreset.allCases.map(L10n.sensitivity) == ["很輕", "輕", "中等", "用力", "很用力"])
        #expect(L10n.sensitivity(slider: 0) == "很輕")
        #expect(L10n.sensitivity(slider: 0.25) == "輕")          // the default
        #expect(L10n.sensitivity(slider: 0.3) == "輕")
        #expect(L10n.sensitivity(slider: 0.4) == "中等")
        #expect(L10n.sensitivity(slider: 0.9) == "很用力")
        #expect(L10n.sensitivity(slider: .nan) == "輕")
        #expect(OnboardingFlow.nearestPreset(slider: 0.62) == .medium)
        #expect(OnboardingFlow.nearestPreset(slider: 0.63) == .low)
        #expect(OnboardingFlow.nearestPreset(slider: 7) == .veryLow)
    }

    @Test("menu counters: last slap and last skip without g values")
    func impactAndReject() {
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        let impact = ImpactSummary(peakG: 0.62, peakJerk: 40, tier: .slap, intensity: 0.4, volume: 0.6, soundFile: nil, date: date)
        #expect(L10n.impact(impact) == "拍打 · " + L10n.clock(date))
        #expect(L10n.impact(nil) == "—")
        let reject = RejectSummary(peakG: 0.12, tier: .tap, reason: "typing", date: date)
        #expect(L10n.reject(reject) == "略過：正在打字或使用觸控板（\(L10n.clock(date))）")
        #expect(L10n.reject(reject, prefix: false) == "正在打字或使用觸控板（\(L10n.clock(date))）")
        #expect(!L10n.impact(impact).contains(" g") && !L10n.reject(reject).contains(" g"))
    }

    @Test("reject reasons: M1 and v2 (gate, cooldown, arbiter)")
    func rejectReasons() {
        #expect(L10n.rejectReason("cooldown") == "冷卻時間內")
        #expect(L10n.rejectReason("typing") == "正在打字或使用觸控板")
        #expect(L10n.rejectReason("own playback") == "正在播放音效")
        #expect(L10n.rejectReason("lid moving") == "正在開闔蓋子")
        #expect(L10n.rejectReason("plug jolt") == "剛插線或拔線")
        #expect(L10n.rejectReason("suppress plug jolt") == "剛插線或拔線")
        #expect(L10n.rejectReason("arbiter window") == "和其他音效太接近")
        #expect(L10n.rejectReason("spacing") == "和其他音效太接近")
        #expect(L10n.rejectReason("alarm") == "防盜警報中")
        #expect(L10n.rejectReason("asleep") == "系統睡眠中")
        #expect(L10n.rejectReason("Cooldown") == "冷卻時間內")
        #expect(L10n.rejectReason("something new") == "something new")
    }

    @Test("every enum case has a distinct, non-empty label")
    func enumLabels() {
        func distinct(_ xs: [String]) -> Bool { Set(xs).count == xs.count && !xs.contains(where: \.isEmpty) }
        #expect(distinct(PlayMode.allCases.map(L10n.playMode)))
        #expect(distinct(PlayMode.allCases.map(L10n.playModeDescription)))
        #expect(distinct(PackCategory.allCases.map(L10n.packCategory)))
        #expect(distinct(PackSource.allCases.map(L10n.packSource)))
        #expect(distinct(MenuBarDisplay.allCases.map(L10n.menuBarDisplay)))
        #expect(distinct(DetectorEngine.allCases.map(L10n.detectorEngine)))
        #expect(distinct(DetectorEngine.allCases.map(L10n.detectorEngineDescription)))
        #expect(distinct(OnboardingIntent.allCases.map(L10n.intent)))
        #expect(distinct(OnboardingIntent.allCases.map(L10n.intentDescription)))
        let actions: [NoticeAction] = [.openScreenRecordingSettings, .openLoginItemsSettings, .repairKeepAwake,
                                       .showPacksSettings, .openLogFolder]
        #expect(distinct(actions.map(L10n.noticeAction)))
        #expect(distinct(SettingsTab.allCases.map(\.title)))
        #expect(L10n.onboardingProgress(.welcome) == "第 1 步，共 5 步")
        #expect(L10n.onboardingProgress(.done) == "第 5 步，共 5 步")
    }

    @Test("glossary labels: play modes, detection, menu bar, tabs")
    func glossaryLabels() {
        #expect(PlayMode.allCases.map(L10n.playMode) == ["隨機", "輕重分組", "越用力越激烈", "連拍升級", "連擊"])
        #expect(L10n.playModeDescription(.escalation) == "連續拍打會一路升級，停手後慢慢降回來。")
        #expect(L10n.detectorEngine(.jerk) == "標準（建議）")
        #expect(L10n.detectorEngine(.vote) == "投票式（實驗性）")
        #expect(L10n.detectorEngineDescription(.jerk) == "建議使用。打字、敲桌子比較不容易誤觸。")
        #expect(L10n.detectorEngineDescription(.vote).contains("換了之後請重新試拍"))
        #expect(L10n.menuBarDisplay(.lidAngle) == "蓋子角度")
        #expect(SettingsTab.allCases.map(\.title) == ["一般", "拍打", "音效包", "USB", "蓋子", "充電器", "防盜", "暈車輔助", "畫面效果", "關於"])
        #expect(SettingsTab.about.symbol == "info.circle")
        #expect(L10n.eventKey("lid.creak") == "蓋子吱嘎聲")
        #expect(L10n.eventKey("lid") == "蓋子")
        #expect(L10n.eventKey("power.connect") == "接上充電器")
        #expect(L10n.eventKey("power.disconnect") == "拔掉充電器")
        #expect(L10n.eventKey("power") == "充電器")
        #expect(L10n.eventKey("alarm.armed") == "開始警戒提示音")
        #expect(L10n.eventKey("alarm.disarmed") == "解除警戒提示音")
        #expect(L10n.lidService(.stopped) == "準備中")
        #expect(L10n.lidService(.unavailable) == "這台 Mac 沒有蓋子角度感測器")
        #expect(L10n.lidService(.polling(hz: 30)) == "運作中")
        #expect(L10n.siren(.voicePack) == "用拍打音效包的聲音")
        #expect(L10n.lidEffectStyleDescription(.none) == "沒有畫面效果。")
    }

    @Test("anti-theft phases and status lines use 待命中／倒數中／警戒中／警報中")
    func antiTheftWords() {
        #expect(AntiTheftPhase.allCases.map(L10n.antiTheftPhase) == ["關閉", "待命中", "倒數中", "警戒中", "警報中"])
        var a = AntiTheftSettings()
        #expect(L10n.antiTheftStatus(phase: .disabled, level: 0, settings: a) == "鎖定螢幕後有人動電腦就響警笛")
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: a) == "待命中：鎖定螢幕 10 秒後開始警戒")
        #expect(L10n.antiTheftStatus(phase: .arming, level: 0, settings: a) == "倒數中：10 秒後開始警戒")
        #expect(L10n.antiTheftStatus(phase: .armed, level: 0, settings: a) == "警戒中：有人動電腦就會響")
        #expect(L10n.antiTheftStatus(phase: .alarming, level: 2, settings: a) == "警報中！第 2 級")
        a.armingDelay = 0
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: a) == "待命中：鎖定螢幕就開始警戒")
        a.armOnLock = false
        #expect(L10n.antiTheftStatus(phase: .idle, level: 0, settings: a) == "待命中：按「立即開始警戒」才會開始")
    }

    @Test("sensor status text: plain words, no rates or raw errors")
    func sensorStatus() {
        #expect(L10n.sensorStatus(.streaming(rateHz: 799.6), enabled: true) == "運作中")
        #expect(L10n.sensorStatus(.starting, enabled: true) == "啟動中…")
        #expect(L10n.sensorStatus(.stopped, enabled: false) == "已關閉")
        #expect(L10n.sensorStatus(.stalled, enabled: true) == "沒有回應，重新喚醒中…")
        #expect(L10n.sensorStatus(.failed("IOServiceOpen 0xe00002c2"), enabled: true) == "讀不到感測器")
    }

    @Test("reset confirmation text mentions the counter choice")
    @MainActor
    func resetMessage() {
        let keep = GeneralSettingsTab.resetMessage(includingCounter: false, lifetime: 1234)
        let clear = GeneralSettingsTab.resetMessage(includingCounter: true, lifetime: 1234)
        #expect(keep.contains("所有設定都會回到預設值"))
        #expect(keep.contains("1,234 次）會保留"))
        #expect(clear.contains("1,234 次）也會歸零"))
        #expect(keep.hasSuffix("這個動作無法復原。"))
        #expect(!keep.contains("靈敏度"))
        #expect(keep != clear)
    }

    @Test("onboarding done summary follows the intent and the test result")
    @MainActor
    func doneSummary() {
        #expect(OnboardingView.doneSummary(intent: .slap, slapTestPassed: true) == "拍打測試通過。拍打模式已打開：拍一下就會出聲。")
        #expect(OnboardingView.doneSummary(intent: .slap, slapTestPassed: false).contains("略過"))
        #expect(OnboardingView.doneSummary(intent: .antiTheft, slapTestPassed: true)
                == "防盜模式已打開：鎖定螢幕後就會開始警戒。拍打模式先關閉，隨時可以在選單列打開。")
        #expect(OnboardingView.doneSummary(intent: .both, slapTestPassed: true)
                == "拍打測試通過。拍打模式和防盜模式都已打開：鎖定螢幕後就會開始警戒。")
        for intent in OnboardingIntent.allCases {
            #expect(!OnboardingView.doneSummary(intent: intent, slapTestPassed: true).contains("武裝"))
        }
        #expect(AboutDebugTab.intervalText(1250) == "1250 µs（800 Hz）")
        #expect(AboutDebugTab.intervalText(10000) == "10000 µs（100 Hz）")
        #expect(AboutDebugTab.intervalText(0) == "0 µs")
    }
}
