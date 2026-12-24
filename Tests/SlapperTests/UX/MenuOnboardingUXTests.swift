// MenuOnboardingUXTests.swift — the menu panel and the welcome flow read clearly: three groups (聲音／防盜／畫面),
// one switch and one › link per mode, paused modes say why in orange, quitting while Anti-Theft protects asks
// first, the welcome flow re-run keeps the switches, and no jargon or internal name reaches the screen.
//
// Everything renders offscreen through RenderHarness (never ordered front). Pressing 結束 Slapper or a › link goes
// through MenuPanelV2's test seams (quitAction / openSettingsHook), so nothing quits, opens a window or plays.
// PNGs land in $BUI_SNAPSHOT_DIR when it is set.
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

/// Words and internal names that must not reach the screen (docs: acceptance › 禁用詞掃描).
enum ForbiddenWords {
    static let list = ["M1", "jerk", "STA/LTA", "CUSUM", "MAD", "峰度", "SLAPPER_", "µs", "Hz", "SleepDisabled", "pmset",
                       "守護行程", "武裝", "已校正", "舊版", "Anti-Theft", "Selfie of Shame", "Vehicle Motion Cues",
                       "Lid Effects", "Lid Creak", "USB Moaner", "Combo", "依力道分級", "依力道排序", "開合",
                       "加入開合吱嘎聲", "開機自動啟動", "桌面與螢幕保護程式", "蝴蝶降落", "全力一擊"]

    /// A number followed by a g unit ("0.25 g", "1.5g").
    static let gValue = try! NSRegularExpression(pattern: #"[0-9]\s?g(?![A-Za-z])"#)

    static func violations(in text: String) -> [String] {
        var out = list.filter { text.contains($0) }
        let range = NSRange(text.startIndex..., in: text)
        for match in gValue.matches(in: text, range: range) {
            if let r = Range(match.range, in: text) { out.append("g value “\(text[r])”") }
        }
        return out
    }
}

/// SlapperActions that only record (no Touch ID, camera, admin prompt, window or system change).
@MainActor
final class MenuUXActions {
    var calls: [String] = []
    weak var model: SlapperModel?

    init(model: SlapperModel) { self.model = model }

    var actions: SlapperActions {
        SlapperActions(
            armAntiTheftNow: { [self] in calls.append("armNow") },
            disarmAntiTheft: { [self] in
                calls.append("disarm")
                model?.live.antiTheft = .idle
            },
            requestCameraAccess: { [self] in calls.append("camera") },
            setKeepAwake: { [self] on in calls.append("keepAwake \(on)") },
            repairKeepAwake: { [self] in calls.append("repairKeepAwake") },
            testSiren: { [self] in calls.append("testSiren") },
            requestScreenRecording: { [self] in calls.append("screenRecording") },
            recenterMotionCues: { [self] in calls.append("recenter") },
            resetMotionCues: { [self] in calls.append("resetMotionCues") },
            playLidEffectPreview: { [self] in calls.append("lidPreview") },
            openPrivacySettings: { [self] pane in calls.append("privacy \(pane.rawValue)") },
            chooseWallpaperImage: { [self] in calls.append("chooseImage"); return nil },
            revealIntruderPhotos: { [self] in calls.append("reveal") })
    }
}

@Suite("UX: menu panel and welcome flow", .serialized)
@MainActor
struct MenuOnboardingUXTests {
    static let rowTitles = ["拍打模式", "USB 插拔音效", "蓋子吱嘎聲", "開蓋／闔蓋音效", "充電器音效", "防盜模式", "暈車輔助", "畫面效果"]
    static let rowTitlesWithoutLid = ["拍打模式", "USB 插拔音效", "充電器音效", "防盜模式", "暈車輔助"]

    // MARK: Helpers

    private func panel(_ m: SlapperModel, _ rec: MenuUXActions, dark: Bool = false) -> RenderHarness {
        // The window background is drawn by the view: cacheDisplay leaves the window's own background out, which
        // would show dark-mode text on white.
        let h = RenderHarness(MenuPanelV2(model: m).environment(\.slapperActions, rec.actions)
                                .background(Color(nsColor: .windowBackgroundColor)),
                              size: CGSize(width: 320, height: 1100), dark: dark)
        fit(h)
        return h
    }

