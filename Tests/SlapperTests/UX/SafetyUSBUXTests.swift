// SafetyUSBUXTests.swift — (UX pass, WP3) the 防盜 and USB tabs as a normal person meets them: the first switch has
// the menu row's name; with the main switch off only that switch and one line show (防盜 adds what turning it on does);
// every switch on these tabs changes exactly its own field (the four new ones included); the no-trigger warning; the
// triggers locked while protecting; the alarm wallpaper thumbnail is the real picture (alarmPreviewPNG) with the
// exact title; and no jargon or internal name on screen. Rendered offscreen (RenderHarness, never ordered front),
// actions go to a recorder: nothing prompts, plays or changes the Mac. PNGs go to $BUI_SNAPSHOT_DIR when set.
import AppKit
import Foundation
import ImageIO
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware
import SlapSecurity

@Suite("SafetyUSBUX: 防盜 and USB tabs", .serialized)
@MainActor
struct SafetyUSBUXTests {
    static let width = SettingsRootView.width

    // MARK: Rendering

    private func antiTheft(_ m: SlapperModel, _ rec: ActionRecorder, advanced: Bool = false, dark: Bool = false,
                           height: CGFloat = 3000) -> RenderHarness {
        RenderHarness(AntiTheftSettingsTab(model: m, advancedExpanded: advanced, iCloudCheck: { true })
                        .frame(width: Self.width).environment(\.slapperActions, rec.actions),
                      size: CGSize(width: Self.width, height: height), dark: dark)
    }

    private func usb(_ m: SlapperModel, advanced: Bool = false, dark: Bool = false, height: CGFloat = 2200) -> RenderHarness {
        RenderHarness(USBSettingsTab(model: m, advancedExpanded: advanced).frame(width: Self.width),
                      size: CGSize(width: Self.width, height: height), dark: dark)
    }

    /// The first switch of a tab and its name: grouped forms render a Toggle as its label text followed by an
    /// unlabeled AXCheckBox (or a labeled one).
    private func firstToggleName(_ h: RenderHarness) -> String? {
        var lastText: String?
        for n in h.nodes() {
            if n.role == "AXCheckBox" { return n.label.isEmpty ? lastText : n.label }
            if n.role == "AXStaticText", !n.text.isEmpty { lastText = n.value.isEmpty ? n.label : n.value }
        }
        return nil
    }

    private func count(_ h: RenderHarness, role: String) -> Int { h.nodes().filter { $0.role == role }.count }

