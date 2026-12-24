// L10n+Modes.swift — labels and formatters of the USB, 蓋子 and 充電器 tabs and their menu rows. Pure functions, so
// they can be checked without opening a window.
import Foundation
import SlapCore
@preconcurrency import SlapHardware

extension L10n {
    // MARK: Event keys

    /// Friendly name of a pack group key ("usb.attach" → "USB 插入"); unknown keys verbatim.
    static func eventKey(_ key: String) -> String {
        switch key {
        case EventKey.slap: return "拍打（全部）"
        case EventKey.slap(.tap): return "輕拍"
        case EventKey.slap(.slap): return "拍打"
        case EventKey.slap(.punch): return "重擊"
        case EventKey.usbAttach: return "USB 插入"
        case EventKey.usbDetach: return "USB 拔除"
        case "usb": return "USB"
        case EventKey.lidOpen: return "開蓋"
        case EventKey.lidClose: return "闔蓋"
        case EventKey.lidCreak: return "蓋子吱嘎聲"
        case "lid": return "蓋子"
        case EventKey.powerConnect: return "接上充電器"
        case EventKey.powerDisconnect: return "拔掉充電器"
        case "power": return "充電器"
        case EventKey.comboHitLight: return "連擊打擊（輕）"
        case EventKey.comboHitMedium: return "連擊打擊（中）"
        case EventKey.comboHitHeavy: return "連擊打擊（重）"
        case "combo.hit": return "連擊打擊"
        case EventKey.comboKO: return "K.O."
        case "combo": return "連擊"
        case EventKey.alarmArmed: return "開始警戒提示音"
        case EventKey.alarmDisarmed: return "解除警戒提示音"
        case "alarm": return "警報"
        default:
            if let n = Self.suffixNumber(key, prefix: "combo.tier") { return "播報員第 \(n) 階" }
            if let n = Self.suffixNumber(key, prefix: "alarm.siren") { return "警笛 \(n)" }
            return key
        }
    }

    private static func suffixNumber(_ key: String, prefix: String) -> Int? {
        guard key.hasPrefix(prefix) else { return nil }
        return Int(key.dropFirst(prefix.count))
    }

