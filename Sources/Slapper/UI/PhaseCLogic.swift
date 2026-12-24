// PhaseCLogic.swift — the decisions the Phase C views make (防盜, 暈車輔助, 畫面效果, permissions), as pure functions
// on settings / live values, plus the preview math of the Lid Effects card and the Motion Cues band preview.
// Views stay thin; these are what the UI checks exercise.
import Foundation
import QuartzCore
import SlapCore

// MARK: - Anti-Theft

enum AntiTheftUILogic {
    /// Arming-delay picker (ARCHITECTURE.md §5.7: 0 / 5 / 10 / 30 / 60 s).
    static let armingDelayChoices: [Double] = [0, 5, 10, 30, 60]
    /// Max alarm time picker (SettingsLimits.maxAlarmSeconds is 10…600 s).
    static let maxAlarmChoices: [Double] = [30, 60, 120, 300, 600]
    static let selfieIntervalStep = 0.5
    /// The shipped siren pack (AntiTheftSettings.sirenPackID's default).
    static let builtInSirenPackID = AntiTheftSettings().sirenPackID
    static let sensitivityStep = 0.01

    /// `base` plus `current` (when it is a legal value not in the list), sorted, so a stored value never leaves
    /// the picker without a tag.
    static func choices(_ base: [Double], including current: Double, in range: ClosedRange<Double>) -> [Double] {
        var values = base.filter { range.contains($0) }
        if current.isFinite, range.contains(current), !values.contains(where: { abs($0 - current) < 1e-9 }) {
            values.append(current)
        }
        return values.sorted()
    }

    static func armingDelayChoices(current: Double) -> [Double] {
        choices(armingDelayChoices, including: current, in: SettingsLimits.armingDelay)
    }

    static func maxAlarmChoices(current: Double) -> [Double] {
        choices(maxAlarmChoices, including: current, in: SettingsLimits.maxAlarmSeconds)
    }

    /// 「立即開始警戒」: only from idle (mode on, not armed yet).
    static func canArmNow(_ phase: AntiTheftPhase) -> Bool { phase == .idle }

    /// 「解除警戒…」 (Touch ID / password): while arming, armed or alarming.
    static func canDisarm(_ phase: AntiTheftPhase) -> Bool {
        phase == .arming || phase == .armed || phase == .alarming
    }

    /// The tamper thresholds a sensitivity means, as documented on TamperConfig(sensitivity:): geometric from
    /// 0.25 g / 20° (sensitivity 0) to 0.02 g / 3° (sensitivity 1). Display only.
    static func tamperThresholds(sensitivity: Double) -> (linearG: Double, tiltDegrees: Double) {
        let s = sensitivity.isFinite ? min(max(sensitivity, 0), 1) : 0.5
        return (0.25 * pow(0.02 / 0.25, s), 20 * pow(3.0 / 20.0, s))
    }

    /// Packs offered for the siren loops: those with an alarm.siren* group, plus the selected one.
    static func sirenPacks(_ packs: [PackSummary], current: String) -> [PackSummary] {
        packs.filter { p in p.id == current || p.keys.contains { $0.hasPrefix("alarm.siren") } }
            .sorted(by: PackListLogic.pickerOrder)
    }

    /// Packs offered for 「用拍打音效包的聲音」: the slap-capable ones, plus the selected one.
    static func voicePacks(_ packs: [PackSummary], current: String) -> [PackSummary] {
        packs.filter { $0.id == current || PackListLogic.isSlapCapable($0) }.sorted(by: PackListLogic.pickerOrder)
    }

    /// The siren's group key ("alarm.siren2"), nil for the voice-pack siren.
    static func sirenKey(_ siren: AlarmSiren) -> String? {
        switch siren {
        case .siren1: EventKey.alarmSiren(1)
        case .siren2: EventKey.alarmSiren(2)
        case .siren3: EventKey.alarmSiren(3)
        case .voicePack: nil
        }
    }

    /// Shown under the siren picker when the chosen pack lacks the chosen siren (the resolver then falls back to
    /// the built-in alarm pack's loop); nil when it is there or the pack is unknown.
    static func sirenFallbackNote(siren: AlarmSiren, pack: PackSummary?) -> String? {
        guard let key = sirenKey(siren), let pack, pack.id != builtInSirenPackID else { return nil }
        guard !pack.keys.contains(key) else { return nil }
        return "「\(pack.name)」沒有「\(L10n.eventKey(key))」，會改用內建「防盜警報」的同一種警笛。"
    }

