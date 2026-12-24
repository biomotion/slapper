// PhaseCViewTests.swift — (C-ui) the 防盜 / 暈車輔助 / 畫面效果 tabs, the new menu-panel rows, the onboarding hint and
// the about rows render offscreen (never ordered front) with the expected content, and their buttons and switches
// change the right settings or ask the right SlapperActions — a recorder here, so nothing prompts, opens a window,
// plays or changes system state. Sheets and alerts are not used by these views (inline confirmations instead).
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@Suite("C-ui views", .serialized)
@MainActor
struct PhaseCViewTests {
    /// The Phase C tabs are rendered on their own (not through SettingsRootView): async tests suspend, and other
    /// suites running meanwhile on the main actor switch the shared SettingsNavigation tab.
    private func settings(_ m: SlapperModel, _ rec: ActionRecorder, tab: SettingsTab, height: CGFloat = 1700,
                          dark: Bool = false) -> RenderHarness {
        RenderHarness(Self.tabView(m, tab).frame(width: SettingsRootView.width).environment(\.slapperActions, rec.actions),
                      size: CGSize(width: SettingsRootView.width, height: height), dark: dark)
    }

    @ViewBuilder
    private static func tabView(_ m: SlapperModel, _ tab: SettingsTab) -> some View {
        switch tab {
        case .antiTheft: AntiTheftSettingsTab(model: m)
        case .motionCues: MotionCuesSettingsTab(model: m)
        case .lidEffects: LidEffectsSettingsTab(model: m)
        case .about: AboutDebugTab(model: m)
        default: Text(verbatim: "unused")
        }
    }

    private func panel(_ m: SlapperModel, _ rec: ActionRecorder, height: CGFloat = 1000) -> RenderHarness {
        RenderHarness(MenuPanelV2(model: m).environment(\.slapperActions, rec.actions), size: CGSize(width: 320, height: height))
    }

