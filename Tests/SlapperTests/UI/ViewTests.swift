// ViewTests.swift — (B-ui) Every Phase B screen renders offscreen with the expected content, and
// buttons / switches call the right SlapperModel actions (pressed through the accessibility tree). Sheets, alerts
// and confirmation dialogs are never opened here (they could surface a real window): editors are rendered directly.
// Tests named "(after merge)" check screens or labels other work packages own (menu panel and L10n: WP1; USB tab:
// WP3) against the agreed final wording, so they pass once those packages are merged.
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@Suite("B-ui views", .serialized)
@MainActor
struct ViewTests {
    private func settings(_ m: SlapperModel, tab: SettingsTab, height: CGFloat = 1400, dark: Bool = false) -> RenderHarness {
        SettingsNavigation.shared.tab = tab
        return RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()), size: CGSize(width: SettingsRootView.width, height: height),
                             dark: dark)
    }

    private func expectText(_ h: RenderHarness, _ strings: [String], _ what: String) {
        let text = h.allText()
        for s in strings { #expect(text.contains(s), "\(what) lacks \(s)") }
    }

    // MARK: Menu panel

    @Test("menu panel: Phase B mode rows and switches (after merge)")
    func menuPanel() {
        let m = Fixture.model()
        let h = RenderHarness(MenuPanelV2(model: m), size: CGSize(width: 320, height: 900))
        let size = h.fittingSize
        #expect(size.height > 380 && size.height < 900, "fitting height \(size.height)")
        h.host.frame.size = CGSize(width: 320, height: size.height)
        let shot = h.snapshot("menu-panel")
        #expect(shot.nonBlankFraction > 0.01)
        expectText(h, ["拍打模式", "USB 插拔音效", "插入、拔除 USB 裝置時出聲", "蓋子吱嘎聲", "開蓋／闔蓋音效",
                       "打開、闔上蓋子時各響一聲 · 目前 104°", "充電器音效", "接上、拔掉充電器時出聲"], "menu panel")
        #expect(h.press("USB 插拔音效"))
        #expect(m.settings.usb.enabled)
        #expect(h.press("蓋子吱嘎聲"))
        #expect(m.settings.lid.creakEnabled)
        #expect(h.press("開蓋／闔蓋音效"))
        #expect(m.settings.lid.openCloseEnabled)
        #expect(h.press("充電器音效"))
        #expect(m.settings.power.enabled)
        #expect(h.press("充電器音效"))
        #expect(!m.settings.power.enabled)
        // Without a lid angle sensor the lid rows disappear.
        m.live.lid = .unavailable
        h.settle()
        let text = h.allText()
        #expect(!text.contains("蓋子吱嘎聲") && !text.contains("開蓋／闔蓋音效"))
        #expect(text.contains("USB 插拔音效") && text.contains("充電器音效"))
    }

    @Test("menu panel: learn-mode banner (waiting → cancel; captured → 完成設定)")
    func menuLearnBanner() {
        let m = Fixture.model { $0.learnNextUSBDevice = true }
        let h = RenderHarness(MenuPanelV2(model: m), size: CGSize(width: 320, height: 820))
        h.snapshot("menu-panel-learning")
        #expect(h.allText().contains("學習中：請插入要設定的 USB 裝置。"))
        #expect(h.press("取消"))
        #expect(!m.learnNextUSBDevice)
        #expect(!h.allText().contains("學習中"))
        var draft = USBDeviceRule()
        draft.name = "Ultra"
        m.learnedRuleDraft = draft
        h.settle()
        #expect(h.allText().contains("已偵測到「Ultra」，到 USB 設定確認規則。"))
        #expect(h.allText().contains("完成設定"))
    }

    // MARK: USB

    @Test("settings › USB: main switch, 插拔時播, both directions, volume, previews, learn; no plug-jolt rows (after merge)")
    func usbTab() {
        let m = Fixture.model { m in m.update { $0.usb.packID = "goat"; $0.usb.followSlapPack = false } }
        let h = settings(m, tab: .usb, height: 1500)
        // Off: only the switch and its sentence.
        #expect(!h.allText().contains("學習下一個裝置"))
        #expect(h.pressToggle("USB 插拔音效"))
        #expect(m.settings.usb.enabled)
        h.snapshot("settings-usb-on")
        expectText(h, ["USB 插拔音效", "插拔時播", "插入時出聲", "拔除時出聲", "音量", "試聽", "插入", "拔除",
                       "依裝置自訂音效", "新增規則…", "學習下一個裝置"], "USB tab")
        for gone in ["USB Moaner", "插拔震動", "插拔後忽略拍打", "拍打延後預判", "插線、拔線後不算拍打", "稍微延後拍打聲",
                     "沒有 USB 音效時用語音", "SlapMac"] {
            #expect(!h.allText().contains(gone), "USB tab still shows \(gone)")
        }
        #expect(h.press("插入"))
        #expect(UITestProbe.calls.last == "preview packDefault key=usb.attach mode=goat")
        #expect(h.press("拔除"))
        #expect(UITestProbe.calls.last == "preview packDefault key=usb.detach mode=goat")
        #expect(h.isEnabled("學習下一個裝置") == true)
        #expect(h.press("學習下一個裝置"))
        #expect(m.learnNextUSBDevice)
        #expect(h.press("取消"))
        #expect(!m.learnNextUSBDevice)
        let dark = settings(m, tab: .usb, height: 1500, dark: true)
        dark.snapshot("settings-usb-dark")
    }

    @Test("settings › USB: rules and recent devices")
    func usbRules() {
        let now = Date()
        var stickRule = USBDeviceRule()
        stickRule.name = "我的隨身碟"
        stickRule.match.serial = Fixture.stick.serial
        stickRule.attach = .pack(id: "whiny", key: "slap.punch")
        stickRule.detach = .none
        stickRule.volume = 0.5
        var dockRule = USBDeviceRule()
        dockRule.match.category = .dock
        dockRule.enabled = false
        let m = Fixture.model { m in
            m.update { $0.usb.enabled = true; $0.usb.rules = [stickRule, dockRule] }
            m.recentUSBDevices = [
                RecentUSBDevice(device: Fixture.stick, edge: .attached, date: now.addingTimeInterval(-30), matchedRuleID: stickRule.id),
                RecentUSBDevice(device: Fixture.mouse, edge: .detached, date: now, matchedRuleID: nil),
            ]
        }
        let h = settings(m, tab: .usb, height: 1700)
        h.snapshot("settings-usb-rules")
        expectText(h, ["我的隨身碟", "序號 4C530001230…", "插入：哭哭哀怨・重擊 · 拔除：不出聲 · 音量 50%", "擴充塢",
                       "編輯 我的隨身碟", "更多動作"], "USB tab with rules")
        #expect(!h.allText().contains("還沒有規則"))
        // A row's switch and buttons (standalone row: switches inside grouped forms have no own label).
        var toggled: Bool?
        var edited = false
        var moved: Int?
        let row = RenderHarness(USBRuleRow(rule: stickRule, packs: m.packs, canMoveUp: false, canMoveDown: true,
                                           onToggle: { toggled = $0 }, onEdit: { edited = true }, onMove: { moved = $0 }, onRemove: {}),
                                size: CGSize(width: 520, height: 60))
        row.snapshot("usb-rule-row")
        #expect(row.press("我的隨身碟"))
        #expect(toggled == false)
        #expect(row.press("編輯 我的隨身碟"))
        #expect(edited)
        #expect(moved == nil)
        // Recent device rows call back.
        var created = false
        let recent = RenderHarness(RecentUSBDeviceRow(recent: m.recentUSBDevices[1], rule: nil, onCreate: { created = true }, onEdit: {}),
                                   size: CGSize(width: 520, height: 60))
        #expect(recent.press("建立規則"))
        #expect(created)
    }

    @Test("USB rule editor: learned draft, matches, duplicates, junk serial, save / disabled save")
    func usbRuleEditor() {
        let m = Fixture.model()
        var existing = USBDeviceRule()
        existing.name = "舊規則"
        existing.match.vendorID = 0x046D
        existing.match.productID = 0xC52B
        m.update { $0.usb.rules = [existing]; $0.usb.followSlapPack = false }
        let recent = [RecentUSBDevice(device: Fixture.stick, edge: .attached, date: Date(), matchedRuleID: nil),
                      RecentUSBDevice(device: Fixture.mouse, edge: .attached, date: Date(), matchedRuleID: nil)]
        var draft = USBDeviceRule()
        draft.name = "Ultra"
        draft.match.serial = Fixture.stick.serial
        var saved: USBDeviceRule?
        var cancelled = false
        var previews: [String] = []
        let editor = USBRuleEditor(editing: USBRuleEditing(rule: draft, origin: .learned), packs: m.packs, settings: m.settings,
                                   recent: recent, onPreview: { ref, slot in previews.append("\(ref) \(slot.defaultKey)") },
                                   onSave: { saved = $0 }, onCancel: { cancelled = true })
        let h = RenderHarness(editor, size: CGSize(width: 540, height: 1100))
        h.snapshot("usb-rule-editor-learned")
        expectText(h, ["學到新裝置了", "條件已經用這個裝置的廠商＋產品 ID 和序號", "名稱", "啟用這條規則", "比對條件", "序號", "廠商 ID", "產品 ID",
                       "產品名稱包含", "類別", "不限", "明確程度：序號（最優先，只認這一個裝置）", "符合最近的裝置：Ultra", "音效",
                       "插入時", "拔除時", "預設是 USB 插拔音效的設定：會播放「USB 插拔」的「USB 插入」", "建立規則", "取消"], "learned editor")
        #expect(h.press("試聽插入時"))
        #expect(previews == ["packDefault usb.attach"])
        #expect(h.press("建立規則"))
        #expect(saved == draft)
        #expect(h.press("取消"))
        #expect(cancelled)

        // Same conditions as an existing rule, matched by the mouse.
        var dup = USBDeviceRule()
        dup.match.vendorID = 0x046D
        dup.match.productID = 0xC52B
        let dupEditor = RenderHarness(USBRuleEditor(editing: USBRuleEditing(rule: dup, origin: .new), packs: m.packs,
                                                    settings: m.settings, recent: recent, onPreview: { _, _ in },
                                                    onSave: { _ in }, onCancel: {}),
                                      size: CGSize(width: 540, height: 1100))
        expectText(dupEditor, ["新增 USB 裝置規則", "已經有規則「舊規則」用了一樣的條件。", "符合最近的裝置：USB Receiver",
                               "明確程度：廠商＋產品 ID（同型號的裝置）"], "duplicate editor")

        // Junk serial; nothing recent matches.
        var junk = USBDeviceRule()
        junk.match.serial = "000000"
        let junkEditor = RenderHarness(USBRuleEditor(editing: USBRuleEditing(rule: junk, origin: .edit), packs: m.packs,
                                                     settings: m.settings, recent: recent, onPreview: { _, _ in },
                                                     onSave: { _ in }, onCancel: {}),
                                       size: CGSize(width: 540, height: 1100))
        expectText(junkEditor, ["編輯 USB 裝置規則", "這個序號看起來不是真正的序號", "最近插拔過的裝置都不符合這些條件。", "儲存"], "junk editor")

        // No condition: the save button is disabled and the problem is shown.
        var blankSaved = false
        let blank = RenderHarness(USBRuleEditor(editing: USBRuleEditing(rule: USBDeviceRule(), origin: .new), packs: m.packs,
                                                settings: m.settings, recent: [], onPreview: { _, _ in },
                                                onSave: { _ in blankSaved = true }, onCancel: {}),
                                  size: CGSize(width: 540, height: 1100))
        blank.snapshot("usb-rule-editor-blank")
        expectText(blank, ["至少要設定一個比對條件"], "blank editor")
        #expect(blank.isEnabled("建立規則") == false)
        blank.press("建立規則")
        #expect(!blankSaved)
    }

    // MARK: Lid

    @Test("settings › 蓋子: creak and open/close sections, live angle, triggers in 進階, use current angle")
    func lidTab() {
        let m = Fixture.model { m in m.update { $0.lid.openCloseEnabled = true } }
        let h = RenderHarness(LidSettingsTab(model: m, advancedExpanded: true).frame(width: SettingsRootView.width),
                              size: CGSize(width: SettingsRootView.width, height: 1600))
        h.snapshot("settings-lid")
        expectText(h, ["蓋子吱嘎聲", "老木門", "開蓋／闔蓋音效", "打開、闔上蓋子時各響一聲。", "開蓋時", "闔蓋時", "指定音效包",
                       "會播放「開蓋／闔蓋」的「開蓋」", "會播放「開蓋／闔蓋」的「闔蓋」", "音量", "100%",
                       "目前角度", "目前角度 104°", "開著", "感測器：", "蓋子角度示意圖", "闔蓋 30°", "開蓋 20°",
                       "進階", "闔蓋觸發角度", "開蓋觸發角度", "用目前角度"], "lid tab")
        for gone in ["開合", "Lid Creak", "開／闔"] { #expect(!h.allText().contains(gone), "lid tab shows \(gone)") }
        #expect(h.press("試聽開蓋時"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"lid\", key: Optional(\"lid.open\")) key=lid.open mode=lid")
        // Creak off: no creak volume / preview / pack; on: they appear.
        #expect(!h.allText().contains("吱嘎聲的音效包"))
        #expect(h.pressToggle("蓋子吱嘎聲"))
        #expect(m.settings.lid.creakEnabled)
        expectText(h, ["90%", "吱嘎聲的音效包", "蓋子吱嘎聲", "開蓋、闔蓋音效播放時降低吱嘎聲"], "lid tab (creak on)")
        #expect(h.press("吱嘎聲"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"creak\", key: Optional(\"lid.creak\")) key=lid.creak mode=creak")
        // 用目前角度 on the close trigger (the first row) with the lid at 45°.
        m.live.lidAngle = 45
        h.settle()
        #expect(h.press("用目前角度"))                                   // first one: the close trigger
        #expect(m.settings.lid.closeTriggerAngle == 45)
        #expect(m.settings.lid.openTriggerAngle == 20)
        #expect(h.allText().contains("闔蓋 45°"))
        m.live.lidAngle = nil
        h.settle()
        #expect(h.isEnabled("用目前角度") == false)
        let dark = settings(m, tab: .lid, height: 1500, dark: true)
        dark.snapshot("settings-lid-dark")
    }

    @Test("settings › 蓋子: no sensor → only the explanation; stopped → why")
    func lidTabStates() {
        let m = Fixture.model { m in
            m.live.lid = .unavailable
            m.live.lidAngle = nil
            m.live.lidPhase = nil
        }
        let h = settings(m, tab: .lid, height: 700)
        h.snapshot("settings-lid-unavailable")
        expectText(h, ["這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），蓋子相關功能無法使用。"], "lid tab (unavailable)")
        #expect(!h.allText().contains("蓋子吱嘎聲"))
        #expect(!h.allText().contains("目前角度"))
        m.live.lid = .stopped
        m.update { $0.advanced.lidMotionGuard = false }
        h.settle()
        expectText(h, ["感測器：", "沒有功能用到蓋子角度時，感測器會關閉以節省電力", "蓋子吱嘎聲", "目前角度"], "lid tab (stopped)")
    }

    // MARK: Power

    @Test("settings › 充電器: switch, status, sounds, charger rules")
    func powerTab() {
        var rule = ChargerRule()
        rule.name = "MagSafe"
        rule.match.minWatts = 60
        rule.match.maxWatts = 100
        rule.connect = .pack(id: "lid", key: "lid.open")
        var other = ChargerRule()
        other.match.nameContains = "Dock"
        let m = Fixture.model { m in
            m.live.power = PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: 80, adapter: Fixture.magsafe)
            m.update { $0.power.chargerRules = [rule, other] }
        }
        let h = settings(m, tab: .power, height: 1400)
        // Off: the switch and its sentence only.
        #expect(h.allText().contains("接上或拔掉充電器時出聲。"))
        #expect(!h.allText().contains("依充電器自訂音效"))
        #expect(h.pressToggle("充電器音效"))
        #expect(m.settings.power.enabled)
        h.snapshot("settings-power")
        expectText(h, ["充電器音效", "目前狀態", "使用電源轉接器 · 電池 80%，充電中",
                       "電源轉接器：70 W · 70W USB-C Power Adapter · Apple Inc.",
                       "聲音", "接上時", "拔掉時", "指定音效包", "會播放「USB 插拔」的「\(L10n.eventKey("power.connect"))」（3 個音效隨機）",
                       "會播放「USB 插拔」的「\(L10n.eventKey("power.disconnect"))」", "依充電器自訂音效", "MagSafe", "60–100 W",
                       "目前的充電器", "接上：開蓋／闔蓋・開蓋", "Dock", "名稱含「Dock」", "拔掉：同上方設定", "新增規則…",
                       "用目前的充電器建立…", "由上往下比對，用第一條符合的規則；都不符合時用上面的聲音。"], "power tab")
        #expect(!h.allText().contains("MagSafe 或 USB-C"))           // the details moved to 進階
        #expect(h.isEnabled("用目前的充電器建立…") == true)
        #expect(h.press("試聽接上時"))
        #expect(UITestProbe.calls.last == "preview pack(id: \"usb\", key: Optional(\"power.connect\")) key=power.connect mode=usb")
        m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 63)
        h.settle()
        #expect(h.allText().contains("使用電池 · 電池 63%"))
        #expect(!h.allText().contains("電源轉接器："))
        #expect(h.isEnabled("用目前的充電器建立…") == false)
        #expect(!h.nodes().contains { $0.label == "目前的充電器" || $0.value == "目前的充電器" })
        let dark = settings(m, tab: .power, height: 1400, dark: true)
        dark.snapshot("settings-power-dark")
    }

    @Test("charger rule editor: current charger matches, validation, save")
    func chargerEditor() {
        let m = Fixture.model()
        m.update { $0.power.disconnectSound = .pack(id: "lid", key: "lid.close") }
        var saved: ChargerRule?
        var previews: [SoundRef] = []
        let draft = ChargerLogic.draft(for: Fixture.magsafe)
        let h = RenderHarness(ChargerRuleEditor(editing: ChargerRuleEditing(rule: draft, isNew: true), packs: m.packs,
                                                settings: m.settings, adapter: Fixture.magsafe, onPreview: { ref, _ in previews.append(ref) },
                                                onSave: { saved = $0 }, onCancel: {}),
                              size: CGSize(width: 540, height: 1000))
        h.snapshot("charger-rule-editor")
        expectText(h, ["新增充電器規則", "最低瓦數", "最高瓦數", "名稱包含", "充電器代碼", "70 W", "代碼 0xE000400A", "符合這條規則。",
                       "接上時", "拔掉時",
                       "預設是「充電器」分頁上方的「接上時」：會播放「USB 插拔」的「\(L10n.eventKey("power.connect"))」（3 個音效隨機）。",
                       "預設是「充電器」分頁上方的「拔掉時」：會播放「開蓋／闔蓋」的「闔蓋」", "在主音量和充電器音量之上", "建立規則"],
                   "charger editor")
        #expect(h.press("試聽拔掉時"))
        #expect(previews == [.pack(id: "lid", key: "lid.close")])      // 預設 previews the mode's sound
        #expect(h.press("建立規則"))
        #expect(saved == draft)
        var bad = ChargerRule()
        bad.match.minWatts = 100
        bad.match.maxWatts = 60
        let b = RenderHarness(ChargerRuleEditor(editing: ChargerRuleEditing(rule: bad, isNew: false), packs: m.packs,
                                                settings: m.settings, adapter: nil, onPreview: { _, _ in },
                                                onSave: { _ in }, onCancel: {}),
                              size: CGSize(width: 540, height: 1000))
        expectText(b, ["編輯充電器規則", "最低瓦數不能大於最高瓦數。", "接上充電器時，這裡會顯示它的瓦數與代碼"], "bad charger editor")
        #expect(b.isEnabled("儲存") == false)
    }

    // MARK: Shared picker

    @Test("SoundRefPicker: rows per choice, captions, preview enabled only when something plays")
    func soundRefPicker() {
        let m = Fixture.model()
        func render(_ ref: SoundRef, slot: SoundSlot = .lid(.closed), name: String) -> (RenderHarness, [SoundRef]) {
            var previews: [SoundRef] = []
            let box = Binding<SoundRef>(get: { ref }, set: { _ in })
            let view = Form {
                Section {
                    SoundRefPicker(title: "闔蓋時", ref: box, slot: slot, packs: m.packs, defaultHint: LidSettingsTab.openCloseDefaultHint,
                                   onPreview: { previews.append($0) })
                }
            }
            .formStyle(.grouped)
            let h = RenderHarness(view, size: CGSize(width: 520, height: 320))
            h.snapshot("sound-ref-picker-\(name)")
            #expect(h.press("試聽闔蓋時") == !SoundRefLogic.resolve(ref, slot: slot, packs: m.packs,
                                                                        groups: PackManifestIndex.shared.lookup(m.packs)).isSilent)
            return (h, previews)
        }
        let (d, dp) = render(.packDefault, name: "default")
        expectText(d, ["闔蓋時", "預設是內建的開蓋、闔蓋音效：會播放「開蓋／闔蓋」的「闔蓋」（6 個音效隨機）。"], "default picker")
        #expect(dp == [.packDefault])
        let (p, _) = render(.pack(id: "whiny", key: nil), name: "pack")
        expectText(p, ["音效包", "😢 哭哭哀怨", "音效", "自動（闔蓋）", "「哭哭哀怨」沒有闔蓋音效，改用它的「輕拍」"], "pack picker")
        let (f, fp) = render(.file(packID: "custom-cat", file: "purr.caf"), name: "file")
        expectText(f, ["檔案", "purr.caf", "我家的貓（匯入）", "只播放「我家的貓」裡的 purr.caf。"], "file picker")
        #expect(fp == [.file(packID: "custom-cat", file: "purr.caf")])
        let (n, np) = render(.none, name: "none")
        expectText(n, ["不出聲。"], "none picker")
        #expect(np.isEmpty)
        let (missing, _) = render(.file(packID: "custom-cat", file: "gone.caf"), name: "missing-file")
        expectText(missing, ["找不到：gone.caf", "「我家的貓」裡沒有 gone.caf，不會出聲。"], "missing-file picker")
    }

    // MARK: Phase A tabs touched by B-ui

    @Test("一般 offers the lid angle; 拍打 › 進階 has the lid guard (hidden without a sensor); 關於 shows the lid sensor")
    func touchedTabs() {
        let m = Fixture.model { m in
            m.live.power = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 63)
        }
        let general = settings(m, tab: .general, height: 900)
        expectText(general, ["選單列顯示", "選單列的 ✋ 旁邊顯示總拍打次數。"], "general tab")
        m.update { $0.general.menuBarDisplay = .lidAngle }
        general.settle()
        expectText(general, [L10n.menuBarDisplay(.lidAngle), "選單列顯示即時的蓋子角度"], "general tab (angle)")
        general.snapshot("settings-general-angle")

        let slap = RenderHarness(SlapSettingsTab(model: m, advancedExpanded: true).frame(width: SettingsRootView.width),
                                 size: CGSize(width: SettingsRootView.width, height: 1600))
        expectText(slap, ["打字時不算拍打", "開闔蓋子時不算拍打", "蓋子正在開闔時只算重擊"], "slap tab")
        #expect(slap.pressToggle("開闔蓋子時不算拍打"))
        #expect(!m.settings.advanced.lidMotionGuard)
        #expect(slap.allText().contains("開闔蓋子的震動也可能被當成拍打"))
        m.live.lid = .unavailable
        slap.settle()
        #expect(!slap.allText().contains("開闔蓋子時不算拍打"))

        m.live.lid = .polling(hz: 30)
        m.recentUSBDevices = [RecentUSBDevice(device: Fixture.stick, edge: .attached, date: Date(), matchedRuleID: nil)]
        let about = RenderHarness(AboutDebugTab(model: m, advancedExpanded: true).frame(width: SettingsRootView.width),
                                  size: CGSize(width: SettingsRootView.width, height: 1600))
        about.snapshot("settings-about")
        expectText(about, ["狀態", "蓋子角度感測器", L10n.lidService(.polling(hz: 30)), "診斷資訊（開發用）", "目前角度",
                           "104°（開著）", "USB 規則", "0 條 · 這次啟動插拔過 1 個裝置", "電源", "使用電池 · 電池 63%"], "about tab")
    }
}
