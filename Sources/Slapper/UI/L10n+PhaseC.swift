// L10n+PhaseC.swift — labels and formatters of the 防盜, 暈車輔助 and 畫面效果 tabs, their menu rows and the
// permission rows. Pure functions, so they can be checked without opening a window.
import Foundation
import SlapCore

extension L10n {
    // MARK: Durations

    /// 開始前等待 / alarm time choices: "立刻", "5 秒", "1 分鐘", "1 分 30 秒", "2 分鐘".
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "—" }
        let s = Int(seconds.rounded())
        if s <= 0 { return "立刻" }
        if s < 60 { return "\(s) 秒" }
        let m = s / 60, rest = s % 60
        return rest == 0 ? "\(m) 分鐘" : "\(m) 分 \(rest) 秒"
    }

    /// "1.5 秒", "2 秒" (selfie interval).
    static func shortSeconds(_ v: Double) -> String {
        guard v.isFinite else { return "— 秒" }
        let tenths = (v * 10).rounded() / 10
        return abs(tenths - tenths.rounded()) < 1e-9 ? "\(Int(tenths)) 秒" : String(format: "%.1f 秒", tenths)
    }

    // MARK: Anti-Theft

    static func antiTheftPhase(_ p: AntiTheftPhase) -> String {
        switch p {
        case .disabled: "關閉"
        case .idle: "待命中"
        case .arming: "倒數中"
        case .armed: "警戒中"
        case .alarming: "警報中"
        }
    }

    /// One status line under the 防盜模式 switch (settings and menu panel).
    static func antiTheftStatus(phase: AntiTheftPhase, level: Int, settings: AntiTheftSettings) -> String {
        switch phase {
        case .disabled:
            return "鎖定螢幕後有人動電腦就響警笛"
        case .idle:
            guard settings.armOnLock else { return "待命中：按「立即開始警戒」才會開始" }
            return settings.armingDelay < 0.5 ? "待命中：鎖定螢幕就開始警戒" : "待命中：鎖定螢幕 \(duration(settings.armingDelay))後開始警戒"
        case .arming:
            return settings.armingDelay < 0.5 ? "正在開始警戒…" : "倒數中：\(duration(settings.armingDelay))後開始警戒"
        case .armed:
            return "警戒中：有人動電腦就會響"
        case .alarming:
            return level > 0 ? "警報中！第 \(level) 級" : "警報中！"
        }
    }

    static func siren(_ s: AlarmSiren, builtInPack: Bool = true) -> String {
        switch s {
        case .siren1: builtInPack ? "警笛 1：警車警笛" : "警笛 1"
        case .siren2: builtInPack ? "警笛 2：警鈴" : "警笛 2"
        case .siren3: builtInPack ? "警笛 3：汽車防盜器" : "警笛 3"
        case .voicePack: "用拍打音效包的聲音"
        }
    }

    /// Bucketed word for the anti-theft sensitivity slider (1 = most sensitive).
    static func tamperSensitivity(_ s: Double) -> String {
        guard s.isFinite else { return "—" }
        switch s {
        case ..<0.2: return "很遲鈍"
        case ..<0.4: return "遲鈍"
        case ..<0.6: return "適中"
        case ..<0.8: return "敏感"
        default: return "很敏感"
        }
    }

    /// "適中 · 約 0.07 g 或傾斜 7°".
    static func tamperReadout(_ s: Double) -> String {
        let t = AntiTheftUILogic.tamperThresholds(sensitivity: s)
        return "\(tamperSensitivity(s)) · 約 \(thresholdG(t.linearG)) 或傾斜 \(Int(t.tiltDegrees.rounded()))°"
    }

    static func photoCount(_ n: Int) -> String { "\(n) 張" }

    static func cameraStatus(_ p: PermissionStatus) -> String {
        switch p {
        case .granted: "已允許使用相機"
        case .denied: "沒有相機權限"
        case .unknown, .notNeeded: "還沒有允許使用相機"
        }
    }

    // MARK: Motion Cues

    static func motionCueLook(_ l: MotionCueLook) -> String {
        switch l {
        case .lava: "熔岩"
        case .ice: "冰晶"
        case .beacon: "信標"
        case .simple: "簡約"
        }
    }

    /// The look's original (English) name. Kept for logs and older callers; the cards no longer show it.
    static func motionCueLookEnglish(_ l: MotionCueLook) -> String {
        switch l {
        case .lava: "Lava"
        case .ice: "Ice"
        case .beacon: "Beacon"
        case .simple: "Simple"
        }
    }

    static func motionCueLookDescription(_ l: MotionCueLook) -> String {
        switch l {
        case .lava: "暖色發光的熔岩球，裡面有一點火光。"
        case .ice: "冷藍色的冰球，帶細緻的結晶紋路。"
        case .beacon: "發光的透鏡，光束指向移動的方向。"
        case .simple: "和底下畫面反相的高對比圓點（需要螢幕錄製權限）。"
        }
    }

    static func motionCueSensitivity(_ s: MotionCueSensitivity) -> String {
        switch s {
        case .gentle: "溫和"
        case .balanced: "平衡"
        case .responsive: "靈敏"
        }
    }

    /// Plain words only (the multiplier stays in the code: MotionCueSensitivity.multiplier).
    static func motionCueSensitivityDescription(_ s: MotionCueSensitivity) -> String {
        switch s {
        case .gentle: return "圓點只在明顯加速、煞車、轉彎時才移動。"
        case .balanced: return "大部分路況的建議值。"
        case .responsive: return "輕微的晃動也會讓圓點移動。"
        }
    }

    /// "42 pt".
    static func points(_ v: Double) -> String {
        guard v.isFinite else { return "— pt" }
        return "\(Int(v.rounded())) pt"
    }

    static func dotsPerSide(_ n: Int) -> String { "每側 \(n) 顆" }

    // MARK: Lid Effects

    static func lidEffectStyle(_ s: LidEffectStyle) -> String {
        switch s {
        case .none: "無"
        case .drift: "流動"
        case .dusk: "暮色"
        case .mist: "薄霧"
        }
    }

    /// The style's original (English) name ("Drift"), nil for none. Kept for logs; the cards no longer show it.
    static func lidEffectStyleEnglish(_ s: LidEffectStyle) -> String? {
        switch s {
        case .none: nil
        case .drift: "Drift"
        case .dusk: "Dusk"
        case .mist: "Mist"
        }
    }

    static func lidEffectStyleDescription(_ s: LidEffectStyle) -> String {
        switch s {
        case .none: "沒有畫面效果。"
        case .drift: "慢慢往後倒，稍微變模糊。"
        case .dusk: "倒得最多，也最暗。"
        case .mist: "倒得最少，但最模糊。"
        }
    }

    static func lidEffectCustomization(_ c: LidEffectCustomization) -> String {
        switch c {
        case .defaults: "預設"
        case .custom: "自訂"
        }
    }

    /// Custom multiplier readout ("100%", "150%").
    static func multiplier(_ v: Double) -> String { percent(v) }

    // MARK: Permissions

    static func screenRecordingStatus(_ state: PermissionUILogic.State) -> String {
        switch state {
        case .notNeeded: "不需要"
        case .granted: "已允許螢幕錄製"
        case .ask: "還沒有允許螢幕錄製"
        case .denied: "沒有螢幕錄製權限"
        }
    }
}