    private func expectText(_ h: RenderHarness, _ strings: [String], _ what: String,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        let text = h.allText()
        for s in strings { #expect(text.contains(s), "\(what) lacks \(s)", sourceLocation: sourceLocation) }
    }

    // MARK: Forbidden words

    static let forbidden = ["M1", "jerk", "STA/LTA", "CUSUM", "MAD", "峰度", "SLAPPER_", "µs", "Hz", "SleepDisabled", "pmset",
                            "守護行程", "武裝", "已校正", "舊版", "Anti-Theft", "Selfie of Shame", "Vehicle Motion Cues",
                            "Lid Effects", "Lid Creak", "USB Moaner", "Combo", "依力道分級", "依力道排序", "開合",
                            "加入開合吱嘎聲", "開機自動啟動", "桌面與螢幕保護程式", "蝴蝶降落", "全力一擊"]

    /// Forbidden words in `text`, plus a number followed by g ("0.25 g").
    static func violations(_ text: String) -> [String] {
        var found = forbidden.filter { text.contains($0) }
        if let r = text.range(of: #"[0-9][0-9.]*\s*g\b"#, options: .regularExpression) { found.append(String(text[r])) }
        return found
    }

    /// Every state of the two tabs worth reading, as builders: (name, render → harness and the text owned by the
    /// other packages to leave out when checking this package alone). Built one at a time with a pause between, so
    /// this suite never holds the main queue for long (other suites' render timers share it).
    private func states() -> [(String, () -> (RenderHarness, [String]))] {
        var out: [(String, () -> (RenderHarness, [String]))] = []
        out.append(("防盜 off", {
            let m = Fixture.model()
            return (self.antiTheft(m, ActionRecorder(model: m)), [])
        }))
        for phase in AntiTheftPhase.allCases {
            out.append(("防盜 \(phase.rawValue) + 進階", {
                let m = Fixture.model { m in
                    m.update { $0.antiTheft.enabled = true; $0.antiTheft.selfieEnabled = true; $0.antiTheft.copySelfiesToICloud = true }
                    m.live.antiTheft = phase
                    m.live.alarmLevel = phase == .alarming ? 2 : 0
                    m.permissions.camera = .granted
                    m.permissions.keepAwakeNeedsRepair = phase == .idle
                }
                // L10n.antiTheftStatus belongs to WP1 (its wording changes there).
                let status = L10n.antiTheftStatus(phase: phase, level: m.live.alarmLevel, settings: m.settings.antiTheft)
                return (self.antiTheft(m, ActionRecorder(model: m), advanced: true), [status])
            }))
        }
        out.append(("防盜 voice siren, keep-awake on, no lid sensor", {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true; $0.antiTheft.siren = .voicePack; $0.antiTheft.keepAwakeLidClosed = true }
                m.permissions.keepAwakeActive = true
                m.live.lid = .unavailable
            }
            return (self.antiTheft(m, ActionRecorder(model: m), advanced: true), [L10n.siren(.voicePack)])
        }))
        out.append(("防盜 muted, siren test confirm", {
            let m = Fixture.model(muted: true) { $0.update { $0.antiTheft.enabled = true } }
            let h = self.antiTheft(m, ActionRecorder(model: m))
            h.press("測試警笛…")
            return (h, [])
        }))
        out.append(("USB off", { (self.usb(Fixture.model()), []) }))
        out.append(("USB on + 進階", {
            let m = Fixture.model { $0.update { $0.usb.enabled = true } }
            return (self.usb(m, advanced: true), [])
        }))
        out.append(("USB chosen pack, rules, recent devices + 進階", {
            var rule = USBDeviceRule()
            rule.name = "我的隨身碟"
            rule.match.serial = Fixture.stick.serial
            rule.attach = .pack(id: "whiny", key: "slap.punch")
            rule.detach = .none
            let m = Fixture.model { m in
                m.update { s in
                    s.usb.enabled = true; s.usb.rules = [rule]; s.usb.followSlapPack = false; s.usb.packID = "goat"
                    s.usb.playOnDetach = false; s.usb.useVoiceClips = false; s.usb.playForUnlistedDevices = false
                }
                m.recentUSBDevices = [RecentUSBDevice(device: Fixture.stick, edge: .attached, date: Date(), matchedRuleID: rule.id),
                                      RecentUSBDevice(device: Fixture.mouse, edge: .detached, date: Date(), matchedRuleID: nil)]
            }
            return (self.usb(m, advanced: true), [])
        }))
        out.append(("USB learning, both directions off", {
            let m = Fixture.model { m in
                m.update { $0.usb.enabled = true; $0.usb.playOnAttach = false; $0.usb.playOnDetach = false }
                m.learnNextUSBDevice = true
            }
            return (self.usb(m), [])
        }))
        return out
    }