    enum WallpaperChoice: Equatable {
        /// Our generated alarm picture (WallpaperSwapper / AlarmWallpaperArt: "ALARM ACTIVE · 請勿移動").
        case generated
        case custom(URL)
        /// A custom path that no longer exists (the generated image is used instead).
        case missing(String)
    }

    static func wallpaper(path: String?, fileExists: (String) -> Bool) -> WallpaperChoice {
        guard let path, !path.trimmingCharacters(in: .whitespaces).isEmpty else { return .generated }
        return fileExists(path) ? .custom(URL(fileURLWithPath: path)) : .missing(path)
    }

    /// Turning 入侵者自拍 on asks for the camera unless it is already granted (or known denied: then the
    /// settings pane is offered instead, since macOS does not prompt twice).
    static func shouldRequestCamera(turningOn: Bool, status: PermissionStatus) -> Bool {
        turningOn && (status == .unknown || status == .notNeeded)
    }

    /// Warning under the selfie switch, nil when nothing is wrong.
    static func cameraWarning(selfieEnabled: Bool, status: PermissionStatus) -> String? {
        guard selfieEnabled else { return nil }
        switch status {
        case .granted: return nil
        case .denied: return "Slapper 沒有相機權限，被觸發時不會拍照（警報照常）。請到系統設定允許後再試。"
        case .unknown, .notNeeded: return "還沒有允許使用相機。按「允許使用相機」，macOS 會詢問一次。"
        }
    }

    /// 「闔上蓋子時也不睡眠（實驗性）」 can be switched on only with Anti-Theft Mode on (switching it off always works).
    static func keepAwakeSwitchEnabled(antiTheftEnabled: Bool, keepAwakeOn: Bool) -> Bool {
        antiTheftEnabled || keepAwakeOn
    }

    /// 測試拍照 needs 入侵者自拍 on, the camera allowed, and no test or alarm running.
    static func canTestSelfie(selfieEnabled: Bool, camera: PermissionStatus, test: SelfieTestState, phase: AntiTheftPhase) -> Bool {
        selfieEnabled && camera == .granted && test != .running && phase != .alarming
    }

    /// The line under 測試拍照.
    static func selfieTestText(_ state: SelfieTestState) -> String? {
        switch state {
        case .idle: return nil
        case .running: return "拍照中…"
        case .saved(let url): return "已存成 \(url.lastPathComponent)"
        case .failed(let why): return why
        }
    }

    /// The keep-awake status line under its switch. The switch is on only while the guard the admin prompt started
    /// runs (C-app: the approval lasts until the switch or Anti-Theft Mode is turned off, or Slapper quits).
    static func keepAwakeStatus(enabled: Bool, active: Bool, phase: AntiTheftPhase) -> String {
        if active {
            return phase == .armed || phase == .alarming
                ? "闔蓋不睡生效中：闔上蓋子 Mac 也不會睡眠，防盜繼續偵測。"
                : "闔蓋不睡生效中：闔上蓋子 Mac 也不會睡眠。"
        }
        guard enabled else { return "關閉：闔上蓋子時 Mac 照常睡眠，防盜也會跟著停止偵測。" }
        return "已打開，但目前沒有生效，闔上蓋子會照常睡眠。"
    }

    // MARK: UX pass (switches added with settings.v2's new fields)

    /// The trigger switches (移動電腦、開闔蓋子、拔掉充電器、插拔 USB) cannot change while arming, armed or alarming:
    /// a thief at an unlocked, armed Mac must not be able to silence it from Settings.
    static func triggersLocked(_ phase: AntiTheftPhase) -> Bool { canDisarm(phase) }

    /// No source can trigger the alarm: motion, charger and USB off, and the lid off (or no lid angle sensor).
    static func noTriggers(_ s: AntiTheftSettings, lidAvailable: Bool) -> Bool {
        !s.motionTriggers && !(s.lidTriggers && lidAvailable) && !s.powerUnplugTriggers && !s.usbTriggers
    }

    static let noTriggersWarning = "目前所有觸發方式都關閉，警戒時不會響。請到「進階 › 觸發方式」打開至少一個。"

    static let triggersLockedNote = "警戒中不能修改，請先解除警戒。"