    /// Sizes the window to the panel's own height (as the menu-bar window does).
    private func fit(_ h: RenderHarness) {
        h.settle()
        h.host.frame.size = CGSize(width: 320, height: max(200, h.fittingSize.height))
        h.window.setContentSize(h.host.frame.size)
        h.settle()
    }

    private func onboarding(_ m: SlapperModel, dark: Bool = false) -> RenderHarness {
        RenderHarness(OnboardingView(model: m).background(Color(nsColor: .windowBackgroundColor)),
                      size: CGSize(width: 560, height: 500), dark: dark)
    }

    private func expectText(_ h: RenderHarness, _ strings: [String], _ what: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        let text = h.allText()
        for s in strings { #expect(text.contains(s), "\(what) lacks “\(s)”", sourceLocation: sourceLocation) }
    }

    private func expectClean(_ h: RenderHarness, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let bad = ForbiddenWords.violations(in: h.allText())
        #expect(bad.isEmpty, "\(what) shows forbidden words: \(bad)", sourceLocation: sourceLocation)
    }

    /// The › links present (accessibility label "<row title>設定").
    private func links(_ h: RenderHarness) -> [String] {
        var seen: [String] = []
        for n in h.nodes() where n.role == "AXButton" && n.label.hasSuffix("設定") {
            let title = String(n.label.dropLast(2))
            if Self.rowTitles.contains(title), !seen.contains(title) { seen.append(title) }
        }
        return seen
    }

    /// Lets the views' MainActor tasks run (disarm is async) until `condition` holds or 2 s pass.
    private func waitFor(_ h: RenderHarness, until condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
            h.settle()          // synchronous: also turns the run loop (RunLoop is unavailable in async code)
        }
        return condition()
    }

    /// A model whose welcome flow was never finished (Fixture's model is an upgraded install: flow done).
    private func firstRunModel(configure: (SlapperModel) -> Void = { _ in }) -> SlapperModel {
        streamingModel { m in
            m.update { $0.general.onboardingCompletedVersion = 0; $0.general.onboardingIntent = nil }
            configure(m)
        }
    }

    private func streamingModel(muted: Bool = false, configure: (SlapperModel) -> Void = { _ in }) -> SlapperModel {
        Fixture.model(muted: muted) { m in
            m.live.accel = .streaming(rateHz: 800)
            configure(m)
        }
    }

    // MARK: Menu panel structure

    @Test("menu panel: three groups, one switch and one › link per mode (8 with a lid sensor, 5 without)")
    func groupsAndLinks() {
        let m = streamingModel()
        let rec = MenuUXActions(model: m)
        let h = panel(m, rec)
        h.snapshot("ux-menu-default-light")
        expectText(h, ["Slapper", "正在偵測拍打", "聲音", "防盜", "畫面", "主音量", "拍打次數", "本次啟動", "最近一次",
                       "測試音效", "設定…", "結束 Slapper"], "menu panel")
        expectText(h, ["拍一下 MacBook 就出聲", "插入、拔除 USB 裝置時出聲", "慢慢開闔蓋子時像老木門一樣響",
                       "打開、闔上蓋子時各響一聲 · 目前 104°", "接上、拔掉充電器時出聲", "鎖定螢幕後有人動電腦就響警笛",
                       "螢幕兩側的圓點跟著車子動", "闔上蓋子時桌面跟著往後倒"], "menu subtitles")
        #expect(links(h) == Self.rowTitles, "links: \(links(h))")
        let height = h.fittingSize.height
        #expect(height > 400 && height < 760, "fitting height \(height)")
        // Each row's switch changes its own setting.
        #expect(h.press("蓋子吱嘎聲"))
        #expect(m.settings.lid.creakEnabled && !m.settings.lid.openCloseEnabled)
        #expect(h.press("開蓋／闔蓋音效"))
        #expect(m.settings.lid.openCloseEnabled)
        #expect(h.press("拍打模式"))
        #expect(!m.settings.slap.enabled)
        h.settle()
        expectText(h, ["拍打模式已關閉"], "header (slap off)")
        // Without a lid angle sensor: 5 rows, 5 links.
        m.live.lid = .unavailable
        fit(h)
        h.snapshot("ux-menu-no-lid-sensor")
        #expect(links(h) == Self.rowTitlesWithoutLid, "links without lid: \(links(h))")
        expectClean(h, "menu panel (no lid sensor)")
        #expect(rec.calls.isEmpty)
    }

