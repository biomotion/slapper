// SettingsTabsUXTests.swift — (WP2) the eight settings tabs 一般 / 拍打 / 音效包 / 蓋子 / 充電器 / 暈車輔助 / 畫面效果 /
// 關於 follow the shared layout: the first switch has the menu row's name, a tab whose main switch is off shows only
// that switch and one sentence, every tab has at most one collapsed 進階 (關於: 診斷資訊), and the switches moved or
// added in this package change their own setting. Rendered offscreen (RenderHarness: never ordered front); button
// actions go to a recorder, so nothing plays, prompts, opens a window or calls SMAppService.
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

/// Records SlapperActions instead of running them (Screen Recording prompt, recenter, previews …).
@MainActor
private final class WP2ActionLog {
    var calls: [String] = []
    weak var model: SlapperModel?

    init(model: SlapperModel) { self.model = model }

    var actions: SlapperActions {
        SlapperActions(
            armAntiTheftNow: { [self] in calls.append("armNow") },
            disarmAntiTheft: { [self] in calls.append("disarm") },
            requestCameraAccess: { [self] in calls.append("requestCamera") },
            setKeepAwake: { [self] on in calls.append("keepAwake(\(on))") },
            repairKeepAwake: { [self] in calls.append("repairKeepAwake") },
            testSiren: { [self] in calls.append("testSiren") },
            requestScreenRecording: { [self] in calls.append("requestScreenRecording") },
            recenterMotionCues: { [self] in calls.append("recenter") },
            resetMotionCues: { [self] in
                calls.append("resetMotionCues")
                model?.update { s in
                    let on = s.motionCues.enabled
                    s.motionCues = MotionCuesSettings()
                    s.motionCues.enabled = on
                }
            },
            playLidEffectPreview: { [self] in calls.append("playLidEffectPreview") },
            openPrivacySettings: { [self] pane in calls.append("privacy \(pane.rawValue)") },
            chooseWallpaperImage: { [self] in
                calls.append("chooseImage")
                return nil
            },
            revealIntruderPhotos: { [self] in calls.append("revealIntruderPhotos") })
    }
}

@Suite("WP2 settings tabs UX", .serialized)
@MainActor
struct SettingsTabsUXTests {
    enum Tab: String, CaseIterable {
        case general, slap, packs, lid, power, motionCues, lidEffects, about

        /// The menu panel's row name of the tab's main switch (nil: no main switch).
        var mainSwitch: String? {
            switch self {
            case .slap: "拍打模式"
            case .lid: "蓋子吱嘎聲"
            case .power: "充電器音效"
            case .motionCues: "暈車輔助"
            case .lidEffects: "畫面效果"
            case .general, .packs, .about: nil
            }
        }

        /// The collapsed group's title.
        var advancedTitle: String { self == .about ? "診斷資訊（開發用）" : "進階" }

        /// A label that exists only inside the expanded group (with the main switch on).
        var advancedOnly: String {
            switch self {
            case .general: "重設所有設定…"
            case .slap: "偵測方式"
            case .packs: "重新掃描"
            case .lid: "闔蓋觸發角度"
            case .power: "規則的瓦數和充電器代碼，可以用「用目前的充電器建立…」自動填好。"
            case .motionCues: "低耗電模式時照常運作"
            case .lidEffects: "微調外觀"
            case .about: "Bundle ID"
            }
        }

        static let modes: [Tab] = [.slap, .lid, .power, .motionCues, .lidEffects]
    }

    static let width = SettingsRootView.width

    private static func view(_ tab: Tab, _ m: SlapperModel, advanced: Bool, login: LoginItemController) -> AnyView {
        switch tab {
        case .general: AnyView(GeneralSettingsTab(model: m, loginItem: login, advancedExpanded: advanced))
        case .slap: AnyView(SlapSettingsTab(model: m, advancedExpanded: advanced))
        case .packs: AnyView(PacksSettingsTab(model: m, advancedExpanded: advanced))
        case .lid: AnyView(LidSettingsTab(model: m, advancedExpanded: advanced))
        case .power: AnyView(PowerSettingsTab(model: m, advancedExpanded: advanced))
        case .motionCues: AnyView(MotionCuesSettingsTab(model: m, advancedExpanded: advanced))
        case .lidEffects: AnyView(LidEffectsSettingsTab(model: m, advancedExpanded: advanced))
        case .about: AnyView(AboutDebugTab(model: m, cachedAudioBytes: { 12_300_000 }, advancedExpanded: advanced))
        }
    }

    private static func offlineLogin(installed: Bool = true, state: LoginItemController.State = .off) -> LoginItemController {
        let home = URL(fileURLWithPath: "/Users/tester")
        let url = installed ? home.appendingPathComponent("Applications/Slapper.app")
                            : URL(fileURLWithPath: "/Users/tester/slapmac/dist/Slapper.app")
        return LoginItemController(offlineBundleURL: url, state: state, home: home)
    }

