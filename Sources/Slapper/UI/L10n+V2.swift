// L10n+V2.swift — v2 labels (play modes, pack categories, menu-bar display, intents, notices) and display
// formatters used by the settings, menu panel and onboarding views. Pure functions (no SwiftUI state), so
// they can be checked without opening a window. Wording follows the glossary in docs/FEATURES.md.
import Foundation
import SlapCore

extension L10n {
    // MARK: Numbers

    /// Cooldown slider readout: one decimal unless the value needs two ("1.0 秒", "0.35 秒", "3.0 秒").
    static func cooldown(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "— 秒" }
        let tenths = (seconds * 10).rounded() / 10
        let format = abs(seconds - tenths) < 0.0005 ? "%.1f 秒" : "%.2f 秒"
        return String(format: format, seconds)
    }

    /// Threshold readout next to the sensitivity slider: 2 decimals from 0.1 g, 3 below ("0.25 g", "0.020 g").
    static func thresholdG(_ g: Double) -> String {
        guard g.isFinite else { return "— g" }
        return String(format: abs(g) < 0.1 ? "%.3f g" : "%.2f g", g)
    }

    /// Integer with thousands separators ("1,234,567"), independent of the user's locale.
    static func count(_ n: Int) -> String {
        let digits = String(n.magnitude)
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0, (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return n < 0 ? "-" + out : out
    }

    /// Decimal byte sizes as Finder shows them ("0 B", "980 B", "12.3 KB", "4.5 MB", "1.2 GB").
    static func bytes(_ n: Int) -> String {
        let v = Double(max(0, n))
        if v < 1000 { return "\(Int(v)) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = v / 1000
        var unit = 0
        while value >= 999.95, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return String(format: "%.1f %@", value, units[unit])
    }

    /// Hinge angle ("104°"); rounds to whole degrees.
    static func angle(_ degrees: Double) -> String {
        guard degrees.isFinite else { return "—°" }
        return "\(Int(degrees.rounded()))°"
    }

    /// Lifetime and session counters on one line ("總計 1,234 次 · 本次 12 次").
    static func slapCounts(lifetime: Int, session: Int) -> String {
        "總計 \(count(lifetime)) 次 · 本次 \(count(session)) 次"
    }

    /// The 歸零 confirmation (menu panel, 一般 tab).
    static func counterResetQuestion(lifetime: Int) -> String {
        "總計 \(count(lifetime)) 次的拍打次數和本次啟動的次數都會歸零。這個動作無法復原。"
    }

    /// Pack clip count ("1 個音效", "20 個音效").
    static func clipCount(_ n: Int) -> String { "\(n) 個音效" }

    /// The preset a slider position sits on exactly (± 0.005); nil between anchors.
    static func presetAnchor(slider s: Double) -> SensitivityPreset? {
        SensitivityPreset.allCases.first { abs($0.sliderPosition - s) < 0.005 }
    }

    // MARK: Enums

    static func playMode(_ m: PlayMode) -> String {
        switch m {
        case .random: "隨機"
        case .tiered: "輕重分組"
        case .forceOrdered: "越用力越激烈"
        case .escalation: "連拍升級"
        case .combo: "連擊"
        }
    }

    static func playModeDescription(_ m: PlayMode) -> String {
        switch m {
        case .random: "每次隨機挑一個聲音，不會連續重複。"
        case .tiered: "輕拍、拍打、重擊各用一組聲音。"
        case .forceOrdered: "拍得越用力，挑越激烈的聲音。"
        case .escalation: "連續拍打會一路升級，停手後慢慢降回來。"
        case .combo: "格鬥遊戲風格：打擊音效加上連擊播報員。"
        }
    }

    static func packCategory(_ c: PackCategory) -> String {
        switch c {
        case .voice: "語音"
        case .effect: "音效"
        case .event: "事件"
        case .combo: "連擊"
        case .alarm: "警報"
        case .custom: "自訂"
        }
    }

    static func packSource(_ s: PackSource) -> String {
        switch s {
        case .builtIn: "內建"
        case .user: "匯入"
        case .development: "開發"
        }
    }

    static func menuBarDisplay(_ d: MenuBarDisplay) -> String {
        switch d {
        case .slapCount: "拍打次數"
        case .lidAngle: "蓋子角度"
        case .iconOnly: "只顯示圖示"
        }
    }

    static func detectorEngine(_ e: DetectorEngine) -> String {
        switch e {
        case .jerk: "標準（建議）"
        case .vote: "投票式（實驗性）"
        }
    }

    static func detectorEngineDescription(_ e: DetectorEngine) -> String {
        switch e {
        case .jerk: "建議使用。打字、敲桌子比較不容易誤觸。"
        case .vote: "另一種偵測方式（和 SlapMac 相同），比較敏感，也比較容易誤觸。換了之後請重新試拍，再調整「觸發力道」。"
        }
    }

    static func intent(_ i: OnboardingIntent) -> String {
        switch i {
        case .slap: "拍打"
        case .antiTheft: "防盜"
        case .both: "兩者都要"
        }
    }

    static func intentDescription(_ i: OnboardingIntent) -> String {
        switch i {
        case .slap: "拍一下 MacBook，它就會叫。"
        case .antiTheft: "鎖定螢幕後，有人動你的電腦就大聲警告。"
        case .both: "全都要——你這個貪心的天才。"
        }
    }

    static func noticeAction(_ a: NoticeAction) -> String {
        switch a {
        case .openScreenRecordingSettings: "打開螢幕錄製設定"
        case .openLoginItemsSettings: "打開登入項目設定"
        case .repairKeepAwake: "還原睡眠設定"
        case .showPacksSettings: "打開音效包設定"
        case .openLogFolder: "打開記錄檔資料夾"
        case .showAntiTheftSettings: "打開防盜設定"
        }
    }

    static func onboardingProgress(_ page: OnboardingPage) -> String {
        "第 \(page.rawValue + 1) 步，共 \(OnboardingPage.allCases.count) 步"
    }
}