    @Test("menu panel: the 拍打模式 › opens Settings on the 拍打 tab; every link opens its own tab")
    func linksOpenTheirTabs() {
        let m = streamingModel()
        let h = panel(m, MenuUXActions(model: m))
        var opened: [SettingsTab?] = []
        MenuPanelV2.openSettingsHook = { opened.append($0) }
        defer { MenuPanelV2.openSettingsHook = nil }
        #expect(h.press("拍打模式設定"))
        #expect(opened == [.slap])
        for (title, tab) in [("USB 插拔音效", SettingsTab.usb), ("蓋子吱嘎聲", .lid), ("開蓋／闔蓋音效", .lid),
                             ("充電器音效", .power), ("防盜模式", .antiTheft), ("暈車輔助", .motionCues),
                             ("畫面效果", .lidEffects)] {
            opened.removeAll()
            #expect(h.press(title + "設定"), "\(title) link")
            #expect(opened == [tab], "\(title) link opened \(opened)")
        }
        opened.removeAll()
        #expect(h.press("設定…"))
        #expect(opened == [nil])
    }

    @Test("menu panel: header status in plain words")
    func headerStatus() {
        #expect(MenuPanelLogic.headerStatus(accel: .streaming(rateHz: 800), slapEnabled: true) == "正在偵測拍打")
        #expect(MenuPanelLogic.headerStatus(accel: .starting, slapEnabled: true) == "感測器啟動中…")
        #expect(MenuPanelLogic.headerStatus(accel: .stalled, slapEnabled: true) == "感測器沒有回應，重新喚醒中…")
        #expect(MenuPanelLogic.headerStatus(accel: .failed("IOServiceOpen 0xe00002c2"), slapEnabled: true) == "讀不到動作感測器")
        #expect(MenuPanelLogic.headerStatus(accel: .streaming(rateHz: 800), slapEnabled: false) == "拍打模式已關閉")
        for state in [AccelState.stopped, .starting, .streaming(rateHz: 799.6), .stalled, .failed("x")] {
            for on in [true, false] {
                #expect(ForbiddenWords.violations(in: MenuPanelLogic.headerStatus(accel: state, slapEnabled: on)).isEmpty)
            }
        }
    }

    @Test("menu panel: muted run shows 靜音中, the counters show no g values")
    func mutedAndCounters() {
        let m = streamingModel(muted: true) { m in
            let now = Date()
            m.live.lastImpact = ImpactSummary(peakG: 0.81, peakJerk: 40, tier: .slap, intensity: 0.4, volume: 0.6,
                                              soundFile: "x.caf", date: now.addingTimeInterval(-5))
            m.live.lastReject = RejectSummary(peakG: 0.12, tier: .tap, reason: "typing", date: now)
            m.live.comboCount = 5
            m.live.comboTier = 4
            m.setNotice(AppNotice(id: "muted", kind: .info, text: "靜音中：這次啟動不會發出任何聲音。"))
        }
        let rec = MenuUXActions(model: m)
        let h = panel(m, rec)
        h.snapshot("ux-menu-muted")
        expectText(h, ["靜音中", "拍打 · ", "略過：正在打字或使用觸控板（", "連擊 5（第 4 階）", "總計 1,234 次"], "muted panel")
        expectClean(h, "muted panel")
        let dark = panel(m, rec, dark: true)
        dark.snapshot("ux-menu-muted-dark")
    }

    // MARK: Anti-Theft group