    @Test("forbidden-word scan: every state of 防盜 and USB, except the status line WP1 rewords")
    func forbiddenWords() async {
        for (name, build) in states() {
            let (h, foreign) = build()
            var text = h.allText()
            for f in foreign where !f.isEmpty { text = text.replacingOccurrences(of: f, with: "") }
            #expect(Self.violations(text).isEmpty, "\(name): \(Self.violations(text))\n\(text)")
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    @Test("forbidden-word scan, full text including WP1's status line (after merge)")
    func forbiddenWordsAfterMerge() async {
        for (name, build) in states() {
            let text = build().0.allText()
            #expect(Self.violations(text).isEmpty, "\(name): \(Self.violations(text))")
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    @Test("the scan itself catches what it should")
    func scannerSelfCheck() {
        #expect(Self.violations("觸發門檻 0.25 g") == ["0.25 g"])
        #expect(Self.violations("約 0.071g 或傾斜") == ["0.071g"])
        #expect(Self.violations("已武裝 · USB Moaner").sorted() == ["USB Moaner", "武裝"].sorted())
        #expect(Self.violations("警戒中：有人動電腦就會響。警笛 1：警車警笛（ALARM ACTIVE · 請勿移動）").isEmpty)
        #expect(Self.violations("開闔蓋子時觸發、Google、5° 就觸發").isEmpty)
    }

    // MARK: First switch = the menu row's name; main switch off

    @Test("the first switch of each tab has the menu row's name")
    func firstToggleMatchesMenu() {
        let m = Fixture.model()
        #expect(firstToggleName(antiTheft(m, ActionRecorder(model: m))) == "防盜模式")
        #expect(firstToggleName(usb(m)) == "USB 插拔音效")
        let on = Fixture.model { $0.update { $0.antiTheft.enabled = true; $0.usb.enabled = true } }
        #expect(firstToggleName(antiTheft(on, ActionRecorder(model: on), advanced: true)) == "防盜模式")
        #expect(firstToggleName(usb(on, advanced: true)) == "USB 插拔音效")
    }

    @Test("main switch off: only the switch and its line (防盜 adds what turning it on does); no other control")
    func mainSwitchOff() {
        let m = Fixture.model()
        let rec = ActionRecorder(model: m)
        let at = antiTheft(m, rec, height: 900)
        at.snapshot("wp3-antitheft-off")
        let atText = at.allText()
        #expect(count(at, role: "AXCheckBox") == 1 && count(at, role: "AXButton") == 0 && count(at, role: "AXPopUpButton") == 0
                && count(at, role: "AXSlider") == 0 && count(at, role: "AXDisclosureTriangle") == 0, "\(atText)")
        let atLines = at.nodes().filter { $0.role == "AXStaticText" }.map(\.text).filter { !$0.isEmpty }
        #expect(Set(atLines) == ["防盜模式", AntiTheftSettingsTab.mainCaption,
                                 "打開後的預設：鎖定螢幕 10 秒後開始警戒、鎖定畫面換成警報桌布、警報時調大系統音量。打開後都可以調整。"],
                "\(atLines)")
        let u = usb(m, height: 700)
        u.snapshot("wp3-usb-off")
        #expect(count(u, role: "AXCheckBox") == 1 && count(u, role: "AXButton") == 0 && count(u, role: "AXPopUpButton") == 0
                && count(u, role: "AXSlider") == 0, "\(u.allText())")
        let uLines = u.nodes().filter { $0.role == "AXStaticText" }.map(\.text).filter { !$0.isEmpty }
        #expect(Set(uLines) == ["USB 插拔音效", "插入或拔除 USB 裝置時出聲。只能充電的線、Slapper 打開前就插著的裝置不會響。"], "\(uLines)")
        // Turning it on brings the rest, with 進階 collapsed (exactly one).
        #expect(at.pressToggle("防盜模式") && u.pressToggle("USB 插拔音效"))
        for (h, inside) in [(at, "移動電腦時觸發"), (u, "未列出的裝置也出聲")] {
            #expect(h.allText().components(separatedBy: "進階").count - 1 >= 1)
            #expect(count(h, role: "AXDisclosureTriangle") <= 1)
            #expect(!h.allText().contains(inside), "進階 starts collapsed")
        }
        #expect(rec.calls.isEmpty)
    }

    // MARK: Every switch changes exactly its own field

    private struct SwitchCase {
        var label: String
        var keyPath: WritableKeyPath<SlapperSettings, Bool>
    }

    private func checkSwitches(_ cases: [SwitchCase], build: () -> (SlapperModel, RenderHarness),
                               sourceLocation: SourceLocation = #_sourceLocation) async {
        for c in cases {
            try? await Task.sleep(nanoseconds: 20_000_000)          // let other main-actor work run between renders
            let (m, h) = build()
            let before = m.settings
            #expect(h.pressToggle(c.label), "\(c.label) not found", sourceLocation: sourceLocation)
            var expected = before
            expected[keyPath: c.keyPath].toggle()
            #expect(m.settings == expected, "\(c.label) changed more (or other) than its own field", sourceLocation: sourceLocation)
        }
    }