    private func expectText(_ h: RenderHarness, _ strings: [String], _ what: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        let text = h.allText()
        for s in strings { #expect(text.contains(s), "\(what) lacks \(s)", sourceLocation: sourceLocation) }
    }

    // MARK: Menu panel (WP1's panel: the final wording is checked after the merge)

    @Test("menu panel: Anti-Theft, Motion Cues and Lid Effects rows and links (after merge)")
    func menuRows() {
        let m = Fixture.model()
        let rec = ActionRecorder(model: m)
        let h = panel(m, rec)
        let size = h.fittingSize
        #expect(size.height > 400 && size.height < 900, "fitting height \(size.height)")
        h.host.frame.size = CGSize(width: 320, height: size.height)
        #expect(h.snapshot("c-menu-panel").nonBlankFraction > 0.01)
        expectText(h, ["聲音", "防盜", "畫面", "拍打模式", "防盜模式", "鎖定螢幕後有人動電腦就響警笛", "暈車輔助", "螢幕兩側的圓點跟著車子動",
                       "畫面效果", "闔上蓋子時桌面跟著往後倒", "USB 插拔音效", "充電器音效"], "menu panel")
        #expect(!h.allText().contains("立即開始警戒"))
        #expect(h.press("防盜模式"))
        #expect(m.settings.antiTheft.enabled)
        #expect(!h.allText().contains("立即開始警戒"))                 // no action row until the controller reports idle
        #expect(h.press("暈車輔助"))
        #expect(m.settings.motionCues.enabled)
        #expect(h.press("畫面效果"))
        #expect(m.settings.lidEffects.enabled)
        expectText(h, ["螢幕兩側的圓點跟著車子動 · 熔岩", "暫停中：暈車輔助開著"], "menu panel (on)")
        #expect(rec.calls.isEmpty)
        // Without a lid angle sensor the Lid Effects row disappears too.
        m.live.lid = .unavailable
        h.settle()
        #expect(!h.allText().contains("畫面效果") && h.allText().contains("暈車輔助"))
    }

    @Test("menu panel: 立即開始警戒 while idle, 解除警戒… while armed, red banner while alarming (after merge)")
    func menuArmDisarm() async {
        let m = Fixture.model { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .idle
        }
        let rec = ActionRecorder(model: m)
        let h = panel(m, rec)
        expectText(h, ["待命中：鎖定螢幕 10 秒後開始警戒", "立即開始警戒"], "menu (idle)")
        #expect(!h.allText().contains("解除警戒"))
        #expect(h.press("立即開始警戒"))
        #expect(rec.calls == ["armNow"])
        m.live.antiTheft = .armed
        h.settle()
        expectText(h, ["警戒中：有人動電腦就會響", "解除警戒…"], "menu (armed)")
        #expect(!h.allText().contains("立即開始警戒"))
        #expect(h.press("解除警戒…"))
        #expect(await spin(h) { rec.calls.last == "disarm" })
        m.live.antiTheft = .alarming
        m.live.alarmLevel = 2
        h.settle()
        h.host.frame.size = CGSize(width: 320, height: h.fittingSize.height)
        h.snapshot("c-menu-panel-alarming")
        expectText(h, ["警報中！第 2 級", "解除警戒…"], "menu (alarming)")
        #expect(h.press("解除警戒…"))
        #expect(await spin(h) { rec.calls.filter { $0 == "disarm" }.count == 2 })
    }

    @Test("menu panel: the keep-awake repair notice goes through the actions (admin prompt), not the model")
    func menuRepairNotice() async {
        let m = Fixture.model { m in
            m.setNotice(AppNotice(id: "keepawake", kind: .warning, text: "闔蓋不睡沒有還原", action: .repairKeepAwake))
            m.setNotice(AppNotice(id: "screen", kind: .info, text: "需要螢幕錄製", action: .openScreenRecordingSettings))
        }
        let rec = ActionRecorder(model: m)
        let h = panel(m, rec)
        #expect(h.press("還原睡眠設定"))
        #expect(await spin(h) { rec.calls.contains("repairKeepAwake") })
        #expect(h.press("打開螢幕錄製設定"))
        #expect(rec.calls.contains("privacy screenRecording"))
    }

    // MARK: 防盜

    private func antiTheft(_ m: SlapperModel, _ rec: ActionRecorder, advanced: Bool = false, height: CGFloat = 2600,
                           dark: Bool = false, iCloud: Bool? = true) -> RenderHarness {
        RenderHarness(AntiTheftSettingsTab(model: m, advancedExpanded: advanced, iCloudCheck: { iCloud })
                        .frame(width: SettingsRootView.width).environment(\.slapperActions, rec.actions),
                      size: CGSize(width: SettingsRootView.width, height: height), dark: dark)
    }

    @Test("settings › 防盜: off shows the switch, one line and what turning it on does; on shows every section")
    func antiTheftTab() {
        let m = Fixture.model()
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec)
        h.snapshot("c-settings-antitheft-off")
        expectText(h, ["防盜模式", AntiTheftSettingsTab.mainCaption,
                       "打開後的預設：鎖定螢幕 10 秒後開始警戒、鎖定畫面換成警報桌布、警報時調大系統音量。打開後都可以調整。"], "防盜 (off)")
        for hidden in ["目前狀態", "立即開始警戒", "什麼時候開始警戒", "測試警笛…", "警戒時換成警報桌布", "入侵者自拍", "進階"] {
            #expect(!h.allText().contains(hidden), "防盜 (off) shows \(hidden)")
        }
        #expect(h.pressToggle("防盜模式"))
        #expect(m.settings.antiTheft.enabled)
        h.snapshot("c-settings-antitheft")
        expectText(h, ["目前狀態", "立即開始警戒", "解除警戒…", AntiTheftSettingsTab.armNowCaption,
                       "什麼時候開始警戒", "鎖定螢幕時自動開始警戒", "開始前等待", "10 秒", AntiTheftSettingsTab.waitCaption,
                       AntiTheftSettingsTab.idleSleepCaption,
                       "警報", "警笛", "警笛 1：警車警笛", "試聽", "測試警笛…", AntiTheftSettingsTab.sirenVolumeCaption,
                       "警報時調大系統音量", AntiTheftSettingsTab.systemVolumeCaption,
                       "開始／解除警戒時播提示音", AntiTheftSettingsTab.cueCaption,
                       "鎖定畫面", "警戒時換成警報桌布", "預設的警報桌布", "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）",
                       "選擇圖片…", "使用預設圖片", AntiTheftSettingsTab.wallpaperRestoreCaption,
                       "入侵者自拍", AntiTheftSettingsTab.selfieCaption, "進階"], "防盜 (on)")
        #expect(!h.allText().contains("打開後的預設"))
        #expect(!h.allText().contains("移動電腦時觸發"), "進階 starts collapsed")
        #expect(h.isEnabled("立即開始警戒") == false)
        #expect(h.isEnabled("解除警戒…") == false)
        #expect(h.pressToggle("鎖定螢幕時自動開始警戒"))
        #expect(!m.settings.antiTheft.armOnLock)
        #expect(h.pressToggle("警報時調大系統音量"))
        #expect(!m.settings.antiTheft.overrideSystemVolume)
        #expect(h.pressToggle("開始／解除警戒時播提示音"))
        #expect(!m.settings.antiTheft.playArmCues)
        #expect(h.pressToggle("警戒時換成警報桌布"))
        #expect(!m.settings.antiTheft.swapWallpaper)
        #expect(!h.allText().contains("預設的警報桌布"), "the thumbnail is hidden while the switch is off")
        #expect(rec.calls.isEmpty)
        // Values chosen elsewhere show in the pickers.
        m.update { $0.antiTheft.armingDelay = 45; $0.antiTheft.siren = .siren3 }
        h.settle()
        expectText(h, ["45 秒", "警笛 3：汽車防盜器"], "防盜 tab (changed)")
        let dark = antiTheft(m, rec, advanced: true, dark: true)
        dark.snapshot("c-settings-antitheft-dark")
    }

