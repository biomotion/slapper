// Strings.swift — user-facing text (Traditional Chinese, Taiwan) and small display formatters.
// v2 labels and formatters for the settings / onboarding views live in UI/L10n+V2.swift.
import AppKit
import Foundation
import SlapCore
@preconcurrency import SlapHardware

enum L10n {
    static func tier(_ t: ImpactTier) -> String {
        switch t {
        case .tap: "輕拍"
        case .slap: "拍打"
        case .punch: "重擊"
        }
    }

    /// The 觸發力道 readout: how hard a slap must be at this preset (veryHigh sensitivity = the lightest touch).
    static func sensitivity(_ p: SensitivityPreset) -> String {
        switch p {
        case .veryHigh: "很輕"
        case .high: "輕"
        case .medium: "中等"
        case .low: "用力"
        case .veryLow: "很用力"
        }
    }

    /// Plain sensor status (no rates, no error codes: the raw reason only goes to the log).
    static func sensorStatus(_ s: AccelState, enabled: Bool) -> String {
        switch s {
        case .stopped: "已關閉"
        case .starting: "啟動中…"
        case .streaming: "運作中"
        case .stalled: "沒有回應，重新喚醒中…"
        case .failed: "讀不到感測器"
        }
    }

    /// The 觸發力道 readout for a slider position: the label of the nearest preset anchor (0 / 0.25 / 0.5 / 0.75 / 1).
    static func sensitivity(slider s: Double) -> String {
        sensitivity(OnboardingFlow.nearestPreset(slider: s))
    }

    /// Gate, cooldown and arbiter reasons come from SlapCore as short English phrases ("typing", "own playback",
    /// "lid moving", "cooldown", "plug jolt", "spacing", "arbiter window", "alarm", "asleep"); map the known
    /// ones, keep anything else verbatim.
    static func rejectReason(_ raw: String) -> String {
        let r = raw.lowercased()
        if r.contains("cooldown") { return "冷卻時間內" }
        if r.contains("typing") || r.contains("keyboard") || r.contains("trackpad") || r.contains("hid") {
            return "正在打字或使用觸控板"
        }
        if r.contains("playback") || r.contains("own sound") || r.contains("speaker") { return "正在播放音效" }
        if r.contains("lid moving") || r.contains("lid motion") { return "正在開闔蓋子" }
        if r.contains("plug jolt") || r.contains("plug") { return "剛插線或拔線" }
        if r.contains("arbiter window") || r.contains("spacing") { return "和其他音效太接近" }
        if r.contains("alarm") { return "防盜警報中" }
        if r.contains("asleep") || r.contains("sleep") { return "系統睡眠中" }
        return raw
    }

    /// 0.3 → "0.3 秒", 0.75 → "0.75 秒", 1 → "1 秒".
    static func seconds(_ v: Double) -> String { String(format: "%g 秒", v) }

    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

    static func g(_ v: Double) -> String { String(format: "%.2f g", v) }

    static func clock(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_TW")
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    /// "拍打 · 12:22:58" (the peak in g stays in the log and in Settings › 拍打 › 進階).
    static func impact(_ s: ImpactSummary?) -> String {
        guard let s else { return "—" }
        return "\(tier(s.tier)) · \(clock(s.date))"
    }

    /// "略過：正在打字或使用觸控板（12:22:58）".
    static func reject(_ r: RejectSummary, prefix: Bool = true) -> String {
        (prefix ? "略過：" : "") + "\(rejectReason(r.reason))（\(clock(r.date))）"
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "開發版"
        let build = info["CFBundleVersion"] as? String ?? "—"
        return "\(short)（\(build)）"
    }
}

/// SF Symbol names checked at runtime, so a missing symbol can never leave an empty menu-bar item.
@MainActor
enum Symbols {
    private static var known: [String: Bool] = [:]

    static func resolved(_ name: String, fallback: String = "hand.raised") -> String {
        exists(name) ? name : fallback
    }

    static func exists(_ name: String) -> Bool {
        if let hit = known[name] { return hit }
        let ok = !name.isEmpty && NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        known[name] = ok
        return ok
    }
}