    @Test("防盜: every switch (the new 開始／解除警戒時播提示音 and 移動電腦時觸發 included) changes exactly its own field")
    func antiTheftSwitches() async {
        let cases = [
            SwitchCase(label: "鎖定螢幕時自動開始警戒", keyPath: \.antiTheft.armOnLock),
            SwitchCase(label: "警報時調大系統音量", keyPath: \.antiTheft.overrideSystemVolume),
            SwitchCase(label: "開始／解除警戒時播提示音", keyPath: \.antiTheft.playArmCues),
            SwitchCase(label: "警戒時換成警報桌布", keyPath: \.antiTheft.swapWallpaper),
            SwitchCase(label: "同時複製到 iCloud 雲碟", keyPath: \.antiTheft.copySelfiesToICloud),
            SwitchCase(label: "移動電腦時觸發", keyPath: \.antiTheft.motionTriggers),
            SwitchCase(label: "開闔蓋子時觸發", keyPath: \.antiTheft.lidTriggers),
            SwitchCase(label: "拔掉充電器時觸發", keyPath: \.antiTheft.powerUnplugTriggers),
            SwitchCase(label: "插拔 USB 裝置時觸發", keyPath: \.antiTheft.usbTriggers),
            SwitchCase(label: "越碰越大聲", keyPath: \.antiTheft.escalateOnTouch),
        ]
        await checkSwitches(cases) {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true; $0.antiTheft.selfieEnabled = true }
                m.permissions.camera = .granted
            }
            return (m, antiTheft(m, ActionRecorder(model: m), advanced: true))
        }
        // The main switch (off → on), and 入侵者自拍 with the mode on (camera granted: no prompt).
        await checkSwitches([SwitchCase(label: "防盜模式", keyPath: \.antiTheft.enabled)]) {
            let m = Fixture.model()
            return (m, antiTheft(m, ActionRecorder(model: m)))
        }
        await checkSwitches([SwitchCase(label: "入侵者自拍", keyPath: \.antiTheft.selfieEnabled)]) {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true }
                m.permissions.camera = .granted
            }
            return (m, antiTheft(m, ActionRecorder(model: m)))
        }
        // 闔上蓋子時也不睡眠（實驗性）: warning first, then only that field (through the actions).
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let rec = ActionRecorder(model: m)
        let h = antiTheft(m, rec, advanced: true)
        let before = m.settings
        #expect(h.pressToggle("闔上蓋子時也不睡眠（實驗性）"))
        #expect(m.settings == before && rec.calls.isEmpty, "the warning comes first")
        #expect(h.press("我了解，打開"))
        var expected = before
        expected.antiTheft.keepAwakeLidClosed = true
        #expect(await spin(h) { rec.calls == ["keepAwake(true)"] && m.settings == expected })
    }

    @Test("USB: every switch (the new 插入時出聲 and 拔除時出聲 included) changes exactly its own field")
    func usbSwitches() async {
        let cases = [
            SwitchCase(label: "插入時出聲", keyPath: \.usb.playOnAttach),
            SwitchCase(label: "拔除時出聲", keyPath: \.usb.playOnDetach),
            SwitchCase(label: "未列出的裝置也出聲", keyPath: \.usb.playForUnlistedDevices),
            SwitchCase(label: "音效包沒有插拔聲時，用它的拍打聲代替", keyPath: \.usb.useVoiceClips),
            SwitchCase(label: "USB 插拔音效", keyPath: \.usb.enabled),
        ]
        await checkSwitches(cases) {
            let m = Fixture.model { $0.update { $0.usb.enabled = true } }
            return (m, usb(m, advanced: true))
        }
        // The new switches' captions and side effects: 不出聲 in the one caption, the preview button off, a hint when both are off.
        let m = Fixture.model { $0.update { $0.usb.enabled = true } }
        let h = usb(m)
        #expect(h.pressToggle("拔除時出聲"))
        expectText(h, ["拔除時：不出聲。"], "detach off")
        #expect(h.isEnabled("拔除") == false && h.isEnabled("插入") == true)
        #expect(h.pressToggle("插入時出聲"))
        expectText(h, ["插入時：不出聲。", "插入和拔除都不出聲。要聽到聲音，請至少打開一個。"], "both off")
        // The rule editor says so too (the switches apply to rules).
        #expect(USBRuleEditor.directionNote(m.settings.usb) == "「插入時出聲」和「拔除時出聲」都已關閉，所以這條規則不會出聲。")
        #expect(USBRuleEditor.directionNote(USBModeSettings()) == nil)
    }

    // MARK: Warnings and locks

    @Test("all triggers off: an orange warning in the first section, whatever is expanded")
    func noTriggersWarning() {
        let m = Fixture.model { m in
            m.update { s in
                s.antiTheft.enabled = true; s.antiTheft.motionTriggers = false; s.antiTheft.lidTriggers = false
                s.antiTheft.powerUnplugTriggers = false; s.antiTheft.usbTriggers = false
            }
        }
        let h = antiTheft(m, ActionRecorder(model: m))
        expectText(h, ["目前所有觸發方式都關閉，警戒時不會響。請到「進階 › 觸發方式」打開至少一個。"], "warning")
        h.snapshot("wp3-antitheft-no-triggers")
        m.update { $0.antiTheft.motionTriggers = true }
        h.settle()
        #expect(!h.allText().contains("目前所有觸發方式都關閉"))
        // The mode off: no warning (only the switch and its lines show).
        m.update { $0.antiTheft.enabled = false; $0.antiTheft.motionTriggers = false }
        h.settle()
        #expect(!h.allText().contains("目前所有觸發方式都關閉"))
    }

    @Test("while arming, armed or alarming the triggers cannot change; idle they can")
    func triggersLockedWhileProtecting() {
        for phase in AntiTheftPhase.allCases where phase != .disabled {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true }
                m.live.antiTheft = phase
            }
            let h = antiTheft(m, ActionRecorder(model: m), advanced: true)
            let locked = phase != .idle
            #expect(h.allText().contains("警戒中不能修改，請先解除警戒。") == locked, "\(phase)")
            let before = m.settings
            #expect(h.pressToggle("移動電腦時觸發") == !locked, "\(phase)")
            #expect((m.settings == before) == locked, "\(phase)")
        }
    }

    // MARK: Wallpaper thumbnail

    @Test("the default thumbnail is WallpaperSwapper.alarmPreviewPNG decoded (not blank); the title is exact")
    func wallpaperThumbnail() throws {
        let data = try WallpaperSwapper.alarmPreviewPNG(width: 320, height: 200)
        let decoded = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let cached = try #require(ThumbnailCache.shared.alarmPreview())
        #expect(cached.width == decoded.width && cached.height == decoded.height)
        #expect(Self.rgba(cached) == Self.rgba(decoded), "the cache holds alarmPreviewPNG's pixels")
        let px = Self.rgba(decoded)
        let distinct = Set(stride(from: 0, to: px.count, by: 4 * 97).map { Int(px[$0]) << 16 | Int(px[$0 + 1]) << 8 | Int(px[$0 + 2]) })
        #expect(distinct.count > 20, "a real picture, not a flat fill (\(distinct.count) colours)")
        // The thumbnail view shows that image.
        let thumb = Pixels(WallpaperThumbnail(choice: .generated), size: CGSize(width: 160, height: 100), scale: 2)!
        let reference = Pixels(Image(decoded, scale: 2, label: Text(verbatim: "")).resizable(), size: CGSize(width: 160, height: 100), scale: 2)!
        #expect(thumb.difference(reference, rows: 0.05, 0.95) < 0.03, "\(thumb.difference(reference, rows: 0.05, 0.95))")
        #expect(AntiTheftSettingsTab.wallpaperTitle(.generated) == "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）")
        let m = Fixture.model { $0.update { $0.antiTheft.enabled = true } }
        let h = antiTheft(m, ActionRecorder(model: m))
        let titles = h.nodes().map(\.text).filter { $0.hasPrefix("預設：") }
        #expect(titles == ["預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）"], "\(titles)")
    }

    static func rgba(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        data.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return data
    }

    // MARK: Snapshots for review

    @Test("snapshots: 防盜 off / 待命中 / 警戒中 / 警報中 / 進階, USB off / on / 進階 (light and dark)")
    func snapshots() async {
        let rec = { (m: SlapperModel) in ActionRecorder(model: m) }
        for (name, phase) in [("idle", AntiTheftPhase.idle), ("armed", .armed), ("alarming", .alarming)] {
            let m = Fixture.model { m in
                m.update { $0.antiTheft.enabled = true }
                m.live.antiTheft = phase
                m.live.alarmLevel = phase == .alarming ? 3 : 0
            }
            #expect(antiTheft(m, rec(m), height: 1700).snapshot("wp3-antitheft-\(name)").nonBlankFraction > 0.01)
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        let adv = Fixture.model { m in
            m.update { $0.antiTheft.enabled = true; $0.antiTheft.selfieEnabled = true }
            m.live.antiTheft = .idle
        }
        #expect(antiTheft(adv, rec(adv), advanced: true, height: 2900).snapshot("wp3-antitheft-advanced").nonBlankFraction > 0.01)
        #expect(antiTheft(adv, rec(adv), advanced: true, dark: true, height: 2900).snapshot("wp3-antitheft-advanced-dark").nonBlankFraction > 0.01)
        let on = Fixture.model { m in
            m.update { $0.usb.enabled = true }
            m.recentUSBDevices = [RecentUSBDevice(device: Fixture.stick, edge: .attached, date: Date(), matchedRuleID: nil)]
        }
        #expect(usb(on, height: 1000).snapshot("wp3-usb-on").nonBlankFraction > 0.01)
        #expect(usb(on, advanced: true, height: 1500).snapshot("wp3-usb-advanced").nonBlankFraction > 0.01)
        #expect(usb(on, advanced: true, dark: true, height: 1500).snapshot("wp3-usb-advanced-dark").nonBlankFraction > 0.01)
    }
}
