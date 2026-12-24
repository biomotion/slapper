// ModeLogic.swift — the decisions of the USB / 蓋子 / 充電器 tabs as pure functions: rule editor forms (text
// fields → USBMatch / ChargerMatch with validation), rule list editing, device and rule descriptions, the
// open/close trigger-angle pair, the lid sensor states the UI distinguishes. Views stay thin.
import Foundation
import SlapCore
@preconcurrency import SlapHardware

/// A parsed optional text field: left empty (= any), a value, or text that does not parse.
enum FieldValue<T: Equatable>: Equatable {
    case empty
    case value(T)
    case invalid

    var value: T? {
        if case .value(let v) = self { return v }
        return nil
    }

    var isInvalid: Bool { self == .invalid }
}

// MARK: - Rule lists

enum RuleListLogic {
    /// Moves the element with `id` by `offset` places (clamped to the list). False when nothing moved.
    @discardableResult
    static func move<R: Identifiable>(_ id: R.ID, by offset: Int, in rules: inout [R]) -> Bool {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return false }
        let j = min(max(i + offset, 0), rules.count - 1)
        guard j != i else { return false }
        let r = rules.remove(at: i)
        rules.insert(r, at: j)
        return true
    }

    static func canMove<R: Identifiable>(_ id: R.ID, by offset: Int, in rules: [R]) -> Bool {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { return false }
        return rules.indices.contains(i + offset)
    }

    /// Replaces the element with the same id (appends when absent).
    static func upsert<R: Identifiable>(_ rule: R, in rules: inout [R]) {
        if let i = rules.firstIndex(where: { $0.id == rule.id }) { rules[i] = rule } else { rules.append(rule) }
    }
}

// MARK: - USB

enum USBRuleLogic {
    /// What a match keys on, strongest first (USBRuleEngine: serial 8 + productID 4 + vendorID 2 +
    /// productName/category 1; the highest score wins).
    enum Strength: Int, Comparable, CaseIterable {
        case none, nameOrCategory, vendor, product, model, serial
        static func < (a: Strength, b: Strength) -> Bool { a.rawValue < b.rawValue }
    }

    static func strength(_ m: USBMatch) -> Strength {
        if m.serial != nil { return .serial }
        if m.productID != nil { return m.vendorID != nil ? .model : .product }
        if m.vendorID != nil { return .vendor }
        if m.productName != nil || m.category != nil { return .nameOrCategory }
        return .none
    }

    static func hasCondition(_ m: USBMatch) -> Bool { strength(m) != .none }

    /// Vendor / product ID typed as hex ("0781", "0x0781", "781"); 1…4 hex digits.
    static func parseID(_ text: String) -> FieldValue<Int> {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .empty }
        if t.lowercased().hasPrefix("0x") { t = String(t.dropFirst(2)) }
        guard (1...4).contains(t.count), let v = Int(t, radix: 16), v >= 0 else { return .invalid }
        return .value(v)
    }

    /// "序號 4C530001230… · ID 0781:5581 · 名稱含「Ultra」· 儲存裝置"; "所有裝置" without conditions.
    static func matchSummary(_ m: USBMatch) -> String {
        var parts: [String] = []
        if let s = m.serial { parts.append("序號 \(L10n.shortSerial(s))") }
        switch (m.vendorID, m.productID) {
        case let (v?, p?): parts.append("ID \(L10n.usbModel(vendorID: v, productID: p))")
        case let (v?, nil): parts.append("廠商 \(L10n.usbID(v))")
        case let (nil, p?): parts.append("產品 \(L10n.usbID(p))")
        case (nil, nil): break
        }
        if let n = m.productName { parts.append("名稱含「\(n)」") }
        if let c = m.category { parts.append(L10n.usbCategory(c)) }
        return parts.isEmpty ? "所有裝置" : parts.joined(separator: " · ")
    }

    /// The rule's name, else one derived from its match.
    static func displayName(_ rule: USBDeviceRule) -> String {
        let name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return derivedName(rule.match)
    }

    static func derivedName(_ m: USBMatch) -> String {
        if let n = m.productName { return n }
        if let v = m.vendorID, let p = m.productID { return "USB 裝置 \(L10n.usbModel(vendorID: v, productID: p))" }
        if let s = m.serial { return "序號 \(L10n.shortSerial(s))" }
        if let c = m.category { return L10n.usbCategory(c) }
        if let v = m.vendorID { return "廠商 \(L10n.usbID(v)) 的裝置" }
        if let p = m.productID { return "產品 \(L10n.usbID(p))" }
        return "未命名規則"
    }

    /// Another rule with the same conditions (name compared case-insensitively), if any.
    static func duplicate(of match: USBMatch, in rules: [USBDeviceRule], excluding id: UUID?) -> USBDeviceRule? {
        let key = normalized(match)
        return rules.first { $0.id != id && normalized($0.match) == key }
    }

    private static func normalized(_ m: USBMatch) -> USBMatch {
        var n = m
        n.productName = m.productName?.lowercased()
        return n
    }

    /// Recent devices (newest first, one row per physical device) this match would select, by the rule
    /// engine's own scoring.
    static func matchingDevices(_ match: USBMatch, in recent: [RecentUSBDevice]) -> [USBDeviceInfo] {
        var seen = Set<String>()
        return USBDeviceLogic.newestFirst(recent).compactMap { r in
            guard USBRuleEngine.score(match, r.device) != nil,
                  seen.insert(USBDeviceLogic.identity(r.device)).inserted else { return nil }
            return r.device
        }
    }
}