    /// The line under the main switch while Anti-Theft Mode is off: what turning it on will do. With the shipped
    /// settings it is 「打開後的預設：鎖定螢幕 10 秒後開始警戒、鎖定畫面換成警報桌布、警報時調大系統音量。打開後都可以調整。」;
    /// settings the user already changed are described as they are (never a default that no longer applies).
    static func whenOnSummary(_ s: AntiTheftSettings) -> String {
        let d = AntiTheftSettings()
        let isDefault = s.armOnLock == d.armOnLock && abs(s.armingDelay - d.armingDelay) < 1e-9
            && s.swapWallpaper == d.swapWallpaper && s.overrideSystemVolume == d.overrideSystemVolume
        var parts: [String] = []
        if s.armOnLock {
            parts.append(s.armingDelay < 0.5 ? "鎖定螢幕就開始警戒" : "鎖定螢幕 \(L10n.duration(s.armingDelay))後開始警戒")
        } else {
            parts.append("按「立即開始警戒」才會開始")
        }
        if s.swapWallpaper { parts.append("鎖定畫面換成警報桌布") }
        if s.overrideSystemVolume { parts.append("警報時調大系統音量") }
        return (isDefault ? "打開後的預設：" : "打開後：") + parts.joined(separator: "、") + "。打開後都可以調整。"
    }

    /// Whether iCloud Drive is set up, for the 「同時複製到 iCloud 雲碟」 note: a read-only look at whether
    /// ~/Library/Mobile Documents/com~apple~CloudDocs is a folder (SLAPPER_ICLOUD_DIR replaces it). Nil = not
    /// checked: an automated run (SLAPPER_SAFE_MODE, SLAPPER_SELFIE_DRY_RUN or SLAPPER_INTRUDER_DIR without
    /// SLAPPER_ICLOUD_DIR), which never touches the real iCloud Drive (IntruderPhotoStore uses the same rule).
    static func iCloudDriveFound(environment: [String: String], home: URL,
                                 isDirectory: (URL) -> Bool = AntiTheftUILogic.isDirectory) -> Bool? {
        func flag(_ key: String) -> Bool {
            guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty
            else { return false }
            return !["0", "false", "no", "off"].contains(v)
        }
        func path(_ key: String) -> String? {
            guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return (v as NSString).expandingTildeInPath
        }
        if let override = path("SLAPPER_ICLOUD_DIR") { return isDirectory(URL(fileURLWithPath: override, isDirectory: true)) }
        if flag("SLAPPER_SAFE_MODE") || flag("SLAPPER_SELFIE_DRY_RUN") || path("SLAPPER_INTRUDER_DIR") != nil { return nil }
        let root = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return isDirectory(root)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static let iCloudMissingNote = "找不到 iCloud 雲碟，照片只會存在這台 Mac。"
}

// MARK: - Motion Cues

enum MotionCuesUILogic {
    static let sizeStep = 1.0
    static let unitStep = 0.05
    static let sizeRange = SettingsLimits.motionCueSize
    static let dotsRange = SettingsLimits.motionCueDotsPerSide

    static func needsScreenRecording(_ look: MotionCueLook) -> Bool { look == .simple }

    /// Everything but the main switch is at its default (Reset would change nothing).
    static func isDefault(_ m: MotionCuesSettings) -> Bool {
        var d = MotionCuesSettings()
        d.enabled = m.enabled
        return m == d
    }

    /// Why the cues do not show right now although the switch is on; nil when nothing stops them.
    static func pausedNote(settings: SlapperSettings, lowPowerMode: Bool, lidClosed: Bool) -> String? {
        guard settings.motionCues.enabled else { return nil }
        if lidClosed { return "暫停中：蓋子闔著。圓點只顯示在內建螢幕上，打開蓋子就會恢復。" }
        if lowPowerMode && !settings.motionCues.runInLowPowerMode {
            return "暫停中：低耗電模式開著。要照常使用，請打開「進階 › 低耗電模式時照常運作」。"
        }
        return nil
    }

    /// The Simple look shows nothing without Screen Recording (the other looks need nothing).
    static func simpleBlocked(_ m: MotionCuesSettings, screenRecording: PermissionStatus) -> Bool {
        m.enabled && m.look == .simple && screenRecording != .granted
    }
}

// MARK: - Lid Effects

enum LidEffectsUILogic {
    static let multiplierStep = 0.05
    static let multiplierRange = SettingsLimits.lidEffectsMultiplier
    static let engageStep = 1.0
    static let engageRange = SettingsLimits.lidEffectsEngageAngle
    /// The preview card's angle slider (closed … fully open).
    static let previewAngleRange: ClosedRange<Double> = 0...130
    /// Where the drag slider starts when the lid angle is unknown (part-way closed, so the effect shows).
    static let defaultPreviewAngle = 60.0

    /// The styles listed as cards (the legacy None is not offered: the main switch turns the effect off).
    static let cardStyles: [LidEffectStyle] = [.drift, .dusk, .mist]

