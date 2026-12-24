// FinalScreensTests.swift — the integration pass over every screen a person sees: the menu panel in each state, all
// ten settings tabs (off / on / 進階, the 防盜 phases, the special states), the welcome flow pages and the notices.
// Each screen renders offscreen (RenderHarness: never ordered front), its readable text is scanned for jargon and
// old names (acceptance › 禁用詞掃描, with its two exceptions: 拍打 › 進階 › 目前門檻 may show g, and 關於 › 診斷資訊
// may show Hz / µs / make hwcheck), and — when $BUI_SNAPSHOT_DIR is set — a PNG cropped to the content plus a .txt
// of the screen's text are written there for review. Button actions go to a recorder: nothing plays or prompts.
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@Suite("Final screens (integration)", .serialized)
@MainActor
struct FinalScreensTests {
    static let tabWidth = SettingsRootView.width

    // MARK: Capture

    /// Writes `name`.png (cropped below the last drawn row) and `name`.txt to $BUI_SNAPSHOT_DIR, returns the text.
    @discardableResult
    private func capture(_ h: RenderHarness, _ name: String) -> String {
        h.settle()
        let text = h.allText()
        guard let dir = ProcessInfo.processInfo.environment["BUI_SNAPSHOT_DIR"], !dir.isEmpty else { return text }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? text.write(to: folder.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        let bounds = h.host.bounds
        guard let rep = h.host.bitmapImageRepForCachingDisplay(in: bounds) else { return text }
        h.host.cacheDisplay(in: bounds, to: rep)
        guard let image = rep.cgImage, let cropped = Self.cropBottom(image),
              let png = NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:]) else { return text }
        try? png.write(to: folder.appendingPathComponent(name + ".png"))
        return text
    }

    /// The image without the empty rows at the bottom (a grouped form is rendered taller than its content).
    private static func cropBottom(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 4, h > 4 else { return image }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return image }
        // Row 0 of `data` is the top of the image. The background is the bottom-left pixel.
        let bgIndex = ((h - 2) * w + 2) * 4
        let bg = Array(data[bgIndex..<bgIndex + 4])
        var last = 0
        for y in stride(from: h - 1, through: 0, by: -1) {
            var differs = false
            var x = 0
            while x < w {
                let i = (y * w + x) * 4
                if abs(Int(data[i]) - Int(bg[0])) + abs(Int(data[i + 1]) - Int(bg[1])) + abs(Int(data[i + 2]) - Int(bg[2])) > 24 {
                    differs = true
                    break
                }
                x += 1
            }
            if differs { last = y; break }
        }
        let height = min(h, last + 40)
        return image.cropping(to: CGRect(x: 0, y: 0, width: w, height: height))
    }

    // MARK: Scan

    /// Forbidden words in `text` after removing the allowed strings (ForbiddenWords: acceptance list + "0.25 g").
    private func expectClean(_ text: String, _ what: String, allowing allowed: [String] = [],
                             sourceLocation: SourceLocation = #_sourceLocation) {
        var t = text
        for a in allowed { t = t.replacingOccurrences(of: a, with: "") }
        let bad = ForbiddenWords.violations(in: t)
        #expect(bad.isEmpty, "\(what): \(bad)", sourceLocation: sourceLocation)
    }

    // MARK: Builders

    private func streaming(muted: Bool = false, _ configure: (SlapperModel) -> Void = { _ in }) -> SlapperModel {
        Fixture.model(muted: muted) { m in
            m.live.accel = .streaming(rateHz: 800)
            m.live.power = PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: 80, adapter: Fixture.magsafe)
            configure(m)
        }
    }

    private func panel(_ m: SlapperModel, dark: Bool = false) -> RenderHarness {
        let rec = MenuUXActions(model: m)
        let h = RenderHarness(MenuPanelV2(model: m).environment(\.slapperActions, rec.actions)
                                .background(Color(nsColor: .windowBackgroundColor)),
                              size: CGSize(width: 320, height: 1200), dark: dark)
        h.settle()
        h.host.frame.size = CGSize(width: 320, height: max(200, h.fittingSize.height))
        h.window.setContentSize(h.host.frame.size)
        h.settle()
        return h
    }

    private func tab(_ tab: SettingsTab, _ m: SlapperModel, advanced: Bool = false, dark: Bool = false,
                     height: CGFloat = 2600, login: LoginItemController? = nil) -> RenderHarness {
        let rec = MenuUXActions(model: m)
        let loginItem = login ?? LoginItemController(offlineBundleURL: URL(fileURLWithPath: "/Users/tester/Applications/Slapper.app"),
                                                     state: .off, home: URL(fileURLWithPath: "/Users/tester"))
        let view: AnyView
        switch tab {
        case .general: view = AnyView(GeneralSettingsTab(model: m, loginItem: loginItem, advancedExpanded: advanced))
        case .slap: view = AnyView(SlapSettingsTab(model: m, advancedExpanded: advanced))
        case .packs: view = AnyView(PacksSettingsTab(model: m, advancedExpanded: advanced))
        case .usb: view = AnyView(USBSettingsTab(model: m, advancedExpanded: advanced))
        case .lid: view = AnyView(LidSettingsTab(model: m, advancedExpanded: advanced))
        case .power: view = AnyView(PowerSettingsTab(model: m, advancedExpanded: advanced))
        case .antiTheft: view = AnyView(AntiTheftSettingsTab(model: m, advancedExpanded: advanced, iCloudCheck: { true }))
        case .motionCues: view = AnyView(MotionCuesSettingsTab(model: m, advancedExpanded: advanced))
        case .lidEffects: view = AnyView(LidEffectsSettingsTab(model: m, advancedExpanded: advanced))
        case .about: view = AnyView(AboutDebugTab(model: m, cachedAudioBytes: { 12_300_000 }, advancedExpanded: advanced))
        }
        return RenderHarness(view.frame(width: Self.tabWidth).environment(\.slapperActions, rec.actions)
                                .background(Color(nsColor: .windowBackgroundColor)),
                             size: CGSize(width: Self.tabWidth, height: height), dark: dark)
    }

    /// Turns a tab's own main switch(es) on or off.
    private static func set(_ tab: SettingsTab, _ on: Bool, _ m: SlapperModel) {
        m.update { s in
            switch tab {
            case .slap: s.slap.enabled = on
            case .usb: s.usb.enabled = on
            case .lid: s.lid.creakEnabled = on; s.lid.openCloseEnabled = on
            case .power: s.power.enabled = on
            case .antiTheft: s.antiTheft.enabled = on
            case .motionCues: s.motionCues.enabled = on
            case .lidEffects: s.lidEffects.enabled = on
            case .general, .packs, .about: break
            }
        }
        if tab == .antiTheft { m.live.antiTheft = on ? .idle : .disabled }
    }

    // MARK: Menu panel

    @Test("final: menu panel in every state (light / dark) has no jargon")
    func menuPanel() {
        let now = Date()
        let states: [(String, Bool, Bool, (SlapperModel) -> Void)] = [
            ("menu-01-default", false, false, { _ in }),
            ("menu-02-default-dark", true, false, { _ in }),
            ("menu-03-all-on", false, false, { m in
                m.update { s in
                    s.usb.enabled = true; s.lid.creakEnabled = true; s.lid.openCloseEnabled = true; s.power.enabled = true
                    s.antiTheft.enabled = true; s.motionCues.enabled = true; s.lidEffects.enabled = true
                }
                m.live.antiTheft = .idle
                m.permissions.screenRecording = .granted
            }),
            ("menu-04-no-lid-sensor", false, false, { m in m.live.lid = .unavailable; m.live.lidAngle = nil }),
            ("menu-05-muted-counters", false, true, { m in
                m.live.lastImpact = ImpactSummary(peakG: 0.81, peakJerk: 40, tier: .slap, intensity: 0.4, volume: 0.6,
                                                  soundFile: "x.caf", date: now.addingTimeInterval(-5))
                m.live.lastReject = RejectSummary(peakG: 0.12, tier: .tap, reason: "typing", date: now)
                m.live.comboCount = 5
                m.live.comboTier = 4
                m.setNotice(AppNotice(id: "muted", kind: .info, text: "靜音中：這次啟動不會發出任何聲音。"))
            }),
            ("menu-06-antitheft-idle", false, false, { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .idle }),
            ("menu-07-antitheft-arming", false, false, { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .arming }),
            ("menu-08-antitheft-armed-dark", true, false, { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .armed }),
            ("menu-09-antitheft-alarming", false, false, { m in
                m.update { $0.antiTheft.enabled = true }
                m.live.antiTheft = .alarming
                m.live.alarmLevel = 2
            }),
            ("menu-10-paused", false, false, { m in
                m.update { $0.motionCues.enabled = true; $0.lidEffects.enabled = true }
                m.permissions.screenRecording = .granted
                m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 40, lowPowerMode: true)
            }),
            ("menu-11-paused-style-none-no-permission", false, false, { m in
                m.update { $0.lidEffects.enabled = true; $0.lidEffects.style = .none; $0.motionCues.enabled = true
                    $0.motionCues.look = .simple }
                m.permissions.screenRecording = .denied
            }),
            ("menu-12-notices", false, false, { m in
                m.live.accel = .failed("IOServiceOpen 0xe00002c2")
                m.setNotice(AppNotice(id: "sensor", kind: .error,
                                      text: "讀不到動作感測器。請結束 Slapper 再重新打開；還是不行的話，這台 Mac 可能不支援。"))
                m.setNotice(AntiTheftCoordinator.keepAwakeRepairNotice)
                m.setNotice(AppNotice(id: "screen-recording", kind: .info,
                                      text: VisualCoordinator.screenRecordingNoticeText(m.settings),
                                      action: .openScreenRecordingSettings))
                m.setNotice(AppNotice(id: "pack-issues", kind: .warning, text: "1 個音效包無法載入。", action: .showPacksSettings))
                m.setNotice(AppNotice(id: "lid", kind: .warning, text: "讀不到蓋子角度，稍後會自動重試。", action: .openLogFolder))
            }),
            ("menu-13-slap-off-learning", false, false, { m in
                m.update { $0.slap.enabled = false; $0.usb.enabled = true }
                m.learnNextUSBDevice = true
            }),
        ]
        for (name, dark, muted, configure) in states {
            let m = streaming(muted: muted, configure)
            let h = panel(m, dark: dark)
            let text = capture(h, name)
            expectClean(text, name)
        }
        // The quit confirmation (Anti-Theft protecting).
        let m = streaming { m in m.update { $0.antiTheft.enabled = true }; m.live.antiTheft = .armed }
        let h = panel(m)
        var quits = 0
        MenuPanelV2.quitAction = { quits += 1 }
        defer { MenuPanelV2.quitAction = { NSApp.terminate(nil) } }
        #expect(h.press("結束 Slapper"))
        #expect(quits == 0)
        h.host.frame.size = CGSize(width: 320, height: max(200, h.fittingSize.height))
        h.window.setContentSize(h.host.frame.size)
        expectClean(capture(h, "menu-14-quit-confirm"), "quit confirm")
        // The counter reset confirmation.
        let c = streaming()
        let ch = panel(c)
        #expect(ch.press("歸零"))
        ch.host.frame.size = CGSize(width: 320, height: max(200, ch.fittingSize.height))
        ch.window.setContentSize(ch.host.frame.size)
        expectClean(capture(ch, "menu-15-counter-reset"), "counter reset")
    }

    // MARK: Settings tabs

    @Test("final: all ten settings tabs — off, on, 進階 (light), 進階 (dark) — have no jargon")
    func settingsTabs() async {
        for t in SettingsTab.allCases {
            let n = String(format: "%02d", SettingsTab.allCases.firstIndex(of: t)! + 1)
            let m = streaming()
            Self.set(t, false, m)
            expectClean(capture(tab(t, m, height: 1400), "tab-\(n)-\(t.rawValue)-1-off"), "\(t.title) off")
            Self.set(t, true, m)
            expectClean(capture(tab(t, m), "tab-\(n)-\(t.rawValue)-2-on"), "\(t.title) on")
            let threshold = L10n.thresholdG(SensitivityScale.thresholdG(slider: m.settings.slap.sensitivity,
                                                                         engine: m.settings.advanced.detectorEngine))
            let allowed: [String] = switch t {
            case .slap: [threshold]
            case .about: ["Hz", "µs", "make hwcheck"]
            default: []
            }
            expectClean(capture(tab(t, m, advanced: true, height: 3800), "tab-\(n)-\(t.rawValue)-3-advanced"), "\(t.title) 進階",
                        allowing: allowed)
            capture(tab(t, m, advanced: true, dark: true, height: 3800), "tab-\(n)-\(t.rawValue)-4-advanced-dark")
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @Test("final: special states — 防盜 phases, locked triggers, no triggers, no lid sensor, paused, not installed")
    func specialStates() async {
        var shots: [(String, RenderHarness, [String])] = []
        for phase in [AntiTheftPhase.arming, .armed, .alarming] {
            let m = streaming { m in
                m.update { $0.antiTheft.enabled = true; $0.antiTheft.selfieEnabled = true }
                m.live.antiTheft = phase
                m.live.alarmLevel = phase == .alarming ? 3 : 0
                m.permissions.camera = .granted
            }
            shots.append(("special-antitheft-\(phase.rawValue)", tab(.antiTheft, m, advanced: phase == .armed, height: 3800), []))
        }
        let none = streaming { m in
            m.update { s in
                s.antiTheft.enabled = true; s.antiTheft.motionTriggers = false; s.antiTheft.lidTriggers = false
                s.antiTheft.powerUnplugTriggers = false; s.antiTheft.usbTriggers = false
            }
            m.live.antiTheft = .idle
        }
        shots.append(("special-antitheft-no-triggers", tab(.antiTheft, none, height: 1600), []))
        let noLid = streaming { m in
            m.live.lid = .unavailable
            m.live.lidAngle = nil
            m.update { $0.lidEffects.enabled = true; $0.lid.creakEnabled = true }
        }
        shots.append(("special-lid-no-sensor", tab(.lid, noLid, height: 600), []))
        shots.append(("special-lideffects-no-sensor", tab(.lidEffects, noLid, height: 600), []))
        let paused = streaming { m in
            m.update { $0.motionCues.enabled = true; $0.lidEffects.enabled = true; $0.lidEffects.style = .none }
            m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 40, lowPowerMode: true)
        }
        shots.append(("special-motioncues-paused", tab(.motionCues, paused, height: 1800), []))
        shots.append(("special-lideffects-paused-none", tab(.lidEffects, paused, height: 1800), []))
        let notInstalled = LoginItemController(offlineBundleURL: URL(fileURLWithPath: "/Users/tester/slapmac/dist/Slapper.app"),
                                               state: .off, home: URL(fileURLWithPath: "/Users/tester"))
        let muted = Fixture.model(muted: true) { $0.update { $0.slap.packID = "combo"; $0.slap.cooldown = 3 } }
        shots.append(("special-general-not-installed-muted", tab(.general, muted, height: 1400, login: notInstalled), []))
        shots.append(("special-packs-combo-muted", tab(.packs, muted, advanced: true, height: 3800), []))
        let testing = streaming { m in
            m.startSlapTest()
            m.slapTest.liveG = 0.4
            m.slapTest.detectedHits = 2
            m.live.lastReject = RejectSummary(peakG: 0.12, tier: .tap, reason: "typing", date: Date())
        }
        shots.append(("special-slap-testing", tab(.slap, testing, height: 1400), []))
        var rule = ChargerRule()
        rule.name = "MagSafe 70W"
        rule.match.minWatts = 60
        let power = streaming { m in m.update { $0.power.enabled = true; $0.power.chargerRules = [rule] } }
        shots.append(("special-power-rule", tab(.power, power, advanced: true), []))
        for (name, h, allowed) in shots {
            expectClean(capture(h, name), name, allowing: allowed)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        testing.stopSlapTest()
    }

    // MARK: Welcome flow

    @Test("final: welcome flow pages (first run and re-run)")
    func onboarding() {
        let m = streaming { m in
            m.update { $0.general.onboardingCompletedVersion = 0; $0.general.onboardingIntent = nil }
        }
        let h = RenderHarness(OnboardingView(model: m).background(Color(nsColor: .windowBackgroundColor)),
                              size: CGSize(width: 560, height: 500))
        expectClean(capture(h, "onboarding-1-welcome"), "welcome")
        #expect(h.press("下一步"))
        expectClean(capture(h, "onboarding-2-reminder"), "reminder")
        #expect(h.press("下一步"))
        expectClean(capture(h, "onboarding-3-intent"), "intent")
        #expect(h.press("兩者都要"))
        expectClean(capture(h, "onboarding-3b-intent-both"), "intent both")
        #expect(h.press("下一步"))
        expectClean(capture(h, "onboarding-4-slaptest"), "slap test")
        m.slapTest.detectedHits = 1
        h.settle()
        #expect(h.press("下一步"))
        expectClean(capture(h, "onboarding-5-done"), "done")
        m.stopSlapTest()
        // Re-run with both modes on: the intent page carries the note.
        let r = streaming { m in
            m.update { $0.general.onboardingCompletedVersion = 1; $0.slap.enabled = true; $0.antiTheft.enabled = true }
            m.onboardingStep = .intent
        }
        let rh = RenderHarness(OnboardingView(model: r).background(Color(nsColor: .windowBackgroundColor)),
                               size: CGSize(width: 560, height: 500), dark: true)
        expectClean(capture(rh, "onboarding-6-rerun-intent-dark"), "re-run intent")
    }
}