    @Test("menu panel: 防盜 states — side effects while 待命中, 立即開始警戒, 解除警戒…, red banner while 警報中")
    func antiTheftStates() async {
        let m = streamingModel { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .idle
        }
        let rec = MenuUXActions(model: m)
        let h = panel(m, rec)
        h.snapshot("ux-menu-idle")
        expectText(h, ["待命中：鎖定螢幕 10 秒後開始警戒", "警戒時會換成警報桌布、警報時會調大音量", "立即開始警戒"], "idle")
        #expect(!h.allText().contains("解除警戒"))
        expectClean(h, "idle")
        #expect(h.press("立即開始警戒"))
        #expect(rec.calls == ["armNow"])
        // Only the options that are on are listed; none → no line.
        m.update { $0.antiTheft.swapWallpaper = false }
        h.settle()
        #expect(h.allText().contains("警報時會調大音量") && !h.allText().contains("警報桌布"))
        m.update { $0.antiTheft.overrideSystemVolume = false }
        h.settle()
        #expect(!h.allText().contains("警報時會調大音量"))
        m.update { $0.antiTheft.swapWallpaper = true; $0.antiTheft.overrideSystemVolume = true }

        m.live.antiTheft = .arming
        fit(h)
        h.snapshot("ux-menu-arming")
        expectText(h, ["倒數中：10 秒後開始警戒", "解除警戒…"], "arming")
        #expect(!h.allText().contains("警戒時會換成警報桌布"))
        expectClean(h, "arming")

        m.live.antiTheft = .armed
        fit(h)
        h.snapshot("ux-menu-armed")
        expectText(h, ["警戒中：有人動電腦就會響", "解除警戒…"], "armed")
        #expect(!h.allText().contains("立即開始警戒"))
        expectClean(h, "armed")
        let armedDark = panel(m, rec, dark: true)
        armedDark.snapshot("ux-menu-armed-dark")

        m.live.antiTheft = .alarming
        m.live.alarmLevel = 2
        fit(h)
        h.snapshot("ux-menu-alarming")
        expectText(h, ["警報中！第 2 級", "解除警戒…"], "alarming")
        expectClean(h, "alarming")
        #expect(h.press("解除警戒…"))
        #expect(await waitFor(h) { rec.calls.contains("disarm") })
    }

    @Test("menu panel: 結束 Slapper asks first while Anti-Theft protects the Mac, and quits right away otherwise")
    func quitConfirmation() {
        let m = streamingModel { m in
            m.update { $0.antiTheft.enabled = true }
            m.live.antiTheft = .armed
        }
        let h = panel(m, MenuUXActions(model: m))
        var quits = 0
        MenuPanelV2.quitAction = { quits += 1 }
        defer { MenuPanelV2.quitAction = { NSApp.terminate(nil) } }

        #expect(h.press("結束 Slapper"))
        fit(h)
        h.snapshot("ux-menu-quit-confirm")
        #expect(quits == 0, "quit without confirmation")
        expectText(h, [MenuPanelLogic.quitWhileProtectingQuestion, "結束並解除警戒", "取消"], "quit confirmation")
        #expect(MenuPanelLogic.quitWhileProtectingQuestion == "防盜正在警戒。結束 Slapper 會同時解除警戒，確定要結束嗎？")
        #expect(h.press("取消"))
        #expect(quits == 0)
        #expect(!h.allText().contains("結束並解除警戒"))
        #expect(h.press("結束 Slapper"))
        #expect(h.press("結束並解除警戒"))
        #expect(quits == 1)
        // Counting down and alarming ask too.
        for phase in [AntiTheftPhase.arming, .alarming] {
            m.live.antiTheft = phase
            h.settle()
            #expect(h.press("結束 Slapper"))
            #expect(quits == 1 && h.allText().contains("結束並解除警戒"), "\(phase)")
            #expect(h.press("取消"))
        }
        // Not protecting: quits at once, no box.
        for phase in [AntiTheftPhase.idle, .disabled] {
            m.live.antiTheft = phase
            h.settle()
            let before = quits
            #expect(h.press("結束 Slapper"))
            #expect(quits == before + 1, "\(phase)")
            #expect(!h.allText().contains("結束並解除警戒"))
        }
    }

    // MARK: 畫面 group: paused reasons

    @Test("menu panel: a mode that is on but paused says why in orange; its switch stays on")
    func pausedReasons() {
        let m = streamingModel { m in
            m.update { $0.motionCues.enabled = true; $0.lidEffects.enabled = true }
            m.permissions.screenRecording = .granted
            m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 40, lowPowerMode: true)
        }
        let h = panel(m, MenuUXActions(model: m))
        h.snapshot("ux-menu-paused")
        expectText(h, ["暫停中：低耗電模式", "暫停中：暈車輔助開著"], "paused (low power, motion cues)")
        #expect(m.settings.motionCues.enabled && m.settings.lidEffects.enabled)
        expectClean(h, "paused")
        let dark = panel(m, MenuUXActions(model: m), dark: true)
        dark.snapshot("ux-menu-paused-dark")