/// The rule editor's text fields. `rule()` is nil while a field does not parse or no condition is set.
struct USBRuleForm: Equatable {
    enum Problem: Hashable {
        case badVendorID, badProductID, noCondition
    }

    var id: UUID
    var name: String
    var serial: String
    var vendorID: String
    var productID: String
    var productName: String
    var category: USBDeviceCategory?
    var attach: SoundRef
    var detach: SoundRef
    var volume: Double
    var enabled: Bool

    init(rule: USBDeviceRule) {
        id = rule.id
        name = rule.name
        serial = rule.match.serial ?? ""
        vendorID = rule.match.vendorID.map(L10n.usbID) ?? ""
        productID = rule.match.productID.map(L10n.usbID) ?? ""
        productName = rule.match.productName ?? ""
        category = rule.match.category
        attach = rule.attach
        detach = rule.detach
        volume = rule.volume
        enabled = rule.enabled
    }

    /// The conditions as typed (nil fields for empty or unparsable text).
    var match: USBMatch {
        var m = USBMatch()
        m.serial = Self.trimmed(serial)
        m.vendorID = USBRuleLogic.parseID(vendorID).value
        m.productID = USBRuleLogic.parseID(productID).value
        m.productName = Self.trimmed(productName)
        m.category = category
        return m
    }

    var problems: [Problem] {
        var out: [Problem] = []
        if USBRuleLogic.parseID(vendorID).isInvalid { out.append(.badVendorID) }
        if USBRuleLogic.parseID(productID).isInvalid { out.append(.badProductID) }
        if out.isEmpty, !USBRuleLogic.hasCondition(match) { out.append(.noCondition) }
        return out
    }

    var isValid: Bool { problems.isEmpty }

    /// The rule to store (name filled in from the match when left empty), nil while invalid.
    func rule() -> USBDeviceRule? {
        guard isValid else { return nil }
        var r = USBDeviceRule()
        r.id = id
        r.match = match
        r.name = Self.trimmed(name) ?? USBRuleLogic.derivedName(match)
        r.attach = attach
        r.detach = detach
        r.volume = min(max(volume.isFinite ? volume : 1, 0), 1)
        r.enabled = enabled
        return r
    }

    static func message(_ p: Problem) -> String {
        switch p {
        case .badVendorID: "廠商 ID 要是 1 到 4 位的十六進位數字（例如 0781）。"
        case .badProductID: "產品 ID 要是 1 到 4 位的十六進位數字（例如 5581）。"
        case .noCondition: "至少要設定一個比對條件，否則規則會套用到所有裝置。"
        }
    }

    private static func trimmed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

enum USBDeviceLogic {
    /// "SanDisk Ultra"; vendor name or "未知的 USB 裝置" when the device has no product name.
    static func title(_ d: USBDeviceInfo) -> String {
        if let n = clean(d.productName) { return n }
        if let v = clean(d.vendorName) { return "\(v) 裝置" }
        return "未知的 USB 裝置"
    }