    private func render(_ tab: Tab, _ m: SlapperModel, advanced: Bool = false, height: CGFloat = 2400, dark: Bool = false,
                        login: LoginItemController? = nil, log: WP2ActionLog? = nil) -> RenderHarness {
        let actions = (log ?? WP2ActionLog(model: m)).actions
        let view = Self.view(tab, m, advanced: advanced, login: login ?? Self.offlineLogin())
            .frame(width: Self.width)
            .environment(\.slapperActions, actions)
        return RenderHarness(view, size: CGSize(width: Self.width, height: height), dark: dark)
    }

    /// Turns the tab's own switches on (the lid tab has two).
    private static func turnOn(_ tab: Tab, _ m: SlapperModel) {
        m.update { s in
            switch tab {
            case .slap: s.slap.enabled = true
            case .lid: s.lid.creakEnabled = true; s.lid.openCloseEnabled = true
            case .power: s.power.enabled = true
            case .motionCues: s.motionCues.enabled = true
            case .lidEffects: s.lidEffects.enabled = true
            case .general, .packs, .about: break
            }
        }
    }

    private static func turnOff(_ tab: Tab, _ m: SlapperModel) {
        m.update { s in
            switch tab {
            case .slap: s.slap.enabled = false
            case .lid: s.lid.creakEnabled = false; s.lid.openCloseEnabled = false
            case .power: s.power.enabled = false
            case .motionCues: s.motionCues.enabled = false
            case .lidEffects: s.lidEffects.enabled = false
            case .general, .packs, .about: break
            }
        }
    }

    /// The label text of every switch, in order (a grouped-form Toggle is a text node followed by an AXCheckBox).
    private static func switchLabels(_ h: RenderHarness) -> [String] {
        let nodes = h.nodes()
        var out: [String] = []
        for (i, n) in nodes.enumerated() where n.role == "AXCheckBox" {
            let label = nodes[..<i].last(where: { $0.role == "AXStaticText" })?.text ?? ""
            out.append(n.label.isEmpty ? label : n.label)
        }
        return out
    }

    private static func controls(_ h: RenderHarness) -> [RenderHarness.Node] {
        let roles: Set<String> = ["AXCheckBox", "AXButton", "AXSlider", "AXPopUpButton", "AXDisclosureTriangle",
                                  "AXRadioGroup", "AXRadioButton", "AXIncrementor", "AXTextField", "AXMenuButton"]
        return h.nodes().filter { roles.contains($0.role) }
    }

    private static func disclosures(_ h: RenderHarness) -> [RenderHarness.Node] {
        h.nodes().filter { $0.role == "AXDisclosureTriangle" }
    }

    // MARK: Main switch

    @Test("every mode tab starts with a switch named like its menu row")
    func firstSwitchMatchesMenuRow() {
        for tab in Tab.modes {
            let m = Fixture.model()
            for on in [false, true] {
                if on { Self.turnOn(tab, m) } else { Self.turnOff(tab, m) }
                let h = render(tab, m)
                let labels = Self.switchLabels(h)
                #expect(labels.first == tab.mainSwitch, "\(tab) (on=\(on)) first switch: \(labels.first ?? "none")")
                if tab == .lid { #expect(labels.dropFirst().first == "開蓋／闔蓋音效", "lid second switch \(labels)") }
            }
        }
    }

    @Test("main switch off: only the switch and its sentence (no other control, no 進階)")
    func offShowsOnlyTheSwitch() {
        for tab in Tab.modes {
            let m = Fixture.model()
            Self.turnOff(tab, m)
            let h = render(tab, m)
            h.snapshot("wp2-\(tab.rawValue)-off")
            let controls = Self.controls(h)
            let expected = tab == .lid ? 2 : 1
            #expect(controls.count == expected && controls.allSatisfy { $0.role == "AXCheckBox" },
                    "\(tab) off has \(controls.map { "\($0.role) \($0.text)" })")
            #expect(Self.disclosures(h).isEmpty, "\(tab) off shows a 進階 group")
            if tab != .lid {
                let texts = h.nodes().filter { $0.role == "AXStaticText" }.map(\.text)
                #expect(texts.count == 2, "\(tab) off texts: \(texts)")
            }
        }
        // 低耗電模式時照常運作 (both) can only be used while the feature is on: it is not shown at all when off.
        let m = Fixture.model()
        #expect(!render(.motionCues, m, advanced: true).allText().contains("低耗電模式時照常運作"))
        #expect(!render(.lidEffects, m, advanced: true).allText().contains("低耗電模式時照常運作"))
    }

    // MARK: 進階

    @Test("at most one collapsed 進階 per tab; expanding it shows its switches")
    func oneCollapsedAdvanced() {
        for tab in Tab.allCases {
            let m = Fixture.model()
            Self.turnOn(tab, m)
            let collapsed = render(tab, m)
            let groups = Self.disclosures(collapsed)
            #expect(groups.count == 1, "\(tab): \(groups.count) disclosure groups")
            #expect(groups.first?.label == tab.advancedTitle, "\(tab) group title \(groups.first?.label ?? "-")")
            #expect(groups.first?.value == "0", "\(tab) group is not collapsed by default")
            #expect(!collapsed.allText().contains(tab.advancedOnly), "\(tab) shows \(tab.advancedOnly) while collapsed")
            let open = render(tab, m, advanced: true)
            #expect(Self.disclosures(open).first?.value == "1")
            #expect(open.allText().contains(tab.advancedOnly), "\(tab) expanded lacks \(tab.advancedOnly)")
            // Only one group called 進階, and no tab-level "除錯" title.
            #expect(open.nodes().filter { $0.label == "進階" || $0.value == "進階" }.count <= 1)
        }
    }

