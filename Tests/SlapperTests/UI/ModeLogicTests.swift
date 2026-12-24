// ModeLogicTests.swift — (B-ui) Rule forms, parsing, rule lists, device / charger texts, the
// trigger-angle pair (always sanitize-stable), menu-bar choices, labels and the new settings tabs.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@Suite("B-ui USB rules")
@MainActor
struct USBRuleLogicTests {
    @Test("vendor / product IDs parse as 1…4 hex digits", arguments: [
        ("0781", 0x0781), ("0x0781", 0x0781), ("0X5581", 0x5581), ("781", 0x781), (" 5581 ", 0x5581), ("ffff", 0xFFFF), ("0", 0),
    ])
    func parseIDs(text: String, value: Int) {
        #expect(USBRuleLogic.parseID(text) == .value(value))
    }

    @Test("bad IDs are invalid, empty is 'any'")
    func parseBadIDs() {
        for t in ["12345", "xyz", "0x", "-1", "07 81", "0x10000", "５５"] { #expect(USBRuleLogic.parseID(t) == .invalid, "\(t)") }
        #expect(USBRuleLogic.parseID("") == .empty)
        #expect(USBRuleLogic.parseID("   ") == .empty)
    }

    @Test("form round trip keeps every field")
    func roundTrip() {
        var r = USBDeviceRule()
        r.name = "隨身碟"
        r.match.serial = "4C530001230507116442"
        r.match.vendorID = 0x0781
        r.match.productID = 0x5581
        r.match.productName = "Ultra"
        r.match.category = .storage
        r.attach = .pack(id: "whiny", key: "slap.punch")
        r.detach = .file(packID: "custom-cat", file: "purr.caf")
        r.volume = 0.4
        r.enabled = false
        let form = USBRuleForm(rule: r)
        #expect(form.vendorID == "0781")
        #expect(form.productID == "5581")
        #expect(form.isValid)
        #expect(form.rule() == r)
    }

    @Test("validation: bad IDs, no condition; empty name gets a derived one; volume clamps")
    func validation() {
        var form = USBRuleForm(rule: USBDeviceRule())
        #expect(form.problems == [.noCondition])
        #expect(form.rule() == nil)
        form.vendorID = "zz"
        form.productID = "123456"
        #expect(form.problems == [.badVendorID, .badProductID])
        form.vendorID = "046d"
        form.productID = "c52b"
        #expect(form.isValid)
        let rule = form.rule()!
        #expect(rule.match.vendorID == 0x046D && rule.match.productID == 0xC52B)
        #expect(rule.name == "USB 裝置 046D:C52B")
        form.volume = 7
        #expect(form.rule()!.volume == 1)
        form.volume = .nan
        #expect(form.rule()!.volume == 1)
        form.name = "  "
        form.vendorID = ""
        form.productID = ""
        form.productName = "  Receiver "
        #expect(form.rule()!.match.productName == "Receiver")
        #expect(form.rule()!.name == "Receiver")
        for p in [USBRuleForm.Problem.badVendorID, .badProductID, .noCondition] { #expect(!USBRuleForm.message(p).isEmpty) }
    }

    @Test("strength follows the engine's weights")
    func strength() {
        var m = USBMatch()
        #expect(USBRuleLogic.strength(m) == .none)
        m.category = .mouse
        #expect(USBRuleLogic.strength(m) == .nameOrCategory)
        m.vendorID = 1
        #expect(USBRuleLogic.strength(m) == .vendor)
        m.productID = 2
        #expect(USBRuleLogic.strength(m) == .model)
        m.vendorID = nil
        #expect(USBRuleLogic.strength(m) == .product)
        m.serial = "ABC123"
        #expect(USBRuleLogic.strength(m) == .serial)
        let order: [USBRuleLogic.Strength] = [.none, .nameOrCategory, .vendor, .product, .model, .serial]
        #expect(order == order.sorted())
        for s in USBRuleLogic.Strength.allCases { #expect(!L10n.ruleStrength(s).isEmpty) }
    }

    @Test("match summaries and derived names")
    func summaries() {
        var m = USBMatch()
        #expect(USBRuleLogic.matchSummary(m) == "所有裝置")
        #expect(USBRuleLogic.derivedName(m) == "未命名規則")
        m.vendorID = 0x781
        #expect(USBRuleLogic.matchSummary(m) == "廠商 0781")
        #expect(USBRuleLogic.derivedName(m) == "廠商 0781 的裝置")
        m.productID = 0x5581
        m.serial = "4C530001230507116442"
        m.productName = "Ultra"
        m.category = .storage
        #expect(USBRuleLogic.matchSummary(m) == "序號 4C530001230… · ID 0781:5581 · 名稱含「Ultra」 · 儲存裝置（隨身碟、硬碟）")
        #expect(USBRuleLogic.derivedName(m) == "Ultra")
        var p = USBMatch()
        p.productID = 0xC52B
        #expect(USBRuleLogic.matchSummary(p) == "產品 C52B")
        var rule = USBDeviceRule()
        rule.match = m
        rule.name = " "
        #expect(USBRuleLogic.displayName(rule) == "Ultra")
        rule.name = "我的隨身碟"
        #expect(USBRuleLogic.displayName(rule) == "我的隨身碟")
    }

    @Test("duplicates: same conditions (name case-insensitive), never the rule itself")
    func duplicates() {
        var a = USBDeviceRule()
        a.match.vendorID = 0x781
        a.match.productName = "Ultra"
        var b = USBDeviceRule()
        b.match.serial = "X1"
        var m = USBMatch()
        m.vendorID = 0x781
        m.productName = "ULTRA"
        #expect(USBRuleLogic.duplicate(of: m, in: [b, a], excluding: nil)?.id == a.id)
        #expect(USBRuleLogic.duplicate(of: m, in: [b, a], excluding: a.id) == nil)
        m.productID = 1
        #expect(USBRuleLogic.duplicate(of: m, in: [b, a], excluding: nil) == nil)
    }

    @Test("recent devices: newest first, one row per physical device, limit; matched rule lookup")
    func recentRows() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var replugged = Fixture.stick
        replugged.entryID = 99
        var rule = USBDeviceRule()
        rule.name = "隨身碟"
        let recent = [
            RecentUSBDevice(device: Fixture.stick, edge: .attached, date: t0, matchedRuleID: nil),
            RecentUSBDevice(device: Fixture.mouse, edge: .attached, date: t0.addingTimeInterval(5), matchedRuleID: nil),
            RecentUSBDevice(device: Fixture.stick, edge: .detached, date: t0.addingTimeInterval(10), matchedRuleID: rule.id),
            RecentUSBDevice(device: replugged, edge: .attached, date: t0.addingTimeInterval(20), matchedRuleID: rule.id),
        ]
        let rows = USBDeviceLogic.recentRows(recent)
        #expect(rows.map(\.device.entryID) == [99, Fixture.mouse.entryID])
        #expect(rows.first?.edge == .attached)
        #expect(USBDeviceLogic.recentRows(recent, limit: 1).count == 1)
        #expect(USBDeviceLogic.matchedRule(rows[0], rules: [rule])?.name == "隨身碟")
        #expect(USBDeviceLogic.matchedRule(rows[0], rules: []) == nil)
        #expect(USBDeviceLogic.matchedRule(rows[1], rules: [rule]) == nil)
        // Rule-engine matches over the recent list (deduplicated by device).
        var m = USBMatch()
        m.vendorID = 0x0781
        #expect(USBRuleLogic.matchingDevices(m, in: recent).map(\.entryID) == [99])
        m.vendorID = 0x1234
        #expect(USBRuleLogic.matchingDevices(m, in: recent).isEmpty)
        var any = USBMatch()
        any.productName = "u"                                           // "Ultra", "USB Receiver"
        #expect(USBRuleLogic.matchingDevices(any, in: recent).count == 2)
    }

    @Test("device titles and details")
    func deviceText() {
        #expect(USBDeviceLogic.title(Fixture.stick) == "Ultra")
        #expect(USBDeviceLogic.detail(Fixture.stick) == "SanDisk · ID 0781:5581 · 儲存裝置（隨身碟、硬碟） · 序號 4C530001230…")
        var nameless = Fixture.mouse
        nameless.productName = " "
        #expect(USBDeviceLogic.title(nameless) == "Logitech 裝置")
        #expect(!USBDeviceLogic.detail(nameless).hasPrefix("Logitech"))
        nameless.vendorName = nil
        nameless.category = nil
        nameless.serial = nil
        #expect(USBDeviceLogic.title(nameless) == "未知的 USB 裝置")
        #expect(USBDeviceLogic.detail(nameless) == "ID 046D:C52B")
    }

    @Test("rule lists: move, canMove, upsert")
    func ruleLists() {
        var rules = (0..<3).map { i -> USBDeviceRule in
            var r = USBDeviceRule()
            r.name = "r\(i)"
            return r
        }
        let ids = rules.map(\.id)
        #expect(!RuleListLogic.canMove(ids[0], by: -1, in: rules))
        #expect(RuleListLogic.canMove(ids[0], by: 1, in: rules))
        #expect(!RuleListLogic.canMove(ids[2], by: 1, in: rules))
        #expect(!RuleListLogic.canMove(UUID(), by: 1, in: rules))
        #expect(RuleListLogic.move(ids[0], by: 1, in: &rules))
        #expect(rules.map(\.name) == ["r1", "r0", "r2"])
        #expect(RuleListLogic.move(ids[2], by: -5, in: &rules))
        #expect(rules.map(\.name) == ["r2", "r1", "r0"])
        #expect(!RuleListLogic.move(ids[2], by: -1, in: &rules))
        #expect(!RuleListLogic.move(UUID(), by: 1, in: &rules))
        var changed = rules[1]
        changed.name = "changed"
        RuleListLogic.upsert(changed, in: &rules)
        #expect(rules.map(\.name) == ["r2", "changed", "r0"])
        RuleListLogic.upsert(USBDeviceRule(), in: &rules)
        #expect(rules.count == 4)
    }
}

@Suite("B-ui charger rules")
@MainActor
struct ChargerLogicTests {
    @Test("watts parse with or without the unit")
    func watts() {
        #expect(ChargerLogic.parseWatts("96") == .value(96))
        #expect(ChargerLogic.parseWatts(" 96 W") == .value(96))
        #expect(ChargerLogic.parseWatts("140w") == .value(140))
        #expect(ChargerLogic.parseWatts("") == .empty)
        for t in ["0", "1001", "-5", "abc", "9.5", "W"] { #expect(ChargerLogic.parseWatts(t) == .invalid, "\(t)") }
    }

    @Test("family codes: decimal or hex, stored unsigned like PowerSourceMonitor.adapterInfo (0xE000400A)")
    func familyCodes() {
        let code = 0xE000_400A
        #expect(code == 3_758_112_778)
        #expect(ChargerLogic.parseFamilyCode("0xE000400A") == .value(code))
        #expect(ChargerLogic.parseFamilyCode("0xe000400a") == .value(code))
        #expect(ChargerLogic.parseFamilyCode("-536854518") == .value(code))      // the signed CFNumber form
        #expect(ChargerLogic.parseFamilyCode("3758112778") == .value(code))
        #expect(ChargerLogic.parseFamilyCode("0x10") == .value(16))
        #expect(ChargerLogic.parseFamilyCode("42") == .value(42))
        #expect(ChargerLogic.parseFamilyCode("") == .empty)
        for t in ["0x", "0x1FFFFFFFF", "zz", "99999999999", "0xGG"] { #expect(ChargerLogic.parseFamilyCode(t) == .invalid, "\(t)") }
        #expect(L10n.familyCode(code) == "0xE000400A")
        #expect(L10n.familyCode(-536_854_518) == "0xE000400A")
        #expect(L10n.familyCode(16) == "0x00000010")
        // The form shows a stored code in hex and parses it back to the same value.
        var r = ChargerRule()
        r.match.familyCode = code
        let form = ChargerRuleForm(rule: r)
        #expect(form.familyCode == "0xE000400A")
        #expect(form.rule()?.match.familyCode == code)
        // A typed code matches the adapter as the power monitor reports it.
        var typed = ChargerRuleForm(rule: ChargerRule())
        typed.familyCode = "-536854518"
        #expect(ChargerRuleEngine.matches(typed.match, Fixture.magsafe))
    }

    @Test("summaries, derived names and the draft from the plugged-in charger")
    func summaries() {
        var m = ChargerMatch()
        #expect(ChargerLogic.matchSummary(m) == "所有充電器")
        m.minWatts = 96
        m.maxWatts = 96
        #expect(ChargerLogic.matchSummary(m) == "96 W")
        #expect(ChargerLogic.derivedName(m) == "96 W 充電器")
        m.minWatts = 60
        m.maxWatts = 100
        m.nameContains = "MagSafe"
        m.familyCode = 0xE000_400A
        #expect(ChargerLogic.matchSummary(m) == "60–100 W · 名稱含「MagSafe」 · 代碼 0xE000400A")
        #expect(ChargerLogic.derivedName(m) == "MagSafe")
        var lo = ChargerMatch()
        lo.minWatts = 60
        #expect(ChargerLogic.matchSummary(lo) == "60 W 以上")
        var hi = ChargerMatch()
        hi.maxWatts = 30
        #expect(ChargerLogic.matchSummary(hi) == "30 W 以下")
        #expect(ChargerLogic.derivedName(hi) == "30 W 以下的充電器")

        let draft = ChargerLogic.draft(for: Fixture.magsafe)
        #expect(draft.match.minWatts == 70 && draft.match.maxWatts == 70)
        #expect(draft.match.familyCode == Fixture.magsafe.familyCode)
        #expect(draft.match.nameContains == nil)
        #expect(draft.name == "70W USB-C Power Adapter")
        #expect(ChargerLogic.draft(for: PowerAdapterInfo(watts: 30)).name == "30 W 充電器")
        let nameOnly = ChargerLogic.draft(for: PowerAdapterInfo(name: "Dock"))
        #expect(nameOnly.match.nameContains == "Dock")
        #expect(nameOnly.name == "Dock")
        let nothing = ChargerLogic.draft(for: PowerAdapterInfo(familyCode: 0))
        #expect(!ChargerLogic.hasCondition(nothing.match))
        #expect(nothing.name == "未命名規則")
    }

    @Test("form validation")
    func form() {
        var form = ChargerRuleForm(rule: ChargerRule())
        #expect(form.problems == [.noCondition])
        form.minWatts = "100"
        form.maxWatts = "60"
        #expect(form.problems == [.minAboveMax])
        form.maxWatts = "x"
        form.familyCode = "0x"
        #expect(form.problems == [.badMaxWatts, .badFamilyCode])
        form.minWatts = "abc"
        #expect(form.problems.first == .badMinWatts)
        form.minWatts = "60"
        form.maxWatts = "100"
        form.familyCode = ""
        form.name = ""
        #expect(form.isValid)
        #expect(form.rule()?.name == "60–100 W 充電器")
        form.volume = -1
        #expect(form.rule()?.volume == 0)
        for p in [ChargerRuleForm.Problem.badMinWatts, .badMaxWatts, .minAboveMax, .badFamilyCode, .noCondition] {
            #expect(!ChargerRuleForm.message(p).isEmpty)
        }
        var full = ChargerRule()
        full.name = "MagSafe"
        full.match.nameContains = "MagSafe"
        full.connect = .none
        full.disconnect = .pack(id: "lid", key: "lid.close")
        full.volume = 0.3
        full.enabled = false
        #expect(ChargerRuleForm(rule: full).rule() == full)
    }

    @Test("power texts")
    func powerTexts() {
        #expect(L10n.powerStatus(nil) == "—")
        let ac = PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: 80, adapter: Fixture.magsafe)
        #expect(L10n.powerStatus(ac) == "使用電源轉接器（70 W · 70W USB-C Power Adapter · Apple Inc.） · 電池 80%，充電中")
        let battery = PowerSourceSnapshot(onExternalPower: false, batteryPercent: 63, lowPowerMode: true)
        #expect(L10n.powerStatus(battery) == "使用電池 · 電池 63% · 低耗電模式")
        #expect(L10n.adapter(nil) == "電源轉接器")
        #expect(L10n.adapter(PowerAdapterInfo()) == "電源轉接器")
        #expect(L10n.adapter(PowerAdapterInfo(watts: 96, name: "Apple 96W", manufacturer: "Apple")) == "96 W · Apple 96W")
        #expect(L10n.powerEdge(.connected) == "接上" && L10n.powerEdge(.disconnected) == "拔掉")
        #expect(L10n.powerStatusTitle(ac) == "使用電源轉接器 · 電池 80%，充電中")
        #expect(L10n.powerStatusDetail(ac) == "電源轉接器：70 W · 70W USB-C Power Adapter · Apple Inc.")
        #expect(L10n.powerStatusTitle(battery) == "使用電池 · 電池 63%")
        #expect(L10n.powerStatusDetail(battery) == "低耗電模式開啟中")
        #expect(L10n.powerStatusDetail(PowerSourceSnapshot(onExternalPower: false)) == nil)
        #expect(L10n.powerStatusTitle(nil) == "—" && L10n.powerStatusDetail(nil) == "讀不到電源狀態（電源監聽沒有啟動）。")
        #expect(L10n.powerStatusTitle(PowerSourceSnapshot(onExternalPower: true, isCharging: false, batteryPercent: 100)) == "使用電源轉接器 · 電池 100%，未充電")
    }
}

@Suite("B-ui lid, menu bar, labels, tabs")
@MainActor
struct LidAndLabelTests {
    @Test("trigger sliders keep open < close and are stable under sanitized()")
    func triggerPair() {
        var s = SlapperSettings()
        LidUILogic.setCloseTrigger(15, in: &s.lid)
        #expect(s.lid.closeTriggerAngle == 15 && s.lid.openTriggerAngle == 13)
        LidUILogic.setOpenTrigger(40, in: &s.lid)
        #expect(s.lid.openTriggerAngle == 40 && s.lid.closeTriggerAngle == 42)
        LidUILogic.setCloseTrigger(2, in: &s.lid)          // below the slider range
        #expect(s.lid.closeTriggerAngle == 7 && s.lid.openTriggerAngle == 5)
        LidUILogic.setOpenTrigger(200, in: &s.lid)
        #expect(s.lid.openTriggerAngle == 88 && s.lid.closeTriggerAngle == 90)
        LidUILogic.setCloseTrigger(30.4, in: &s.lid)
        #expect(s.lid.closeTriggerAngle == 30 && s.lid.openTriggerAngle == 28)
        LidUILogic.setOpenTrigger(.nan, in: &s.lid)
        #expect(s.lid.openTriggerAngle == 5)
        // Every reachable pair is already sanitized (the slider never snaps back).
        for a in stride(from: 0.0, through: 100, by: 3.5) {
            for b in stride(from: 0.0, through: 100, by: 4.5) {
                var t = SlapperSettings()
                LidUILogic.setCloseTrigger(a, in: &t.lid)
                LidUILogic.setOpenTrigger(b, in: &t.lid)
                #expect(t.lid.openTriggerAngle < t.lid.closeTriggerAngle)
                #expect(t.sanitized().lid == t.lid, "close \(a) open \(b)")
            }
        }
        #expect(LidUILogic.closeTriggerRange == 7...90 && LidUILogic.openTriggerRange == 5...88)
    }

    @Test("lid sensor states, creak packs, notes, features")
    func lidStates() {
        #expect(!LidUILogic.sensorAvailable(.unavailable))
        for s in [LidServiceState.stopped, .polling(hz: 10), .failed("x")] { #expect(LidUILogic.sensorAvailable(s)) }
        #expect(LidUILogic.isPolling(.polling(hz: 30)) && !LidUILogic.isPolling(.stopped))
        #expect(LidUILogic.sensorNote(.polling(hz: 10), anyLidFeature: true) == nil)
        #expect(LidUILogic.sensorNote(.stopped, anyLidFeature: false)!.contains("節省電力"))
        #expect(LidUILogic.sensorNote(.stopped, anyLidFeature: true)!.contains("啟動"))
        #expect(LidUILogic.sensorNote(.unavailable, anyLidFeature: true)
                == "這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），蓋子相關功能無法使用。")
        for s in [LidServiceState.stopped, .unavailable, .failed("x")] {
            for any in [false, true] { #expect(!(LidUILogic.sensorNote(s, anyLidFeature: any) ?? "").contains("開合")) }
        }
        #expect(LidUILogic.sensorNote(.failed("x"), anyLidFeature: true)!.contains("重試"))
        var s = SlapperSettings()
        #expect(LidUILogic.anyLidFeature(s))                 // slap + lid motion guard by default
        s.advanced.lidMotionGuard = false
        #expect(!LidUILogic.anyLidFeature(s))
        s.general.menuBarDisplay = .lidAngle
        #expect(LidUILogic.anyLidFeature(s))
        let packs = Fixture.packs()
        #expect(LidUILogic.creakPacks(packs, current: "creak").map(\.id) == ["creak"])
        #expect(LidUILogic.creakPacks(packs, current: "whiny").map(\.id).sorted() == ["creak", "whiny"])
    }

    @Test("menu bar: the angle is offered, except on a Mac without the sensor")
    func menuBarChoices() {
        #expect(MenuBarDisplayChoices.available == [.slapCount, .lidAngle, .iconOnly])
        #expect(MenuBarDisplayChoices.choices(current: .slapCount, lidSensorAvailable: true) == [.slapCount, .lidAngle, .iconOnly])
        #expect(MenuBarDisplayChoices.choices(current: .slapCount, lidSensorAvailable: false) == [.slapCount, .iconOnly])
        #expect(MenuBarDisplayChoices.choices(current: .lidAngle, lidSensorAvailable: false) == [.slapCount, .lidAngle, .iconOnly])
        #expect(GeneralSettingsTab.menuBarCaption(.lidAngle, lid: .unavailable).contains("—°"))
        #expect(GeneralSettingsTab.menuBarCaption(.lidAngle, lid: .polling(hz: 10)).contains("即時的蓋子角度"))
        #expect(GeneralSettingsTab.menuBarCaption(.slapCount, lid: .polling(hz: 10)) == "選單列的 ✋ 旁邊顯示總拍打次數。")
        // The model's menu-bar text (B-app contract) with the angle selected.
        let m = Fixture.model()
        m.update { $0.general.menuBarDisplay = .lidAngle }
        #expect(m.menuBarText == "104°")
        m.live.lidAngle = nil
        #expect(m.menuBarText == "—°")
    }

    @Test("WP1 wording for the 蓋子 / 充電器 tabs: menu-bar angle, charger keys, lid service, tab titles (after merge)")
    func sharedWording() {
        #expect(L10n.menuBarDisplay(.lidAngle) == "蓋子角度")
        #expect(L10n.eventKey("power.disconnect") == "拔掉充電器")
        #expect(L10n.eventKey("power.connect") == "接上充電器")
        #expect(L10n.eventKey("lid.creak") == "蓋子吱嘎聲")
        #expect(L10n.lidService(.polling(hz: 9.6)) == "運作中")
        #expect(L10n.lidService(.stopped) == "準備中")
        #expect(L10n.lidService(.unavailable) == "這台 Mac 沒有蓋子角度感測器")
        #expect(SettingsTab.lid.title == "蓋子" && SettingsTab.power.title == "充電器" && SettingsTab.about.title == "關於")
        #expect(SettingsTab.about.symbol == "info.circle")
        #expect(MenuPanelLogic.lidSubtitle(angle: nil) == "打開、闔上蓋子時各響一聲")
        #expect(MenuPanelLogic.lidSubtitle(angle: 104.4) == "打開、闔上蓋子時各響一聲 · 目前 104°")
    }

    @Test("labels: event keys, categories, phases, service states, numbers")
    func labels() {
        #expect(L10n.eventKey("usb.attach") == "USB 插入")
        #expect(L10n.eventKey("combo.tier3") == "播報員第 3 階")
        #expect(L10n.eventKey("alarm.siren2") == "警笛 2")
        #expect(L10n.eventKey("slap.punch") == "重擊")
        #expect(L10n.eventKey("custom.thing") == "custom.thing")
        #expect(L10n.eventKey("combo.tierX") == "combo.tierX")
        let categories = USBDeviceCategory.allCases.map(L10n.usbCategory)
        #expect(Set(categories).count == USBDeviceCategory.allCases.count)
        #expect(L10n.lidPhase(.open) == "開著" && L10n.lidPhase(.closing) == "正在闔上" && L10n.lidPhase(.closed) == "已闔上")
        #expect(L10n.lidService(.failed("")).contains("讀取失敗"))
        #expect(!L10n.lidService(.failed("0xE00002D8")).contains("0xE00002D8"))     // no raw error code on screen
        #expect(L10n.degrees(104.5) == "105°" && L10n.degrees(.infinity) == "—°")
        #expect(L10n.usbModel(vendorID: 0x5AC, productID: 0x12A8) == "05AC:12A8")
        #expect(L10n.usbID(0x1_0000) == "FFFF")
        #expect(L10n.shortSerial("ABC") == "ABC")
        #expect(L10n.shortSerial("0123456789ABCDEF") == "0123456789A…")
        #expect(L10n.usbPort(1) == "連接埠 1" && L10n.usbPort(nil) == nil)
        #expect(L10n.usbEdge(.attached) == "插入" && L10n.usbEdge(.detached) == "拔除")
        #expect(L10n.inline("USB 插入") == " USB 插入")
        #expect(L10n.inline("K.O.") == " K.O. ")
        #expect(L10n.inline("開蓋") == "開蓋")
        for c in SoundRefLogic.Choice.allCases { #expect(!L10n.soundRefChoice(c).isEmpty) }
        #expect(PlugJoltLogic.suppressionText(0) == "關閉" && PlugJoltLogic.suppressionText(1.5) == "1.5 秒")
        #expect(PlugJoltLogic.lookaheadText(0) == "關閉" && PlugJoltLogic.lookaheadText(0.12) == "120 毫秒")
        let today = Date()
        #expect(L10n.shortTime(today, now: today).count == 8)
        #expect(L10n.shortTime(today.addingTimeInterval(-3 * 86_400), now: today).contains("/"))
    }

    @Test("settings tabs: USB / 蓋子 / 充電器 between 音效包 and 關於, real symbols, debug-action names")
    func tabs() {
        #expect(SettingsTab.allCases == [.general, .slap, .packs, .usb, .lid, .power, .antiTheft, .motionCues, .lidEffects, .about])
        #expect(SettingsTab.usb.title == "USB")
        for t in SettingsTab.allCases { #expect(Symbols.exists(t.symbol), "missing SF Symbol \(t.symbol)") }
        let (actions, errors) = DebugAction.parse("settings=usb@1,settings=lid@2,settings=power@3")
        #expect(errors.isEmpty)
        #expect(actions.map(\.kind) == [.settings(.usb), .settings(.lid), .settings(.power)])
        for s in ["cable.connector", "door.left.hand.open", "laptopcomputer", "powerplug.fill", "chevron.right.circle",
                  "dot.radiowaves.left.and.right", "ellipsis.circle", "play.circle"] {
            #expect(Symbols.exists(s), "missing SF Symbol \(s)")
        }
        for c in USBDeviceCategory.allCases { #expect(Symbols.exists(RecentUSBDeviceRow.symbol(c)), "missing SF Symbol for \(c)") }
    }

    @Test("menu panel texts")
    func menuPanelTexts() {
        #expect(MenuPanelLogic.learnText(learning: false, draft: nil) == nil)
        #expect(MenuPanelLogic.learnText(learning: true, draft: nil) == "學習中：請插入要設定的 USB 裝置。")
        var r = USBDeviceRule()
        r.name = "Ultra"
        #expect(MenuPanelLogic.learnText(learning: true, draft: r) == "已偵測到「Ultra」，到 USB 設定確認規則。")
        #expect(AboutDebugTab.lidText(angle: 104.4, phase: .open) == "104°（開著）")
        #expect(AboutDebugTab.lidText(angle: nil, phase: .open) == "—")
    }
}