    /// "SanDisk · ID 0781:5581 · 儲存裝置（隨身碟、硬碟）· 序號 4C530001230…".
    static func detail(_ d: USBDeviceInfo) -> String {
        var parts: [String] = []
        if clean(d.productName) != nil, let v = clean(d.vendorName) { parts.append(v) }
        parts.append("ID \(L10n.usbModel(vendorID: d.vendorID, productID: d.productID))")
        if let c = d.category { parts.append(L10n.usbCategory(c)) }
        if let s = clean(d.serial) { parts.append("序號 \(L10n.shortSerial(s))") }
        return parts.joined(separator: " · ")
    }

    /// One key per physical device (entry IDs change on every re-plug).
    static func identity(_ d: USBDeviceInfo) -> String {
        "\(d.vendorID):\(d.productID):\(d.serial ?? ""):\(d.productName ?? "")"
    }

    static func newestFirst(_ recent: [RecentUSBDevice]) -> [RecentUSBDevice] {
        recent.enumerated().sorted { a, b in
            a.element.date != b.element.date ? a.element.date > b.element.date : a.offset > b.offset
        }.map(\.element)
    }

    /// The "最近插入的裝置" list: newest first, one row per physical device (its latest event), at most `limit`.
    static func recentRows(_ recent: [RecentUSBDevice], limit: Int = 8) -> [RecentUSBDevice] {
        var seen = Set<String>()
        return Array(newestFirst(recent).filter { seen.insert(identity($0.device)).inserted }.prefix(limit))
    }

    /// The rule that played for this device, if it still exists.
    static func matchedRule(_ r: RecentUSBDevice, rules: [USBDeviceRule]) -> USBDeviceRule? {
        r.matchedRuleID.flatMap { id in rules.first { $0.id == id } }
    }

    private static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}

// MARK: - Charger

enum ChargerLogic {
    static let wattRange = 1...1000

    /// "96", "96 W", "96w" → 96 (1…1000).
    static func parseWatts(_ text: String) -> FieldValue<Int> {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .empty }
        if t.lowercased().hasSuffix("w") { t = String(t.dropLast()).trimmingCharacters(in: .whitespaces) }
        guard let v = Int(t), wattRange.contains(v) else { return .invalid }
        return .value(v)
    }

    /// Hex ("0xE000400A") or decimal ("3758112778", or the signed form "-536854518" IOPS stores in a CFNumber).
    /// Stored like PowerSourceMonitor.adapterInfo normalises it: the unsigned 32-bit value (0xE000400A).
    static func parseFamilyCode(_ text: String) -> FieldValue<Int> {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .empty }
        if t.lowercased().hasPrefix("0x") {
            let hex = t.dropFirst(2)
            guard (1...8).contains(hex.count), let v = UInt32(hex, radix: 16) else { return .invalid }
            return .value(Int(v))
        }
        guard let v = Int(t), v >= Int(Int32.min), v <= Int(UInt32.max) else { return .invalid }
        return .value(Int(UInt32(truncatingIfNeeded: v)))
    }

    static func hasCondition(_ m: ChargerMatch) -> Bool {
        m.minWatts != nil || m.maxWatts != nil || m.nameContains != nil || m.familyCode != nil
    }

    /// "60–100 W · 名稱含「MagSafe」· 代碼 0xE000400A"; "所有充電器" without conditions.
    static func matchSummary(_ m: ChargerMatch) -> String {
        var parts: [String] = []
        switch (m.minWatts, m.maxWatts) {
        case let (lo?, hi?) where lo == hi: parts.append(L10n.watts(lo))
        case let (lo?, hi?): parts.append("\(lo)–\(hi) W")
        case let (lo?, nil): parts.append("\(lo) W 以上")
        case let (nil, hi?): parts.append("\(hi) W 以下")
        case (nil, nil): break
        }
        if let n = m.nameContains { parts.append("名稱含「\(n)」") }
        if let f = m.familyCode { parts.append("代碼 \(L10n.familyCode(f))") }
        return parts.isEmpty ? "所有充電器" : parts.joined(separator: " · ")
    }

    static func displayName(_ rule: ChargerRule) -> String {
        let name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? derivedName(rule.match) : name
    }

    static func derivedName(_ m: ChargerMatch) -> String {
        if let n = m.nameContains { return n }
        switch (m.minWatts, m.maxWatts) {
        case let (lo?, hi?) where lo == hi: return "\(lo) W 充電器"
        case let (lo?, hi?): return "\(lo)–\(hi) W 充電器"
        case let (lo?, nil): return "\(lo) W 以上的充電器"
        case let (nil, hi?): return "\(hi) W 以下的充電器"
        case (nil, nil): break
        }
        if let f = m.familyCode { return "充電器 \(L10n.familyCode(f))" }
        return "未命名規則"
    }

    /// A rule pre-filled from the charger plugged in now: exact wattage and family code when known (both are
    /// stable per adapter model), else its name. Named after the adapter (else its wattage).
    static func draft(for adapter: PowerAdapterInfo) -> ChargerRule {
        var r = ChargerRule()
        if let w = adapter.watts, w > 0 {
            r.match.minWatts = w
            r.match.maxWatts = w
        }
        if let f = adapter.familyCode, f != 0 { r.match.familyCode = f }
        let name = adapter.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasCondition(r.match), let name, !name.isEmpty { r.match.nameContains = name }
        r.name = name.flatMap { $0.isEmpty ? nil : $0 } ?? derivedName(r.match)
        return r
    }
}