    @Test("advanced switches are all there when expanded")
    func advancedSwitchesPresent() {
        let expected: [Tab: [String]] = [
            .general: ["也清除拍打次數"],
            .slap: ["打字時不算拍打", "開闔蓋子時不算拍打", "插線、拔線後不算拍打", "稍微延後拍打聲"],
            .lid: ["開蓋、闔蓋音效播放時降低吱嘎聲"],
            .motionCues: ["水平反向", "垂直反向", "低耗電模式時照常運作"],
            .lidEffects: ["微調外觀", "低耗電模式時照常運作"],
        ]
        for (tab, names) in expected {
            let m = Fixture.model()
            Self.turnOn(tab, m)
            let labels = Self.switchLabels(render(tab, m, advanced: true))
            for n in names { #expect(labels.contains(n), "\(tab) lacks switch \(n): \(labels)") }
        }
    }

    // MARK: Switches and their settings

    @Test("拍打: 依力道調整音量, the two plug switches (on = 1.5 s / 0.10 s, off = 0), typing and lid guards")
    func slapSwitches() {
        let m = Fixture.model()
        let h = render(.slap, m, advanced: true)
        #expect(m.settings.general.dynamicVolume)
        #expect(h.pressToggle("依力道調整音量"))
        #expect(!m.settings.general.dynamicVolume)
        #expect(h.allText().contains("每一下拍打都用同樣的音量。"))
        #expect(h.pressToggle("依力道調整音量"))
        #expect(m.settings.general.dynamicVolume)

        #expect(m.settings.advanced.plugImpactSuppression == 1.5)
        #expect(h.allText().contains("1.5 秒"))
        #expect(h.pressToggle("插線、拔線後不算拍打"))
        #expect(m.settings.advanced.plugImpactSuppression == 0)
        #expect(!h.nodes().contains { $0.role == "AXSlider" && $0.label == "時間" })   // its slider only while on
        #expect(h.pressToggle("插線、拔線後不算拍打"))
        #expect(m.settings.advanced.plugImpactSuppression == SlapSettingsTab.plugSuppressionOn)

        #expect(m.settings.advanced.impactLookahead == 0)
        #expect(!h.allText().contains("100 毫秒"))
        #expect(h.pressToggle("稍微延後拍打聲"))
        #expect(m.settings.advanced.impactLookahead == SlapSettingsTab.lookaheadOn)
        #expect(h.allText().contains("100 毫秒"))
        #expect(h.pressToggle("稍微延後拍打聲"))
        #expect(m.settings.advanced.impactLookahead == 0)

        #expect(h.pressToggle("打字時不算拍打"))
        #expect(!m.settings.advanced.typingGuard)
        #expect(h.pressToggle("開闔蓋子時不算拍打"))
        #expect(!m.settings.advanced.lidMotionGuard)
        // No lid angle sensor: the lid guard disappears.
        m.live.lid = .unavailable
        h.settle()
        #expect(!Self.switchLabels(h).contains("開闔蓋子時不算拍打"))
        // 主開關 off hides everything else.
        m.live.lid = .polling(hz: 10)
        #expect(h.pressToggle("拍打模式"))
        #expect(!m.settings.slap.enabled)
        #expect(Self.controls(h).count == 1)
    }

    @Test("拍打: 觸發力道 reads a word, ends say what happens; 冷卻時間 ends")
    func slapWording() {
        let m = Fixture.model()
        let h = render(.slap, m)
        let text = h.allText()
        for s in ["觸發力道", "輕輕碰就響", "用力拍才響", "拍了沒反應就往左；打字也會響就往右。", "冷卻時間", "連續響", "隔久一點",
                  "響過之後，這段時間內再拍不會響，也不計數。", "依力道調整音量", "試拍看看", "開始試拍"] {
            #expect(text.contains(s), "slap tab lacks \(s)")
        }
        #expect(text.contains(L10n.sensitivity(.high)))                  // default slider 0.25 = the 2nd preset
        #expect(SlapSettingsTab.nearestPreset(slider: 0) == .veryHigh)
        #expect(SlapSettingsTab.nearestPreset(slider: 0.26) == .high)
        #expect(SlapSettingsTab.nearestPreset(slider: 0.6) == .medium)
        #expect(SlapSettingsTab.nearestPreset(slider: 0.9) == .veryLow)
        #expect(SlapSettingsTab.nearestPreset(slider: .nan) == .high)
        #expect(SlapSettingsTab.forceWord(slider: 0.5) == L10n.sensitivity(.medium))
        // The g threshold is only in 進階.
        #expect(!text.contains(L10n.thresholdG(SensitivityScale.thresholdG(slider: 0.25, engine: .jerk))))
        let adv = render(.slap, m, advanced: true)
        #expect(adv.allText().contains("目前門檻"))
        #expect(adv.allText().contains(L10n.thresholdG(SensitivityScale.thresholdG(slider: 0.25, engine: .jerk))))
        #expect(adv.allText().contains(SlapSettingsTab.alwaysOnNote))
    }

    @Test("拍打: 試拍看看 starts and stops the slap test; leaving the tab stops it")
    func slapTest() {
        let m = Fixture.model()
        let h = render(.slap, m)
        #expect(h.press("開始試拍"))
        #expect(m.slapTest.running)
        m.apply(.slapTestLevel(g: 0.4))
        m.apply(.slapTestHit(peakG: 0.6))
        h.settle()
        #expect(h.allText().contains("偵測到 1 下"))
        #expect(h.nodes().contains { $0.label == "即時力道" })
        h.snapshot("wp2-slap-testing")
        #expect(h.press("停止"))
        #expect(!m.slapTest.running)
        #expect(h.allText().contains("最近一次："))

        // Through the settings window: switching to another tab ends a test this tab started.
        let m2 = Fixture.model()
        SettingsNavigation.shared.tab = .slap
        let root = RenderHarness(SettingsRootView(model: m2, loginItem: Self.offlineLogin()),
                                 size: CGSize(width: Self.width, height: 1400))
        #expect(root.press("開始試拍"))
        #expect(m2.slapTest.running)
        SettingsNavigation.shared.tab = .general
        root.settle()
        #expect(!m2.slapTest.running, "leaving 拍打 did not stop the slap test")
        SettingsNavigation.shared.tab = .general
    }

    @Test("一般: 登入時自動打開 (only from an installed copy), no moved rows, reset in 進階 with rule counts")
    func generalTab() {
        let m = Fixture.model()
        let login = Self.offlineLogin(installed: true)
        let h = render(.general, m, login: login)
        let text = h.allText()
        for s in ["啟動", "登入時自動打開", "打開後，登入 Mac 時會自動打開 Slapper。", "主音量", "所有聲音都跟著主音量，只有防盜警笛例外。",
                  "選單列顯示", "拍打次數", "總計 1,234 次", "歸零", "歡迎流程", "重新顯示歡迎流程…"] {
            #expect(text.contains(s), "general lacks \(s)")
        }
        for s in ["動態音量", "依力道調整音量", "本次啟動", "最近一次", "最近略過", "開機"] {
            #expect(!text.contains(s), "general still shows \(s)")
        }
        #expect(Self.switchLabels(h).first == "登入時自動打開")
        #expect(h.pressToggle("登入時自動打開"))
        #expect(login.state == .enabled)
        #expect(h.allText().contains("登入 Mac 時會自動打開 Slapper。"))
        #expect(h.pressToggle("登入時自動打開"))
        #expect(login.state == .off)

        // Not installed: cannot be turned on, the caption says how to install.
        let away = Self.offlineLogin(installed: false)
        let g = render(.general, m, login: away)
        #expect(g.allText().contains("請先用 make setup 安裝，再從「應用程式」資料夾打開 Slapper，才能使用這個選項。"))
        g.snapshot("wp2-general-not-installed")
        g.pressToggle("登入時自動打開")
        #expect(away.state == .off)
        // …but one that is on can still be turned off.
        let stale = Self.offlineLogin(installed: false, state: .enabled)
        let s = render(.general, m, login: stale)
        #expect(s.pressToggle("登入時自動打開"))
        #expect(stale.state == .off)
        let waiting = render(.general, m, login: Self.offlineLogin(state: .requiresApproval))
        #expect(waiting.allText().contains("等待允許：請到「系統設定」的「登入項目」允許 Slapper。"))
        #expect(waiting.allText().contains("打開「登入項目」設定…"))

        // Muted runs say so.
        let muted = Fixture.model(muted: true)
        #expect(render(.general, muted).allText().contains("靜音中：這次啟動不會發出聲音，設定照常儲存。"))

        // 進階: the reset.
        let adv = render(.general, m, advanced: true)
        #expect(adv.allText().contains("也清除拍打次數") && adv.allText().contains("重設所有設定…"))
        #expect(GeneralSettingsTab.resetMessage(includingCounter: false, lifetime: 1234)
                == "所有設定都會回到預設值，包含自訂警報桌布和每個音效包的個別設定。拍打次數（1,234 次）會保留。這個動作無法復原。")
        #expect(GeneralSettingsTab.resetMessage(includingCounter: true, lifetime: 7, usbRules: 2, chargerRules: 1)
                == "所有設定都會回到預設值，包含你建立的 2 條 USB 規則、1 條充電器規則、自訂警報桌布和每個音效包的個別設定。拍打次數（7 次）也會歸零。這個動作無法復原。")
        #expect(GeneralSettingsTab.resetMessage(includingCounter: false, lifetime: 0, usbRules: 0, chargerRules: 3)
                .contains("包含你建立的 3 條充電器規則、自訂警報桌布"))
    }

    @Test("LoginItemController: installed means under /Applications or ~/Applications")
    func installedLocation() {
        let home = URL(fileURLWithPath: "/Users/tester")
        #expect(LoginItemController.isInstalled(URL(fileURLWithPath: "/Applications/Slapper.app"), home: home))
        #expect(LoginItemController.isInstalled(URL(fileURLWithPath: "/Users/tester/Applications/Slapper.app"), home: home))
        #expect(LoginItemController.isInstalled(URL(fileURLWithPath: "/Applications/Tools/Slapper.app"), home: home))
        #expect(!LoginItemController.isInstalled(URL(fileURLWithPath: "/Users/tester/slapmac/dist/Slapper.app"), home: home))
        #expect(!LoginItemController.isInstalled(URL(fileURLWithPath: "/Users/tester/slapmac/.build/check-dist/Slapper.app"), home: home))
        #expect(!LoginItemController.isInstalled(URL(fileURLWithPath: "/Applications"), home: home))
        #expect(!LoginItemController.isInstalled(URL(fileURLWithPath: "/ApplicationsX/Slapper.app"), home: home))
        #expect(!LoginItemController.isInstalled(URL(fileURLWithPath: "/usr/local/bin/xctest"), home: home))
        let off = LoginItemController(offlineBundleURL: URL(fileURLWithPath: "/usr/local/bin/xctest"), state: .off, home: home)
        #expect(!off.canTurnOn && !off.switchEnabled)
        off.isOn = true
        #expect(off.state == .off)
    }

    @Test("音效包: 播放方式 tags only where they tell something; 連擊 only for a 連擊 pack; uses in words")
    func packsTab() {
        var s = SlapperSettings()
        let packs = Fixture.packs()
        let scream = packs.first { $0.id == "scream" }!
        let whiny = packs.first { $0.id == "whiny" }!
        let combo = packs.first { $0.id == "combo" }!
        #expect(PacksSettingsTab.showsModeTag(scream, settings: s))        // 連拍升級
        #expect(PacksSettingsTab.showsModeTag(combo, settings: s))         // 連擊
        #expect(!PacksSettingsTab.showsModeTag(whiny, settings: s))
        PackListLogic.setPlayMode(.random, packID: "whiny", in: &s)
        #expect(PacksSettingsTab.showsModeTag(whiny, settings: s))         // the user chose a mode
        let usb = packs.first { $0.id == "usb" }!
        let uses = PacksSettingsTab.uses(usb)
        #expect(!uses.contains(".") && uses.contains(L10n.eventKey("usb.attach")) && uses.contains(L10n.eventKey("power.connect")))
        #expect(uses.components(separatedBy: "、").count == Set(uses.components(separatedBy: "、")).count)

        let m = Fixture.model { $0.update { $0.slap.packID = "whiny" } }
        let h = render(.packs, m)
        let text = h.allText()
        for t in ["拍打用的音效包", "點一下選用，▶ 試聽。", "「哭哭哀怨」的設定", "播放方式", "音效包音量",
                  "播報員和螢幕閃光只在「連擊」播放方式使用。", "匯入自訂音效", "匯入…", PacksSettingsTab.importHelp] {
            #expect(text.contains(t), "packs lacks \(t)")
        }
        #expect(!Self.switchLabels(h).contains("播報員") && !Self.switchLabels(h).contains("螢幕閃光"))
        #expect(!text.contains("重新掃描"))                                 // in 進階
        // A 連擊 pack: the 連擊 section with both switches.
        m.update { $0.slap.packID = "combo" }
        h.settle()
        let labels = Self.switchLabels(h)
        #expect(labels.contains("播報員") && labels.contains("螢幕閃光"), "\(labels)")
        #expect(!h.allText().contains("播報員和螢幕閃光只在「連擊」播放方式使用。"))
        #expect(h.pressToggle("播報員"))
        #expect(!m.settings.slap.comboAnnouncer)
        h.snapshot("wp2-packs-combo")
        // 進階: rescan, other packs with their uses in words (no raw group keys), and the current lid names.
        let adv = render(.packs, m, advanced: true)
        let advText = adv.allText()
        for t in ["重新掃描", "其他音效包（USB、蓋子、警報等）", "USB 插拔", "開蓋／闔蓋", "蓋子吱嘎聲", "防盜警報"] {
            #expect(advText.contains(t), "packs 進階 lacks \(t)")
        }
        for raw in ["usb.attach", "lid.creak", "alarm.siren1", "power.connect", "開合"] {
            #expect(!advText.contains(raw), "packs 進階 shows \(raw)")
        }
        #expect(adv.press("重新掃描"))
        #expect(UITestProbe.calls.contains("rescan"))
        // A global override (settings file only) can be cleared there.
        m.update { $0.slap.playModeOverride = .random }
        adv.settle()
        #expect(adv.press("清除"))
        #expect(m.settings.slap.playModeOverride == nil)
    }

    @Test("蓋子: two feature sections, angle always, 進階 only while a feature is on; no sensor → one sentence")
    func lidTab() {
        let m = Fixture.model()
        let off = render(.lid, m)
        #expect(off.allText().contains("目前角度") && off.allText().contains("感測器："))
        #expect(Self.disclosures(off).isEmpty)
        #expect(off.pressToggle("開蓋／闔蓋音效"))
        #expect(m.settings.lid.openCloseEnabled)
        let text = off.allText()
        for t in ["開蓋時", "闔蓋時", "會播放「開蓋／闔蓋」的「開蓋」", "蓋子角度示意圖", "闔蓋 30°"] {
            #expect(text.contains(t), "lid (open/close on) lacks \(t)")
        }
        m.update { $0.lid.closeSound = .packDefault }
        off.settle()
        #expect(off.allText().contains("預設是內建的開蓋、闔蓋音效：會播放「開蓋／闔蓋」的「闔蓋」"))
        #expect(off.press("試聽開蓋時"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"lid\", key: Optional(\"lid.open\")) key=lid.open mode=lid")
        #expect(off.pressToggle("蓋子吱嘎聲"))
        #expect(m.settings.lid.creakEnabled)
        #expect(off.press("吱嘎聲"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"creak\", key: Optional(\"lid.creak\")) key=lid.creak mode=creak")
        let adv = render(.lid, m, advanced: true)
        let advText = adv.allText()
        for t in ["吱嘎聲的音效包", "蓋子吱嘎聲", "闔蓋觸發角度", "開蓋觸發角度", "用目前角度", "開蓋、闔蓋音效播放時降低吱嘎聲",
                  "讀不到角度時改用系統的闔蓋訊號（比較晚，可能來不及播完）。"] {
            #expect(advText.contains(t), "lid 進階 lacks \(t)")
        }
        #expect(adv.pressToggle("開蓋、闔蓋音效播放時降低吱嘎聲"))
        #expect(!m.settings.lid.duckCreakDuringOpenClose)
        m.live.lidAngle = 45
        adv.settle()
        #expect(adv.press("用目前角度"))
        #expect(m.settings.lid.closeTriggerAngle == 45)

        let none = Fixture.model { m in
            m.live.lid = .unavailable
            m.live.lidAngle = nil
            m.live.lidPhase = nil
        }
        let n = render(.lid, none)
        #expect(n.allText().contains("這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），蓋子相關功能無法使用。"))
        #expect(Self.controls(n).isEmpty)
        #expect(!n.allText().contains("目前角度"))
    }

    @Test("充電器: sounds, rules and 進階 only while on")
    func powerTab() {
        let m = Fixture.model { $0.live.power = PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: 80,
                                                                     adapter: Fixture.magsafe) }
        let h = render(.power, m)
        #expect(!h.allText().contains("目前狀態"))
        #expect(h.pressToggle("充電器音效"))
        #expect(m.settings.power.enabled)
        let text = h.allText()
        for t in ["接上或拔掉充電器時出聲。", "目前狀態", "聲音", "接上時", "拔掉時", "音量",
                  "依充電器自訂音效", "新增規則…", "用目前的充電器建立…", "由上往下比對，用第一條符合的規則；都不符合時用上面的聲音。"] {
            #expect(text.contains(t), "power lacks \(t)")
        }
        m.update { $0.power.disconnectSound = .packDefault }
        h.settle()
        #expect(h.allText().contains("預設是內建的充電器提示音："))
        #expect(h.press("試聽接上時"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"usb\", key: Optional(\"power.connect\")) key=power.connect mode=usb")
        let adv = render(.power, m, advanced: true)
        #expect(adv.allText().contains("電量變化不會出聲；0.3 秒內插上又拔掉（接觸不良）不算。透過擴充塢充電時，1.5 秒內只響比較重要的一聲。"))
    }

    @Test("暈車輔助: looks without original names, tuning, 進階 switches change their settings")
    func motionCuesTab() {
        let m = Fixture.model()
        let log = WP2ActionLog(model: m)
        Self.turnOn(.motionCues, m)
        let h = render(.motionCues, m, advanced: true, log: log)
        let text = h.allText()
        for t in ["外觀", "熔岩", "冰晶", "信標", "簡約", "調整", "靈敏度", "重新校正", "大小", "分布範圍", "明顯程度", "點數", "恢復預設"] {
            #expect(text.contains(t), "motion cues lacks \(t)")
        }
        for t in ["Lava", "Ice", "Beacon", "Simple", "Vehicle Motion Cues"] { #expect(!text.contains(t), "motion cues shows \(t)") }
        #expect(h.pressToggle("低耗電模式時照常運作"))
        #expect(m.settings.motionCues.runInLowPowerMode)
        #expect(h.pressToggle("水平反向"))
        #expect(m.settings.motionCues.reverseHorizontal)
        #expect(h.pressToggle("垂直反向"))
        #expect(m.settings.motionCues.reverseVertical)
        #expect(h.press("重新校正"))
        #expect(log.calls.contains("recenter"))
        #expect(h.press("恢復預設"))
        #expect(log.calls.contains("resetMotionCues") && !m.settings.motionCues.reverseVertical && m.settings.motionCues.enabled)
        // Paused: the reason in orange under the switch.
        m.update { $0.motionCues.runInLowPowerMode = false }
        m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 50, lowPowerMode: true)
        h.settle()
        let note = MotionCuesUILogic.pausedNote(settings: m.settings, lowPowerMode: true, lidClosed: false)
        #expect(note != nil && h.allText().contains(note ?? "—"))
        h.snapshot("wp2-motionCues-paused")
        m.update { $0.motionCues.look = .simple }
        m.permissions.screenRecording = .unknown
        m.live.power = nil
        h.settle()
        #expect(h.allText().contains("暫停中：「簡約」外觀需要螢幕錄製權限，請在下方「外觀」允許。"))
        #expect(h.press("允許螢幕錄製…"))
        #expect(log.calls.contains("requestScreenRecording"))
    }

    @Test("畫面效果: no 無 row, no creak switch, 前往蓋子設定, 微調外觀 switch, the old none style becomes 流動")
    func lidEffectsTab() {
        let m = Fixture.model()
        let log = WP2ActionLog(model: m)
        m.update { $0.lidEffects.style = .none }               // a stored pre-change value
        let h = render(.lidEffects, m, advanced: true, log: log)
        #expect(h.pressToggle("畫面效果"))
        #expect(m.settings.lidEffects.enabled && m.settings.lidEffects.style == .drift)
        let text = h.allText()
        for t in ["樣式", "流動", "暮色", "薄霧", "聲音", "想要吱嘎聲？到「蓋子」分頁打開「蓋子吱嘎聲」。", "前往蓋子設定",
                  "微調外觀", "從幾度開始摺疊", "低耗電模式時照常運作"] {
            #expect(text.contains(t), "lid effects lacks \(t)")
        }
        for t in ["Drift", "Dusk", "Mist", "Lid Effects", "無畫面效果", "加入開合吱嘎聲"] {
            #expect(!text.contains(t), "lid effects shows \(t)")
        }
        #expect(!h.nodes().contains { $0.label == "無" || $0.value == "無" })
        #expect(!Self.switchLabels(h).contains { $0.contains("吱嘎") }, "a creak switch is back: \(Self.switchLabels(h))")
        let creak = m.settings.lid.creakEnabled
        #expect(h.press("前往蓋子設定"))
        #expect(SettingsNavigation.shared.tab == .lid)
        #expect(m.settings.lid.creakEnabled == creak)
        SettingsNavigation.shared.tab = .general
        // 微調外觀 ↔ customization; the three multipliers only while on.
        #expect(!h.allText().contains("全部改回 100%"))
        #expect(h.pressToggle("微調外觀"))
        #expect(m.settings.lidEffects.customization == .custom)
        #expect(h.allText().contains("傾斜") && h.allText().contains("全部改回 100%"))
        #expect(h.pressToggle("微調外觀"))
        #expect(m.settings.lidEffects.customization == .defaults)
        #expect(h.pressToggle("低耗電模式時照常運作"))
        #expect(m.settings.lidEffects.runInLowPowerMode)
        // Screen Recording rows only while not allowed.
        m.permissions.screenRecording = .unknown
        h.settle()
        #expect(h.press("允許螢幕錄製…"))
        #expect(log.calls.contains("requestScreenRecording"))
        m.permissions.screenRecording = .granted
        h.settle()
        #expect(!h.allText().contains("允許螢幕錄製…"))
        #expect(!h.nodes().contains { $0.role == "AXHeading" && $0.label == "權限" })
        // A stored "none" while on is shown as paused.
        m.update { $0.lidEffects.style = .none }
        h.settle()
        #expect(h.allText().contains("暫停中：還沒有選樣式"))
        h.snapshot("wp2-lidEffects-paused-none")
        var fx = LidEffectsSettings()
        fx.style = .none
        LidEffectsSettingsTab.setEnabled(true, in: &fx)
        #expect(fx.enabled && fx.style == .drift)
        LidEffectsSettingsTab.setEnabled(false, in: &fx)
        #expect(!fx.enabled && fx.style == .drift)
        // Without a sensor: one sentence.
        m.live.lid = .unavailable
        h.settle()
        #expect(h.allText().contains("這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），無法使用畫面效果。"))
        #expect(Self.controls(h).isEmpty)
    }

    @Test("關於: intro, status, developer numbers only in 診斷資訊")
    func aboutTab() {
        let m = Fixture.model()
        let h = render(.about, m)
        let text = h.allText()
        for t in ["版本", AboutDebugTab.introText, "打開記錄檔資料夾", "狀態", "感測器", "蓋子角度感測器", "相機", "螢幕錄製", "闔蓋不睡"] {
            #expect(text.contains(t), "about lacks \(t)")
        }
        for t in ["µs", "make hwcheck", "Bundle ID", "重新顯示歡迎流程…", "除錯"] { #expect(!text.contains(t), "about shows \(t)") }
        let adv = render(.about, m, advanced: true)
        for t in ["Bundle ID", "啟動原因", "設定取樣間隔", "實測取樣率", "已收樣本", "漏失筆數", "資料中斷", "偵測方式", "USB 規則",
                  "電源", "音效包", "已解碼的音效快取", "12.3 MB", "記錄檔", "make hwcheck ARGS=stop"] {
            #expect(adv.allText().contains(t), "診斷資訊 lacks \(t)")
        }
        var p = PermissionsState()
        p.keepAwakeActive = true
        #expect(AboutDebugTab.keepAwakeText(p) == "生效中")
    }

    // MARK: Words

    static let forbidden = ["M1", "jerk", "STA/LTA", "CUSUM", "MAD", "峰度", "SLAPPER_", "µs", "Hz", "SleepDisabled", "pmset",
                            "守護行程", "武裝", "已校正", "舊版", "Anti-Theft", "Selfie of Shame", "Vehicle Motion Cues",
                            "Lid Effects", "Lid Creak", "USB Moaner", "Combo", "依力道分級", "依力道排序", "開合",
                            "加入開合吱嘎聲", "開機自動啟動", "桌面與螢幕保護程式", "蝴蝶降落", "全力一擊"]

    static func violations(_ text: String) -> [String] {
        var out = forbidden.filter(text.contains)
        let g = try! NSRegularExpression(pattern: "[0-9] ?g(?![A-Za-z])")
        for match in g.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let r = Range(match.range, in: text) {
                let line = text[..<r.lowerBound].split(separator: "\n").last.map(String.init) ?? ""
                out.append("g value: …\(line.suffix(20))\(text[r])")
            }
        }
        return out
    }

    /// Shared labels (L10n) that still carry a forbidden word. Merged, there must be none: the scan below no longer
    /// leaves anything out, and this list is asserted empty so an old wording cannot hide.
    static func pendingSharedLabels(_ m: SlapperModel) -> [String] {
        var labels: [String] = PlayMode.allCases.map(L10n.playMode)
        labels += DetectorEngine.allCases.flatMap { [L10n.detectorEngine($0), L10n.detectorEngineDescription($0)] }
        labels += [L10n.lidService(m.live.lid), L10n.sensorStatus(m.live.accel, enabled: true),
                   L10n.sensorStatus(m.live.accel, enabled: false), L10n.impact(m.live.lastImpact)]
        labels += MenuBarDisplay.allCases.map(L10n.menuBarDisplay)
        labels += SensitivityPreset.allCases.map(L10n.sensitivity)
        return labels.filter { !violations($0).isEmpty }.sorted { $0.count > $1.count }
    }

    private func scan(_ h: RenderHarness, _ what: String, pending: [String], allowing allowed: [String] = []) {
        #expect(pending.isEmpty, "\(what): shared labels with forbidden words: \(pending)")
        var text = h.allText()
        for a in allowed { text = text.replacingOccurrences(of: a, with: "") }
        let bad = Self.violations(text)
        #expect(bad.isEmpty, "\(what): \(bad)")
    }

    @Test("no jargon or old names: every tab off / on / 進階 (關於 › 診斷資訊 excepted)")
    func forbiddenWords() {
        for tab in Tab.allCases {
            let m = Fixture.model()
            let pending = Self.pendingSharedLabels(m)
            Self.turnOff(tab, m)
            scan(render(tab, m), "\(tab) off", pending: pending)
            Self.turnOn(tab, m)
            scan(render(tab, m), "\(tab) on", pending: pending)
            if tab != .about {
                let threshold = L10n.thresholdG(SensitivityScale.thresholdG(slider: m.settings.slap.sensitivity,
                                                                             engine: m.settings.advanced.detectorEngine))
                scan(render(tab, m, advanced: true), "\(tab) 進階", pending: pending,
                     allowing: tab == .slap ? [threshold] : [])
            }
        }
        // The combo pack (連擊 section) and a muted run.
        let combo = Fixture.model(muted: true) { $0.update { $0.slap.packID = "combo" } }
        scan(render(.packs, combo, advanced: true), "packs (combo, muted)", pending: Self.pendingSharedLabels(combo))
        scan(render(.general, combo, advanced: true), "general (muted)", pending: Self.pendingSharedLabels(combo))
    }

    // MARK: Snapshots

    @Test("snapshots: each tab 640 pt — default, on, 進階 (light), plus dark")
    func snapshots() {
        for tab in Tab.allCases {
            let m = Fixture.model { m in
                m.live.power = PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: 80, adapter: Fixture.magsafe)
            }
            Self.turnOff(tab, m)
            let off = render(tab, m, height: 1100)
            #expect(off.snapshot("wp2-\(tab.rawValue)-1-default").nonBlankFraction > 0.01)
            Self.turnOn(tab, m)
            let on = render(tab, m, height: 2000)
            #expect(on.snapshot("wp2-\(tab.rawValue)-2-on").nonBlankFraction > 0.01)
            let adv = render(tab, m, advanced: true, height: 2600)
            #expect(adv.snapshot("wp2-\(tab.rawValue)-3-advanced").nonBlankFraction > 0.01)
            let dark = render(tab, m, advanced: true, height: 2600, dark: true)
            #expect(dark.snapshot("wp2-\(tab.rawValue)-4-advanced-dark").nonBlankFraction > 0.01)
        }
    }
}