    /// The effective look: the style's built-in constants, times the custom multipliers in Custom mode.
    static func effectiveParams(_ s: LidEffectsSettings, style: LidEffectStyle? = nil) -> LidEffectStyleParams? {
        guard var p = LidEffectStyleParams.builtIn(style ?? s.style) else { return nil }
        if s.customization == .custom {
            p.maxTiltDegrees *= s.custom.tilt
            p.blurStrength *= s.custom.blur
            p.maxShade *= s.custom.shade
        }
        return p
    }

    /// Why folding does not show right now although the switch is on; nil when nothing stops it.
    static func pausedNote(settings: SlapperSettings, lowPowerMode: Bool) -> String? {
        guard settings.lidEffects.enabled else { return nil }
        if settings.lidEffects.style == .none { return "暫停中：還沒有選樣式。" }
        if settings.motionCues.enabled { return "暫停中：暈車輔助開著（兩者不能同時使用）。關掉暈車輔助就會恢復。" }
        if lowPowerMode && !settings.lidEffects.runInLowPowerMode {
            return "暫停中：低耗電模式開著。要照常使用，請打開「進階 › 低耗電模式時照常運作」。"
        }
        return nil
    }
}

// MARK: - Permissions

enum PermissionUILogic {
    enum State: Equatable { case notNeeded, granted, ask, denied }

    /// Screen Recording is needed by Lid Effects (a visual style) and by the Simple Motion Cues look.
    static func screenRecordingNeeded(_ s: SlapperSettings) -> Bool {
        (s.lidEffects.enabled && s.lidEffects.style != .none) || (s.motionCues.enabled && s.motionCues.look == .simple)
    }

    /// The row to show: status .notNeeded / .unknown while needed means "not asked yet".
    static func screenRecording(needed: Bool, status: PermissionStatus) -> State {
        guard needed else { return .notNeeded }
        switch status {
        case .granted: return .granted
        case .denied: return .denied
        case .unknown, .notNeeded: return .ask
        }
    }
}

// MARK: - Lid Effects preview math

/// The settings card renders the effect itself (SwiftUI, no capture): the same p → smoothstep → frame mapping as
/// LidEffectModel (ARCHITECTURE.md §5.9; constants from LidEffectStyleParams.builtIn), without the follower —
/// the drag slider and the playback curve are already smooth.
enum LidEffectPreviewMath {
    static let closedAngle = 3.0
    /// The demo's three blur layers: radius (fraction of the width) and mask stops from the top.
    static let blurLayers = [LidBlurLayer(radiusFraction: 0.007, maskStart: 0.20, maskEnd: 0.80),
                             LidBlurLayer(radiusFraction: 0.018, maskStart: 0.12, maskEnd: 0.56),
                             LidBlurLayer(radiusFraction: 0.038, maskStart: 0.04, maskEnd: 0.36)]
    static let maxFeather = 0.22
    /// Custom tilt goes up to 2× (e.g. 156° for Dusk); the preview stops short of edge-on instead of flipping over.
    static let maxPreviewTilt = 88.0
    /// CSS perspective(1400px) on a 1470-pt-wide built-in display, scaled to the preview's width.
    static let perspectiveOverWidth = 1400.0 / 1470.0

    /// p = clamp((engage − angle)/(engage − closed), 0, 1).
    static func progress(angle: Double, engageAngle: Double, closedAngle: Double = closedAngle) -> Double {
        guard angle.isFinite, engageAngle > closedAngle else { return 0 }
        return min(max((engageAngle - angle) / (engageAngle - closedAngle), 0), 1)
    }