struct ChargerRuleForm: Equatable {
    enum Problem: Hashable {
        case badMinWatts, badMaxWatts, minAboveMax, badFamilyCode, noCondition
    }

    var id: UUID
    var name: String
    var minWatts: String
    var maxWatts: String
    var nameContains: String
    var familyCode: String
    var connect: SoundRef
    var disconnect: SoundRef
    var volume: Double
    var enabled: Bool

    init(rule: ChargerRule) {
        id = rule.id
        name = rule.name
        minWatts = rule.match.minWatts.map(String.init) ?? ""
        maxWatts = rule.match.maxWatts.map(String.init) ?? ""
        nameContains = rule.match.nameContains ?? ""
        familyCode = rule.match.familyCode.map(L10n.familyCode) ?? ""
        connect = rule.connect
        disconnect = rule.disconnect
        volume = rule.volume
        enabled = rule.enabled
    }

    var match: ChargerMatch {
        var m = ChargerMatch()
        m.minWatts = ChargerLogic.parseWatts(minWatts).value
        m.maxWatts = ChargerLogic.parseWatts(maxWatts).value
        let n = nameContains.trimmingCharacters(in: .whitespacesAndNewlines)
        m.nameContains = n.isEmpty ? nil : n
        m.familyCode = ChargerLogic.parseFamilyCode(familyCode).value
        return m
    }

    var problems: [Problem] {
        var out: [Problem] = []
        if ChargerLogic.parseWatts(minWatts).isInvalid { out.append(.badMinWatts) }
        if ChargerLogic.parseWatts(maxWatts).isInvalid { out.append(.badMaxWatts) }
        if let lo = match.minWatts, let hi = match.maxWatts, lo > hi { out.append(.minAboveMax) }
        if ChargerLogic.parseFamilyCode(familyCode).isInvalid { out.append(.badFamilyCode) }
        if out.isEmpty, !ChargerLogic.hasCondition(match) { out.append(.noCondition) }
        return out
    }

    var isValid: Bool { problems.isEmpty }

    func rule() -> ChargerRule? {
        guard isValid else { return nil }
        var r = ChargerRule()
        r.id = id
        r.match = match
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        r.name = n.isEmpty ? ChargerLogic.derivedName(match) : n
        r.connect = connect
        r.disconnect = disconnect
        r.volume = min(max(volume.isFinite ? volume : 1, 0), 1)
        r.enabled = enabled
        return r
    }