    @Test("settings › 防盜 › 進階: triggers (with 移動電腦時觸發), siren options, 闔蓋不睡; all triggers off warns")
    func antiTheftAdvanced() {
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec, advanced: true, height: 3000)
        h.snapshot("c-settings-antitheft-advanced")
        expectText(h, ["觸發方式", "移動電腦時觸發", "靈敏度", "適中", "遲鈍", "很敏感", "開闔蓋子時觸發", "蓋子角度變化超過 5° 就觸發。",
                       "拔掉充電器時觸發", "插拔 USB 裝置時觸發", "越碰越大聲", "最多 4 級", "最長警報時間", "2 分鐘",
                       "闔蓋不睡", "闔上蓋子時也不睡眠（實驗性）", AntiTheftSettingsTab.keepAwakeCaption, "狀態",
                       "關閉：闔上蓋子時 Mac 照常睡眠"], "防盜 › 進階")
        #expect(!h.allText().contains(" g"), "no g readout: \(h.allText())")
        #expect(!h.allText().contains(AntiTheftUILogic.noTriggersWarning))
        #expect(h.pressToggle("移動電腦時觸發"))
        #expect(!m.settings.antiTheft.motionTriggers)
        #expect(!h.allText().contains("很敏感"), "the motion sensitivity hides with motion off")
        #expect(h.pressToggle("開闔蓋子時觸發"))
        #expect(!m.settings.antiTheft.lidTriggers)
        expectText(h, [AntiTheftUILogic.noTriggersWarning], "all triggers off")
        #expect(h.pressToggle("拔掉充電器時觸發"))
        #expect(m.settings.antiTheft.powerUnplugTriggers)
        #expect(!h.allText().contains(AntiTheftUILogic.noTriggersWarning))
        #expect(h.pressToggle("插拔 USB 裝置時觸發"))
        #expect(m.settings.antiTheft.usbTriggers)
        #expect(h.pressToggle("越碰越大聲"))
        #expect(!m.settings.antiTheft.escalateOnTouch)
        m.update { $0.antiTheft.maxAlarmSeconds = 300 }
        h.settle()
        expectText(h, ["5 分鐘"], "max alarm time")
        // No lid sensor: the lid switch says why, and it cannot keep the alarm alive on its own.
        m.update { $0.antiTheft.lidTriggers = true; $0.antiTheft.powerUnplugTriggers = false; $0.antiTheft.usbTriggers = false }
        m.live.lid = .unavailable
        h.settle()
        expectText(h, ["這台 Mac 沒有蓋子角度感測器，無法用蓋子觸發。", AntiTheftUILogic.noTriggersWarning], "no lid sensor")
        #expect(rec.calls.isEmpty)
    }

    @Test("settings › 防盜: the triggers cannot change while arming, armed or alarming")
    func triggersLocked() {
        for phase in [AntiTheftPhase.arming, .armed, .alarming] {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true }
                m.live.antiTheft = phase
            }
            let h = antiTheft(m, ActionRecorder(model: m), advanced: true, height: 3000)
            expectText(h, [AntiTheftUILogic.triggersLockedNote], "\(phase)")
            let before = m.settings
            for label in ["移動電腦時觸發", "開闔蓋子時觸發", "拔掉充電器時觸發", "插拔 USB 裝置時觸發"] {
                #expect(!h.pressToggle(label), "\(phase): \(label) could be pressed")
            }
            #expect(m.settings == before, "\(phase)")
        }
        let idle = Fixture.model { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .idle
        }
        let h = antiTheft(idle, ActionRecorder(model: idle), advanced: true, height: 3000)
        #expect(!h.allText().contains(AntiTheftUILogic.triggersLockedNote))
        #expect(h.pressToggle("移動電腦時觸發") && !idle.settings.antiTheft.motionTriggers)
    }

    @Test("settings › 防盜: 立即開始警戒 / 解除警戒… per phase, one alarm banner holding 解除警戒…, repair banner")
    func antiTheftArmDisarm() async {
        let m = Fixture.model { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .idle
        }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec)
        h.snapshot("c-settings-antitheft-idle")
        #expect(h.isEnabled("立即開始警戒") == true)
        #expect(h.isEnabled("解除警戒…") == false)
        #expect(h.press("立即開始警戒"))
        #expect(rec.calls == ["armNow"])
        m.live.antiTheft = .arming
        h.settle()
        #expect(h.isEnabled("立即開始警戒") == false)
        #expect(h.isEnabled("解除警戒…") == true)
        #expect(h.press("解除警戒…"))
        #expect(await spin(h) { rec.calls.last == "disarm" })
        m.live.antiTheft = .armed
        h.settle()
        h.snapshot("c-settings-antitheft-armed")
        m.live.antiTheft = .alarming
        m.live.alarmLevel = 4
        h.settle()
        h.snapshot("c-settings-antitheft-alarming")
        expectText(h, ["警報中！第 4 級", "解除警戒…"], "防盜 (alarming)")
        #expect(!h.allText().contains("目前狀態") && !h.allText().contains("立即開始警戒"), "one banner, no duplicate status row")
        #expect(h.allText().components(separatedBy: "解除警戒…").count == 2, "one 解除警戒… button")
        #expect(h.press("解除警戒…"))
        #expect(await spin(h) { rec.calls.filter { $0 == "disarm" }.count == 2 })
        m.permissions.keepAwakeNeedsRepair = true
        h.settle()
        expectText(h, ["「闔蓋不睡」沒有正常還原，現在闔上蓋子 Mac 不會睡眠。", "還原睡眠設定…"], "防盜 (repair)")
        #expect(h.press("還原睡眠設定…"))
        #expect(await spin(h) { rec.calls.last == "repairKeepAwake" })
    }

    @Test("settings › 防盜: 測試警笛 asks inline first; cancel plays nothing; the voice-pack siren's pack is in 進階")
    func sirenTest() {
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec, advanced: true, height: 3000)
        #expect(h.press("測試警笛…"))
        expectText(h, ["警笛會用警報音量大聲播放幾秒鐘（不受主音量 80% 影響）", "播放警笛"], "siren confirm")
        #expect(rec.calls.isEmpty)
        #expect(h.press("取消"))
        #expect(!h.allText().contains("播放警笛"))
        #expect(rec.calls.isEmpty)
        #expect(h.press("測試警笛…"))
        #expect(h.press("播放警笛"))
        #expect(rec.calls == ["testSiren"])
        #expect(!h.allText().contains("播放警笛"))
        // The voice-pack siren shows its pack picker (in 進階).
        m.update { $0.antiTheft.siren = .voicePack }
        h.settle()
        expectText(h, ["音效包", "😢 哭哭哀怨", "把這個音效包裡最激烈的聲音不斷循環當成警笛"], "voice siren")
        // Muted run: the confirmation says so.
        let muted = Fixture.model(muted: true) { $0.update { $0.antiTheft.enabled = true } }
        let mh = antiTheft(muted, ActionRecorder(model: muted))
        #expect(mh.press("測試警笛…"))
        expectText(mh, ["靜音中，不會真的發出聲音。"], "muted confirm")
    }

    @Test("settings › 防盜 › 進階: 闔上蓋子時也不睡眠 shows the overheating warning before any admin prompt; off never warns")
    func keepAwake() async {
        let m = Fixture.model { m in m.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec, advanced: true, height: 3000)
        #expect(h.pressToggle("闔上蓋子時也不睡眠（實驗性）"))
        expectText(h, ["實驗性功能，請自行承擔風險", "不只警戒時", "可能過熱", "我了解，打開"], "keep-awake warning")
        #expect(rec.calls.isEmpty)
        #expect(!m.settings.antiTheft.keepAwakeLidClosed)
        h.snapshot("c-settings-antitheft-keepawake-warning")
        #expect(h.press("取消"))
        #expect(rec.calls.isEmpty && !h.allText().contains("我了解，打開"))
        #expect(h.pressToggle("闔上蓋子時也不睡眠（實驗性）"))
        #expect(h.press("我了解，打開"))
        #expect(await spin(h) { rec.calls == ["keepAwake(true)"] })
        #expect(await spin(h) { m.settings.antiTheft.keepAwakeLidClosed })
        expectText(h, ["已打開，但目前沒有生效，闔上蓋子會照常睡眠。"], "keep-awake on, guard not reported yet")
        m.permissions.keepAwakeActive = true
        h.settle()
        expectText(h, ["闔蓋不睡生效中"], "keep-awake active")
        #expect(h.pressToggle("闔上蓋子時也不睡眠（實驗性）"))
        #expect(await spin(h) { rec.calls == ["keepAwake(true)", "keepAwake(false)"] })
        #expect(!h.allText().contains("我了解，打開"))
    }

    @Test("settings › 防盜: 入侵者自拍 asks for the camera from the switch; denied offers the settings pane; iCloud Drive note")
    func selfie() async {
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec, iCloud: false)
        #expect(!h.allText().contains("張數") && !h.allText().contains("同時複製到 iCloud 雲碟"), "options appear with the switch")
        #expect(h.pressToggle("入侵者自拍"))
        #expect(m.settings.antiTheft.selfieEnabled)
        #expect(await spin(h) { rec.calls == ["requestCamera"] })
        expectText(h, ["相機", "還沒有允許使用相機", "允許使用相機", "張數", "3 張", "間隔", "1.5 秒", "同時複製到 iCloud 雲碟",
                       "測試拍照", "在 Finder 中顯示照片"], "selfie (not asked)")
        m.permissions.camera = .denied
        h.settle()
        expectText(h, ["沒有相機權限", "打開相機設定…", "被觸發時不會拍照"], "selfie (denied)")
        #expect(h.press("打開相機設定…"))
        #expect(rec.calls.last == "privacy camera")
        m.permissions.camera = .granted
        h.settle()
        expectText(h, ["已允許使用相機"], "selfie (granted)")
        #expect(!h.allText().contains("打開相機設定"))
        #expect(!h.allText().contains(AntiTheftUILogic.iCloudMissingNote))
        #expect(h.pressToggle("同時複製到 iCloud 雲碟"))
        #expect(m.settings.antiTheft.copySelfiesToICloud)
        expectText(h, ["找不到 iCloud 雲碟，照片只會存在這台 Mac。"], "no iCloud Drive")
        for found in [true, nil] as [Bool?] {
            let other = antiTheft(m, rec, iCloud: found)
            #expect(!other.allText().contains(AntiTheftUILogic.iCloudMissingNote), "\(String(describing: found))")
        }
        #expect(h.press("在 Finder 中顯示照片"))
        #expect(rec.calls.last == "revealIntruderPhotos")
        // Switching off and on again with the camera granted (or denied) never prompts.
        #expect(h.pressToggle("入侵者自拍"))
        #expect(h.pressToggle("入侵者自拍"))
        #expect(rec.calls.filter { $0 == "requestCamera" }.count == 1)
        #expect(m.settings.antiTheft.selfieEnabled)
    }

    @Test("settings › 防盜: custom wallpaper via the chooser, back to the default, missing file")
    func wallpaper() {
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let image = TempImage.make(name: "我的警報.png")
        rec.chosenImage = image
        let h = antiTheft(m, rec)
        expectText(h, ["預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）", "預設的警報桌布"], "default wallpaper")
        #expect(h.isEnabled("使用預設圖片") == false)
        #expect(h.press("選擇圖片…"))
        #expect(rec.calls == ["chooseImage"])
        #expect(m.settings.antiTheft.customWallpaperPath == image.path)
        expectText(h, ["自訂圖片：我的警報.png", "自訂的警報桌布"], "custom wallpaper")
        #expect(h.press("使用預設圖片"))
        #expect(m.settings.antiTheft.customWallpaperPath == nil)
        rec.chosenImage = nil
        #expect(h.press("選擇圖片…"))                                    // cancelled: nothing changes
        #expect(m.settings.antiTheft.customWallpaperPath == nil)
        m.update { $0.antiTheft.customWallpaperPath = "/nonexistent/wall.png" }
        h.settle()
        expectText(h, ["找不到「/nonexistent/wall.png」，會改用預設的警報圖片。", "預設的警報桌布",
                       "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）"], "missing wallpaper")
    }

    // MARK: 暈車輔助 (WP2's tab: the final layout and wording are checked after the merge)

    @Test("settings › 暈車輔助: off shows only the switch; on: looks, tuning, recenter, Simple's permission, 暫停中 (after merge)")
    func motionCuesTab() async {
        let m = Fixture.model()
        let rec = ActionRecorder(model: m)
        let h = settings(m, rec, tab: .motionCues, height: 2000)
        h.snapshot("c-settings-motioncues-off")
        expectText(h, ["暈車輔助", "坐車時看螢幕容易暈？"], "暈車輔助 (off)")
        #expect(!h.allText().contains("外觀") && !h.allText().contains("重新校正"))
        #expect(h.pressToggle("暈車輔助"))
        #expect(m.settings.motionCues.enabled)
        h.snapshot("c-settings-motioncues")
        expectText(h, ["外觀", "熔岩", "冰晶", "信標", "簡約", "靈敏度", "溫和", "平衡", "靈敏", "重新校正", "進階"], "暈車輔助 (on)")
        for english in ["Vehicle Motion Cues", "Lava", "Beacon", "Simple"] { #expect(!h.allText().contains(english), "\(english)") }
        #expect(h.press("冰晶"))
        #expect(m.settings.motionCues.look == .ice)
        #expect(h.press("重新校正"))
        #expect(rec.calls == ["recenter"])
        // Simple needs Screen Recording.
        #expect(h.press("簡約"))
        #expect(m.settings.motionCues.look == .simple)
        expectText(h, ["螢幕錄製", "允許螢幕錄製…", "「結束 Slapper」"], "Simple (ask)")
        #expect(h.press("允許螢幕錄製…"))
        #expect(rec.calls.last == "requestScreenRecording")
        m.permissions.screenRecording = .denied
        h.settle()
        #expect(h.press("打開系統設定…"))
        #expect(rec.calls.last == "privacy screenRecording")
        m.permissions.screenRecording = .granted
        h.settle()
        expectText(h, ["已允許"], "Simple (granted)")
        // Paused: the reason in 暫停中 form.
        m.live.lidPhase = .closed
        h.settle()
        expectText(h, ["暫停中：蓋子闔著"], "paused (lid closed)")
    }

    // MARK: 畫面效果 (WP2's tab: the final layout and wording are checked after the merge)

    @Test("settings › 畫面效果: no None row and no creak switch; turning on fixes a stored None; 前往蓋子設定; 暫停中 (after merge)")
    func lidEffectsTab() async {
        let m = Fixture.model { $0.update { $0.lidEffects.style = .none } }
        let rec = ActionRecorder(model: m)
        let h = settings(m, rec, tab: .lidEffects, height: 2000)
        h.snapshot("c-settings-lideffects-off")
        expectText(h, ["畫面效果", "闔上蓋子時，桌面跟著往後倒、變模糊、變暗。需要螢幕錄製權限。"], "畫面效果 (off)")
        #expect(!h.allText().contains("流動"))
        #expect(h.pressToggle("畫面效果"))
        #expect(m.settings.lidEffects.enabled && m.settings.lidEffects.style == .drift, "a stored None becomes 流動")
        h.snapshot("c-settings-lideffects")
        expectText(h, ["流動", "暮色", "薄霧", "想要吱嘎聲？到「蓋子」分頁打開「蓋子吱嘎聲」。", "前往蓋子設定", "允許螢幕錄製…"], "畫面效果 (on)")
        for gone in ["無畫面效果", "加入開合吱嘎聲", "Lid Effects", "Drift", "Dusk", "Mist"] {
            #expect(!h.allText().contains(gone), "畫面效果 shows \(gone)")
        }
        #expect(h.press("暮色"))
        #expect(m.settings.lidEffects.style == .dusk)
        #expect(h.press("允許螢幕錄製…"))
        #expect(rec.calls == ["requestScreenRecording"])
        let tab = SettingsNavigation.shared.tab
        #expect(h.press("前往蓋子設定"))
        #expect(SettingsNavigation.shared.tab == .lid)
        SettingsNavigation.shared.tab = tab
        // ▶ 播放預覽: one call to the model.
        #expect(h.press("播放預覽"))
        #expect(rec.calls.last == "playLidEffectPreview")
        // Motion Cues pauses the fold.
        m.update { $0.motionCues.enabled = true }
        h.settle()
        expectText(h, ["暫停中：暈車輔助開著（兩者不能同時使用）。關掉暈車輔助就會恢復。"], "paused")
        let dark = settings(m, rec, tab: .lidEffects, height: 2000, dark: true)
        dark.snapshot("c-settings-lideffects-dark")
    }

    @Test("the preview card: follow my lid vs drag; no live angle starts part-way closed; ▶ waits for the playback")
    func lidEffectsPreviewCard() async {
        var fx = LidEffectsSettings()
        fx.enabled = true
        var played = 0
        let follow = RenderHarness(LidEffectPreviewCard(settings: fx, liveAngle: 104.4, sensorAvailable: true, onPlay: { played += 1 }),
                                   size: CGSize(width: 560, height: 260))
        expectText(follow, ["預覽角度 104°", "跟著我的蓋子", "播放預覽"], "follow")
        #expect(follow.pressToggle("跟著我的蓋子"))
        expectText(follow, ["預覽角度 104°"], "stays where it was")
        #expect(follow.press("播放預覽"))
        #expect(played == 1)
        #expect(follow.isEnabled("播放預覽") == false)
        #expect(await spin(follow, until: { follow.isEnabled("播放預覽") == true }, timeout: 6))
        // No live angle: the card starts part-way closed so the effect shows.
        let fresh = RenderHarness(LidEffectPreviewCard(settings: fx, liveAngle: nil, sensorAvailable: true, onPlay: {}),
                                  size: CGSize(width: 560, height: 260))
        expectText(fresh, ["預覽角度 60°"], "no live angle")
    }

    @Test("防盜模式 switch: off while armed asks the owner first; a failed check keeps it on")
    func guardedSwitch() async {
        let m = Fixture.model { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .armed
        }
        let rec = ActionRecorder(model: m)
        rec.disarmSucceeds = false
        let h = panel(m, rec)
        #expect(h.press("防盜模式"))
        #expect(await spin(h) { rec.calls == ["disarm"] })
        #expect(await spin(h) { !h.allText().isEmpty && m.settings.antiTheft.enabled })
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(m.settings.antiTheft.enabled, "a failed Touch ID check must not switch the mode off")
        rec.disarmSucceeds = true
        let tab = settings(m, rec, tab: .antiTheft, height: 2400)
        #expect(tab.pressToggle("防盜模式"))
        #expect(await spin(tab) { rec.calls == ["disarm", "disarm"] })
        #expect(await spin(tab) { !m.settings.antiTheft.enabled })
        // Idle (not armed): the switch acts directly, no check.
        m.live.antiTheft = .disabled
        h.settle()
        #expect(h.press("防盜模式"))
        #expect(m.settings.antiTheft.enabled)
        m.live.antiTheft = .idle
        h.settle()
        #expect(h.press("防盜模式"))
        #expect(!m.settings.antiTheft.enabled)
        #expect(rec.calls == ["disarm", "disarm"])
    }

    // MARK: Onboarding, about, all tabs (WP1 / WP2 views: checked after the merge)

    @Test("onboarding intent page: picking Anti-Theft explains lock-to-start (after merge)")
    func onboardingIntent() {
        // Both modes on: a second run of the onboarding preselects 兩者都要 (and a first run keeps the stored intent).
        let m = Fixture.model { m in
            m.update { $0.general.onboardingIntent = .both; $0.slap.enabled = true; $0.antiTheft.enabled = true }
            m.onboardingStep = .intent
        }
        let h = RenderHarness(OnboardingView(model: m), size: CGSize(width: 560, height: 640))
        h.snapshot("c-onboarding-intent")
        expectText(h, [OnboardingView.antiTheftHint(armingDelay: 10), "Touch ID"], "onboarding")
        #expect(!h.allText().contains("武裝") && !h.allText().contains("之後的版本"))
        #expect(h.press(L10n.intent(.slap)))
        #expect(!h.allText().contains(OnboardingView.antiTheftHint(armingDelay: 10)))
    }

    @Test("about tab: status rows (camera, Screen Recording, 闔蓋不睡) in plain words (after merge)")
    func aboutRows() {
        let m = Fixture.model { m in
            m.live.antiTheft = .armed
            m.permissions.camera = .granted
            m.permissions.screenRecording = .denied
        }
        let h = settings(m, ActionRecorder(model: m), tab: .about, height: 1600)
        expectText(h, ["闔蓋不睡", "未生效", "相機", "已允許", "螢幕錄製", "未允許"], "about")
        for word in ["武裝", "SleepDisabled", "Hz", "µs"] { #expect(!h.allText().contains(word), "about shows \(word)") }
    }

    @Test("every settings tab renders in the settings window view (no stub is touched while drawing) (after merge)")
    func allTabs() {
        let m = Fixture.model()
        let rec = ActionRecorder(model: m)
        let previous = SettingsNavigation.shared.tab
        defer { SettingsNavigation.shared.tab = previous }
        for tab in SettingsTab.allCases {
            SettingsNavigation.shared.tab = tab
            let h = RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()).environment(\.slapperActions, rec.actions),
                                  size: CGSize(width: SettingsRootView.width, height: 1200))
            let marker: [SettingsTab: String] = [.general: "登入時自動打開", .slap: "觸發力道", .packs: "匯入", .usb: "USB 插拔音效",
                                                 .lid: "蓋子吱嘎聲", .power: "充電器音效", .antiTheft: "防盜模式",
                                                 .motionCues: "暈車輔助", .lidEffects: "畫面效果", .about: "版本"]
            #expect(h.allText().contains(marker[tab]!), "\(tab) tab not shown")
            #expect(h.snapshot("c-tab-\(tab.rawValue)").nonBlankFraction > 0.01, "\(tab) rendered blank")
        }
        #expect(rec.calls.isEmpty)
    }
}