    static func smoothstep(_ p: Double) -> Double {
        let x = min(max(p, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// The hinge angle a raw progress stands for (readout while the preview plays).
    static func angle(forProgress p: Double, engageAngle: Double, closedAngle: Double = closedAngle) -> Double {
        engageAngle - min(max(p, 0), 1) * (engageAngle - closedAngle)
    }

    /// Frame for an eased progress `i` (0 = open … 1 = closed); hidden for style None.
    static func frame(i: Double, settings: LidEffectsSettings, style: LidEffectStyle? = nil) -> LidEffectFrame {
        guard let p = LidEffectsUILogic.effectiveParams(settings, style: style) else { return .hidden }
        let i = min(max(i.isFinite ? i : 0, 0), 1)
        guard i > 0.0005 else { return .hidden }
        return LidEffectFrame(progress: i,
                              tiltDegrees: min(i * p.maxTiltDegrees, maxPreviewTilt),
                              featherFraction: maxFeather * i,
                              blurOpacity: min(1, i * p.blurStrength),
                              blurLayers: blurLayers,
                              shadeOpacity: min(1, i * p.maxShade))
    }

    /// Frame for a hinge angle (drag slider / Follow my lid).
    static func frame(angle: Double, settings: LidEffectsSettings, style: LidEffectStyle? = nil) -> LidEffectFrame {
        frame(i: smoothstep(progress(angle: angle, engageAngle: settings.engageAngle)), settings: settings, style: style)
    }

    // ▶ 播放預覽: close, hold, reopen.
    static let playClose = 1.2
    static let playHold = 0.5
    static let playOpen = 1.3
    static var playDuration: Double { playClose + playHold + playOpen }

    /// Raw progress 0 → 1 → 0 at `elapsed` seconds into the playback; nil once it is over.
    static func playback(elapsed t: Double) -> Double? {
        guard t.isFinite, t >= 0, t < playDuration else { return nil }
        if t < playClose { return t / playClose }
        if t < playClose + playHold { return 1 }
        return 1 - (t - playClose - playHold) / playOpen
    }

    /// rotateX(tilt) around the bottom edge with perspective `distance` (CSS: perspective(d) rotateX(tilt),
    /// transform-origin bottom), in a top-left, y-down view of `size`. The top edge recedes (and narrows).
    static func transform(tiltDegrees: Double, size: CGSize, distance: Double? = nil) -> CATransform3D {
        let d = distance ?? Double(size.width) * perspectiveOverWidth
        guard tiltDegrees.isFinite, abs(tiltDegrees) > 1e-6, d > 0 else { return CATransform3DIdentity }
        let ax = size.width / 2, ay = size.height
        var perspective = CATransform3DIdentity
        perspective.m34 = CGFloat(-1 / d)
        let toAnchor = CATransform3DMakeTranslation(-ax, -ay, 0)
        let rotate = CATransform3DMakeRotation(CGFloat(tiltDegrees * .pi / 180), 1, 0, 0)
        let back = CATransform3DMakeTranslation(ax, ay, 0)
        return CATransform3DConcat(CATransform3DConcat(CATransform3DConcat(toAnchor, rotate), perspective), back)
    }

    /// Where `transform` maps a point (z = 0), for checks.
    static func apply(_ t: CATransform3D, to p: CGPoint) -> CGPoint {
        let x = p.x * t.m11 + p.y * t.m21 + t.m41
        let y = p.x * t.m12 + p.y * t.m22 + t.m42
        let w = p.x * t.m14 + p.y * t.m24 + t.m44
        return CGPoint(x: x / w, y: y / w)
    }
}

// MARK: - Motion Cues preview layout

/// Static dot layout for the settings preview (an illustration of size, spread, visibility and count; the live
/// physics is MotionCueModel's). Bands start 1.2 % of the width from each edge and reach 15 % at spread 0.5.
enum MotionCuePreviewLayout {
    struct Dot: Equatable {
        var side: MotionCueSide
        /// 0…1 of the screen width.
        var x: Double
        /// 0…1 of the screen height.
        var y: Double
        var opacity: Double
    }

    static let outerEdge = 0.012
    /// Inner band edge (fraction of the width) for a spread: 3 % … 28.8 %, 15 % at 0.5.
    static func innerEdge(spread: Double) -> Double {
        let s = spread.isFinite ? min(max(spread, 0), 1) : 0.5
        return max(0.03, outerEdge + (0.15 - outerEdge) * 2 * s)
    }

    static func dots(_ m: MotionCuesSettings, seed: UInt64 = 7) -> [Dot] {
        var rng = SplitMix64(seed: seed)
        func unit() -> Double { Double(rng.next() >> 11) / Double(1 << 53) }
        let n = min(max(m.dotsPerSide, SettingsLimits.motionCueDotsPerSide.lowerBound), SettingsLimits.motionCueDotsPerSide.upperBound)
        let inner = innerEdge(spread: m.spread)
        let visibility = m.visibility.isFinite ? min(max(m.visibility, 0), 1) : 0.8
        var out: [Dot] = []
        for side in [MotionCueSide.left, .right] {
            for k in 0..<n {
                let u = unit()                               // across the band
                let slot = (Double(k) + 0.5 + (unit() - 0.5) * 0.6) / Double(n)
                let y = 0.035 + 0.93 * min(max(slot, 0), 1)
                let fromEdge = outerEdge + (inner - outerEdge) * u
                let fade = min(1, min(u, 1 - u) * 4 + 0.25)    // dimmer near the band edges
                out.append(Dot(side: side, x: side == .left ? fromEdge : 1 - fromEdge, y: y, opacity: visibility * fade))
            }
        }
        return out
    }
}