        // The logic behind the orange text.
        var s = m.settings
        let lp = MenuPanelLogic.motionCuesRow(s, screenRecording: .granted, lowPowerMode: true)
        #expect(lp == MenuPanelLogic.RowSubtitle(text: "暫停中：低耗電模式", warning: true))
        #expect(MenuPanelLogic.motionCuesRow(s, screenRecording: .granted, lowPowerMode: true, lidClosed: true).text == "暫停中：蓋子闔著")
        s.motionCues.runInLowPowerMode = true
        #expect(MenuPanelLogic.motionCuesRow(s, screenRecording: .granted, lowPowerMode: true)
                == MenuPanelLogic.RowSubtitle(text: "螢幕兩側的圓點跟著車子動 · 熔岩", warning: false))
        s.motionCues.look = .simple
        #expect(MenuPanelLogic.motionCuesRow(s, screenRecording: .denied) == MenuPanelLogic.RowSubtitle(text: "需要螢幕錄製權限", warning: true))
        s.motionCues.enabled = false
        #expect(MenuPanelLogic.motionCuesRow(s, screenRecording: .denied).warning == false)

        #expect(MenuPanelLogic.lidEffectsRow(s, screenRecording: .granted, lowPowerMode: true)
                == MenuPanelLogic.RowSubtitle(text: "暫停中：低耗電模式", warning: true))
        s.lidEffects.runInLowPowerMode = true
        #expect(MenuPanelLogic.lidEffectsRow(s, screenRecording: .granted, lowPowerMode: true)
                == MenuPanelLogic.RowSubtitle(text: "闔上蓋子時桌面往後倒 · 流動", warning: false))
        #expect(MenuPanelLogic.lidEffectsRow(s, screenRecording: .unknown).text == "需要螢幕錄製權限")
        s.lidEffects.style = .none
        #expect(MenuPanelLogic.lidEffectsRow(s, screenRecording: .granted)
                == MenuPanelLogic.RowSubtitle(text: "暫停中：還沒有選樣式", warning: true))
        s.lidEffects.enabled = false
        #expect(MenuPanelLogic.lidEffectsRow(s, screenRecording: .granted)
                == MenuPanelLogic.RowSubtitle(text: "闔上蓋子時桌面跟著往後倒", warning: false))

        // Lid closed pauses Motion Cues; an old "無" style pauses Lid Effects (rendered).
        m.live.lidPhase = .closed
        m.update { $0.lidEffects.style = .none; $0.motionCues.enabled = true }
        h.settle()
        expectText(h, ["暫停中：蓋子闔著", "暫停中：還沒有選樣式"], "paused (lid closed, no style)")
    }

    @Test("menu panel: every state is free of jargon (default, all on, 待命中, 倒數中, 警戒中, 警報中, muted, no lid sensor)")
    func forbiddenWordScan() {
        let configs: [(String, (SlapperModel) -> Void)] = [
            ("default", { _ in }),
            ("all on", { m in
                m.update { s in
                    s.usb.enabled = true; s.lid.creakEnabled = true; s.lid.openCloseEnabled = true; s.power.enabled = true
                    s.antiTheft.enabled = true; s.motionCues.enabled = true; s.lidEffects.enabled = true
                }
                m.live.antiTheft = .idle
                m.permissions.screenRecording = .granted
                m.learnNextUSBDevice = true
            }),
            ("idle", { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .idle }),
            ("arming", { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .arming }),
            ("armed", { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .armed }),
            ("alarming", { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .alarming; m.live.alarmLevel = 3 }),
            ("no lid sensor", { m in m.live.lid = .unavailable }),
            ("sensor failed", { m in m.live.accel = .failed("IOServiceOpen 0xe00002c2") }),
            ("stalled", { m in m.live.accel = .stalled }),
        ]
        for (name, configure) in configs {
            let m = streamingModel(configure: configure)
            let h = panel(m, MenuUXActions(model: m))
            expectClean(h, "menu panel (\(name))")
        }
        let muted = streamingModel(muted: true)
        expectClean(panel(muted, MenuUXActions(model: muted)), "menu panel (muted)")
    }

    // MARK: Welcome flow

    @Test("welcome flow: every page renders without jargon; the slap test shows a force bar, not g values")
    func onboardingPages() {
        let m = firstRunModel()
        let h = onboarding(m)
        h.snapshot("ux-onboarding-1-welcome")
        expectText(h, ["歡迎使用 Slapper", "拍一下 MacBook，它就會叫。"], "welcome")
        expectClean(h, "welcome")
        #expect(h.press("下一步"))
        h.snapshot("ux-onboarding-2-reminder")
        expectText(h, ["開始之前", "主音量", "光敏性", "輕一點"], "reminder")
        #expect(!h.allText().contains("內容提醒"), "no pack has a content warning: the line stays hidden")
        expectClean(h, "reminder")
        #expect(h.press("下一步"))
        h.snapshot("ux-onboarding-3-intent")
        expectText(h, ["你想用 Slapper 做什麼？", "拍打", "防盜", "兩者都要"], "intent")
        #expect(!h.allText().contains(OnboardingView.rerunNote), "first run: no re-run note")
        expectClean(h, "intent")
        #expect(h.press("防盜"))
        h.snapshot("ux-onboarding-3-intent-antitheft")
        expectText(h, ["鎖定螢幕（⌃⌘Q）10 秒後開始警戒", "Touch ID", "鎖定畫面會換成警報圖"], "intent (防盜)")
        expectClean(h, "intent (防盜)")
        #expect(h.press("兩者都要"))
        #expect(h.press("下一步"))
        #expect(m.onboardingStep == .slapTest)
        h.snapshot("ux-onboarding-4-slaptest")
        expectText(h, ["拍打測試", "觸發力道", "輕", "輕輕碰就響", "用力拍才響", "拍了沒反應？把「觸發力道」往左調；打字也會響就往右調。"],
                   "slap test")
        #expect(!h.allText().contains("門檻"))
        expectClean(h, "slap test")
        m.live.accel = .failed("IOServiceOpen 0xe00002c2")
        h.settle()
        h.snapshot("ux-onboarding-4-slaptest-failed")
        expectText(h, ["讀不到動作感測器。可以先略過，之後在選單列的 ✋ 查看狀態。"], "slap test (failed)")
        #expect(!h.allText().contains("0xe00002c2"))
        expectClean(h, "slap test (failed)")
        m.live.accel = .streaming(rateHz: 800)
        m.slapTest.detectedHits = 1
        h.settle()
        h.snapshot("ux-onboarding-4-slaptest-passed")
        #expect(h.press("下一步"))
        #expect(m.onboardingStep == .done)
        h.snapshot("ux-onboarding-5-done")
        expectText(h, ["準備好了！", OnboardingView.doneSummary(intent: .both, slapTestPassed: true), OnboardingView.doneFooter], "done")
        expectClean(h, "done")
        #expect(m.settings.slap.enabled && m.settings.antiTheft.enabled)
        // Dark mode, intent page of a re-run.
        m.onboardingStep = .intent
        let dark = onboarding(m, dark: true)
        dark.snapshot("ux-onboarding-3-intent-rerun-dark")
        expectText(dark, [OnboardingView.rerunNote], "re-run intent")
        expectClean(dark, "re-run intent")
    }

    @Test("welcome flow re-run: both switches on pre-selects 兩者都要; finishing without a new pick changes nothing")
    func rerunKeepsSwitches() {
        let m = streamingModel { m in
            m.update { s in
                s.general.onboardingCompletedVersion = 1
                s.general.onboardingIntent = .slap        // stale: the switches win
                s.slap.enabled = true
                s.antiTheft.enabled = true
            }
            m.onboardingStep = .intent
        }
        let h = onboarding(m)
        expectText(h, [OnboardingView.rerunNote, "鎖定螢幕（⌃⌘Q）10 秒後開始警戒"], "re-run intent (both)")
        #expect(h.press("下一步"))
        #expect(m.onboardingStep == .slapTest)
        #expect(h.press("略過"))
        #expect(m.onboardingStep == .done)
        #expect(m.settings.slap.enabled && m.settings.antiTheft.enabled)
        #expect(m.settings.general.onboardingIntent == .both)
    }

    @Test("welcome flow: 防盜 skips the slap test (re-run with only Anti-Theft on, and a first run picking 防盜)")
    func antiTheftSkipsSlapTest() {
        let m = streamingModel { m in
            m.update { s in
                s.general.onboardingCompletedVersion = 1
                s.slap.enabled = false
                s.antiTheft.enabled = true
            }
            m.onboardingStep = .intent
        }
        let h = onboarding(m)
        #expect(h.press("下一步"))
        #expect(m.onboardingStep == .done, "went to \(m.onboardingStep)")
        #expect(!m.slapTest.running)
        #expect(!m.settings.slap.enabled && m.settings.antiTheft.enabled)
        expectText(h, [OnboardingView.doneSummary(intent: .antiTheft, slapTestPassed: false)], "done (防盜)")

        let first = firstRunModel { $0.onboardingStep = .intent }
        let f = onboarding(first)
        #expect(!f.allText().contains("鎖定螢幕（⌃⌘Q）"), "first run pre-selects 拍打")
        #expect(f.press("防盜"))
        #expect(f.press("下一步"))
        #expect(first.onboardingStep == .done)
        #expect(!first.settings.slap.enabled && first.settings.antiTheft.enabled)
    }

    @Test("welcome flow: the content-warning line shows only when a pack has a warning")
    func contentWarningLine() {
        let m = firstRunModel { m in
            var loud = Fixture.customSummary
            loud.contentWarning = "很大聲的尖叫"
            m.packs.append(loud)
        }
        let h = onboarding(m)
        #expect(h.press("下一步"))
        expectText(h, ["有些音效包附有內容提醒，第一次選用時會先問你。"], "reminder (with a warned pack)")
    }

    @Test("anti-theft hint: when it starts, how it stops, and only the side effects that are on")
    func antiTheftHint() {
        #expect(OnboardingView.antiTheftHint(armingDelay: 10)
                == "鎖定螢幕（⌃⌘Q）10 秒後開始警戒：有人移動或打開電腦就響警笛，用 Touch ID 或密碼解鎖就停止。注意：警戒時你自己移動電腦也會響；鎖定畫面會換成警報圖，警報時會調大系統音量，這些都可以在「設定 › 防盜」關掉。")
        #expect(OnboardingView.antiTheftHint(armingDelay: 0).hasPrefix("鎖定螢幕（⌃⌘Q）立刻開始警戒："))
        #expect(OnboardingView.antiTheftHint(armingDelay: 10, wallpaper: false).hasSuffix("；警報時會調大系統音量，可以在「設定 › 防盜」關掉。"))
        #expect(OnboardingView.antiTheftHint(armingDelay: 10, wallpaper: false, raiseVolume: false).hasSuffix("注意：警戒時你自己移動電腦也會響。"))
        #expect(OnboardingView.antiTheftHint(armingDelay: 10, armOnLock: false).hasPrefix("按選單列 ✋ 裡的「立即開始警戒」就開始警戒"))
        #expect(!OnboardingView.antiTheftHint(armingDelay: 10).contains("武裝"))
    }

    // MARK: All settings tabs (needs WP2 + WP3)

    @Test("all 10 settings tabs, default state, show no forbidden words (passes after merge)")
    func allTabsScanAfterMerge() {
        let m = streamingModel()
        let rec = MenuUXActions(model: m)
        var report: [String] = []
        for tab in SettingsTab.allCases {
            SettingsNavigation.shared.tab = tab
            let h = RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()).environment(\.slapperActions, rec.actions),
                                  size: CGSize(width: SettingsRootView.width, height: 1200))
            h.snapshot("ux-tab-\(tab.rawValue)")
            let bad = ForbiddenWords.violations(in: h.allText())
            if !bad.isEmpty { report.append("\(tab.title): \(bad)") }
        }
        SettingsNavigation.shared.tab = .general
        #expect(report.isEmpty, "\(report.joined(separator: "\n"))")
        #expect(rec.calls.isEmpty)
    }
}