    /// A term placed between CJK words: a space on each side that starts or ends with a Latin letter or digit
    /// ("沒有" + "USB 插入" + "音效" → "沒有 USB 插入音效"; "開蓋" stays as is).
    static func inline(_ term: String) -> String {
        func latin(_ c: Character?) -> Bool { c.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") } ?? false }
        return (latin(term.first) ? " " : "") + term + (latin(term.last) ? " " : "")
    }

    static func soundRefChoice(_ c: SoundRefLogic.Choice) -> String {
        switch c {
        case .packDefault: "預設"
        case .pack: "指定音效包"
        case .file: "單一檔案"
        case .none: "不出聲"
        }
    }

    // MARK: USB

    static func usbCategory(_ c: USBDeviceCategory) -> String {
        switch c {
        case .storage: "儲存裝置（隨身碟、硬碟）"
        case .keyboard: "鍵盤"
        case .mouse: "滑鼠／觸控板"
        case .gamepad: "遊戲手把"
        case .audio: "音訊裝置"
        case .camera: "攝影機"
        case .iPhone: "iPhone／iPad"
        case .android: "Android 裝置"
        case .hub: "USB 集線器"
        case .dock: "擴充塢"
        case .printer: "印表機"
        case .network: "網路卡"
        case .serial: "序列埠裝置"
        case .other: "其他裝置"
        }
    }

    static func usbEdge(_ e: USBEdge) -> String {
        switch e {
        case .attached: "插入"
        case .detached: "拔除"
        }
    }

    /// "0781" — the 4-digit uppercase hex form of a vendor / product ID.
    static func usbID(_ v: Int) -> String { String(format: "%04X", max(0, min(v, 0xFFFF))) }

    /// "0781:5581".
    static func usbModel(vendorID: Int, productID: Int) -> String { "\(usbID(vendorID)):\(usbID(productID))" }

    /// Long serials shortened for rows ("4C530001230507116442" → "4C530001230…").
    static func shortSerial(_ serial: String, limit: Int = 12) -> String {
        let t = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > limit ? String(t.prefix(limit - 1)) + "…" : t
    }

    /// Port group of a USB device ("連接埠 1"); nil when unknown.
    static func usbPort(_ group: Int?) -> String? { group.map { "連接埠 \($0)" } }

    static func ruleStrength(_ s: USBRuleLogic.Strength) -> String {
        switch s {
        case .serial: "序號（最優先，只認這一個裝置）"
        case .model: "廠商＋產品 ID（同型號的裝置）"
        case .product: "產品 ID"
        case .vendor: "廠商 ID（同廠牌的裝置）"
        case .nameOrCategory: "名稱或類別（最寬鬆）"
        case .none: "沒有條件"
        }
    }

    // MARK: Lid

    static func lidPhase(_ p: LidPhase) -> String {
        switch p {
        case .open: "開著"
        case .closing: "正在闔上"
        case .closed: "已闔上"
        }
    }

    static func lidService(_ s: LidServiceState) -> String {
        switch s {
        case .stopped: "準備中"
        case .unavailable: "這台 Mac 沒有蓋子角度感測器"
        case .polling: "運作中"
        case .failed: "讀取失敗，稍後自動重試"   // the raw reason goes to the log and 關於 › 診斷資訊
        }
    }

    /// Trigger-angle slider readout ("30°").
    static func degrees(_ v: Double) -> String {
        guard v.isFinite else { return "—°" }
        return "\(Int(v.rounded()))°"
    }

    // MARK: Power

    static func watts(_ w: Int) -> String { "\(w) W" }

    /// "0xE000400A" — IOPS family codes are 32-bit values (either sign convention prints the same).
    static func familyCode(_ code: Int) -> String { String(format: "0x%08X", UInt32(truncatingIfNeeded: code)) }

    /// "96 W · USB-C Power Adapter · Apple Inc."; "電源轉接器" when nothing is known.
    static func adapter(_ a: PowerAdapterInfo?) -> String {
        guard let a else { return "電源轉接器" }
        var parts: [String] = []
        if let w = a.watts, w > 0 { parts.append(watts(w)) }
        if let n = a.name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { parts.append(n) }
        if let m = a.manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty,
           !(a.name ?? "").localizedCaseInsensitiveContains(m) { parts.append(m) }
        return parts.isEmpty ? "電源轉接器" : parts.joined(separator: " · ")
    }

    /// "使用電源轉接器（96 W · USB-C Power Adapter）· 電池 80%，充電中" / "使用電池 · 63%".
    static func powerStatus(_ s: PowerSourceSnapshot?) -> String {
        guard let s else { return "—" }
        var text = s.onExternalPower ? "使用電源轉接器（\(adapter(s.adapter))）" : "使用電池"
        if let p = s.batteryPercent {
            text += " · 電池 \(p)%"
            if s.onExternalPower, let charging = s.isCharging { text += charging ? "，充電中" : "，未充電" }
        }
        if s.lowPowerMode { text += " · 低耗電模式" }
        return text
    }

    /// Short form for a settings row: "使用電源轉接器 · 電池 80%，充電中" / "使用電池 · 電池 63%" / "—".
    static func powerStatusTitle(_ s: PowerSourceSnapshot?) -> String {
        guard let s else { return "—" }
        var text = s.onExternalPower ? "使用電源轉接器" : "使用電池"
        if let p = s.batteryPercent {
            text += " · 電池 \(p)%"
            if s.onExternalPower, let charging = s.isCharging { text += charging ? "，充電中" : "，未充電" }
        }
        return text
    }

    /// The caption under it: the adapter while on AC, Low Power Mode; nil when there is nothing to add.
    static func powerStatusDetail(_ s: PowerSourceSnapshot?) -> String? {
        guard let s else { return "讀不到電源狀態（電源監聽沒有啟動）。" }
        var parts: [String] = []
        if s.onExternalPower { parts.append("電源轉接器：" + adapter(s.adapter)) }
        if s.lowPowerMode { parts.append("低耗電模式開啟中") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func powerEdge(_ e: PowerEdge) -> String {
        switch e {
        case .connected: "接上"
        case .disconnected: "拔掉"
        }
    }

    /// "22:31:05" for today, "10/17 22:31" otherwise.
    static func shortTime(_ date: Date, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_TW")
        f.dateFormat = Calendar.current.isDate(date, inSameDayAs: now) ? "HH:mm:ss" : "M/d HH:mm"
        return f.string(from: date)
    }
}