    static func message(_ p: Problem) -> String {
        switch p {
        case .badMinWatts: "最低瓦數要是 1 到 1000 的整數。"
        case .badMaxWatts: "最高瓦數要是 1 到 1000 的整數。"
        case .minAboveMax: "最低瓦數不能大於最高瓦數。"
        case .badFamilyCode: "充電器代碼要是十進位整數，或 0x 開頭的十六進位（例如 0xE000400A）。"
        case .noCondition: "至少要設定一個比對條件，否則規則會套用到所有充電器。"
        }
    }
}

// MARK: - Lid

enum LidUILogic {
    /// Smallest distance the two trigger sliders keep (sanitized() needs open < close).
    static let triggerGap = 2.0
    static let triggerStep = 1.0
    static let closeTriggerRange: ClosedRange<Double> =
        (SettingsLimits.lidTriggerAngle.lowerBound + triggerGap)...SettingsLimits.lidTriggerAngle.upperBound
    static let openTriggerRange: ClosedRange<Double> =
        SettingsLimits.lidTriggerAngle.lowerBound...(SettingsLimits.lidTriggerAngle.upperBound - triggerGap)

    /// Sets the close trigger (whole degrees); pushes the open trigger down to stay below it.
    static func setCloseTrigger(_ value: Double, in lid: inout LidModeSettings) {
        let close = SliderMath.quantize(value, step: triggerStep, in: closeTriggerRange)
        lid.closeTriggerAngle = close
        if lid.openTriggerAngle > close - triggerGap {
            lid.openTriggerAngle = max(openTriggerRange.lowerBound, close - triggerGap)
        }
    }

    /// Sets the open trigger (whole degrees); pushes the close trigger up to stay above it.
    static func setOpenTrigger(_ value: Double, in lid: inout LidModeSettings) {
        let open = SliderMath.quantize(value, step: triggerStep, in: openTriggerRange)
        lid.openTriggerAngle = open
        if lid.closeTriggerAngle < open + triggerGap {
            lid.closeTriggerAngle = min(closeTriggerRange.upperBound, open + triggerGap)
        }
    }

    /// False only when the Mac has no lid angle sensor (the lid features are hidden then).
    static func sensorAvailable(_ s: LidServiceState) -> Bool { s != .unavailable }

    static func isPolling(_ s: LidServiceState) -> Bool {
        if case .polling = s { return true }
        return false
    }

    /// Packs the creak picker lists: those with a lid.creak loop, plus the selected one.
    static func creakPacks(_ packs: [PackSummary], current: String) -> [PackSummary] {
        packs.filter { $0.keys.contains(EventKey.lidCreak) || $0.id == current }.sorted(by: PackListLogic.pickerOrder)
    }

    /// Why the lid sensor is (not) reading, for the 目前角度 section (and the whole 蓋子 tab without a sensor).
    static func sensorNote(_ s: LidServiceState, anyLidFeature: Bool) -> String? {
        switch s {
        case .stopped:
            anyLidFeature ? "感測器正在啟動，或系統睡眠中。" : "沒有功能用到蓋子角度時，感測器會關閉以節省電力。打開上面任一個功能，或在「一般」把選單列設成顯示蓋子角度，就會開始讀取。"
        case .unavailable:
            "這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），蓋子相關功能無法使用。"
        case .failed:
            "暫時讀不到角度（例如剛從睡眠喚醒），會自動重試。"
        case .polling:
            nil
        }
    }

    /// Any setting that keeps the lid sensor reading (EnergyPolicy.lid, the parts the UI knows about).
    static func anyLidFeature(_ s: SlapperSettings) -> Bool {
        s.lid.creakEnabled || s.lid.openCloseEnabled || s.general.menuBarDisplay == .lidAngle || s.lidEffects.enabled
            || (s.slap.enabled && s.advanced.lidMotionGuard)
    }
}

// MARK: - Advanced (plug jolt)

enum PlugJoltLogic {
    static let suppressionStep = 0.1
    static let lookaheadStep = 0.01

    /// "1.5 秒"; "關閉" at 0.
    static func suppressionText(_ s: Double) -> String { s <= 0.0005 ? "關閉" : L10n.cooldown(s) }

    /// "120 毫秒"; "關閉" at 0.
    static func lookaheadText(_ s: Double) -> String { s <= 0.0005 ? "關閉" : "\(Int((s * 1000).rounded())) 毫秒" }
}
