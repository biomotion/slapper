// EnergyPolicy.swift — which sensors run, and how fast (docs/ARCHITECTURE.md §5.1, §12).
// A pure function of settings + system context, re-evaluated by the app on every relevant change, so the
// accelerometer ownership code (start/stop/setInterval in AppController, M1) stays the only writer.
import Foundation

public enum AntiTheftPhase: String, Codable, Sendable, CaseIterable {
    /// Mode off.
    case disabled
    /// Mode on, screen unlocked, not armed.
    case idle
    /// Locked, waiting armingDelay.
    case arming
    case armed
    /// Siren sounding.
    case alarming
}

public struct SystemContext: Sendable, Equatable {
    public var onExternalPower: Bool
    public var lowPowerMode: Bool
    public var screenLocked: Bool
    /// willSleep received and no didWake yet.
    public var asleep: Bool
    /// Clamshell closed (lid sensor or clamshell state).
    public var lidClosed: Bool
    public var antiTheft: AntiTheftPhase
    /// Onboarding slap test or calibration is running (needs 800 Hz).
    public var slapTestActive: Bool
    /// The lid is moving (LidMotionEstimator.isMoving) — raises the lid poll rate.
    public var lidMoving: Bool
    /// Current hinge angle if known.
    public var lidAngle: Double?

    public init(onExternalPower: Bool = true, lowPowerMode: Bool = false, screenLocked: Bool = false, asleep: Bool = false,
                lidClosed: Bool = false, antiTheft: AntiTheftPhase = .disabled, slapTestActive: Bool = false,
                lidMoving: Bool = false, lidAngle: Double? = nil) {
        self.onExternalPower = onExternalPower; self.lowPowerMode = lowPowerMode; self.screenLocked = screenLocked
        self.asleep = asleep; self.lidClosed = lidClosed; self.antiTheft = antiTheft
        self.slapTestActive = slapTestActive; self.lidMoving = lidMoving; self.lidAngle = lidAngle
    }
}

public struct AccelRequirement: Sendable, Equatable {
    public var running: Bool
    /// ReportInterval to request (µs). 1250 whenever the slap detector needs it.
    public var intervalUS: Int32
    /// Human-readable reasons for the log ("slap", "anti-theft armed", "motion cues").
    public var reasons: [String]
    public init(running: Bool, intervalUS: Int32, reasons: [String]) {
        self.running = running; self.intervalUS = intervalUS; self.reasons = reasons
    }
}

public struct LidRequirement: Sendable, Equatable {
    public var running: Bool
    /// GetReport poll rate (Hz).
    public var pollHz: Double
    public var reasons: [String]
    public init(running: Bool, pollHz: Double, reasons: [String]) {
        self.running = running; self.pollHz = pollHz; self.reasons = reasons
    }
}

/// Details (the parts §12 leaves open):
///   - Reasons are shown verbatim on the about/debug page (joined with "、"), so they are Traditional Chinese,
///     continuing Phase A's 拍打模式／拍打測試 (constants in `EnergyPolicy.Reason`).
///   - When nothing needs a sensor, `intervalUS` / `pollHz` still hold the rate a start would use (never 0), so a
///     caller that applies the rate before checking `running` can never write a bogus value.
///   - "Anti-theft armed" (the 100 Hz reason) means arming, armed or alarming — the phases in which the tamper
///     pipeline wants the accelerometer. While it holds AND the screen is locked, the slap detector does not run
///     (every touch is a tamper then, and slap sounds are suppressed during the alarm anyway), so the accelerometer
///     stays at 100 Hz for hours of being armed instead of 800 Hz; with the lid closed only anti-theft's 100 Hz runs.
///   - Motion Cues and Lid Effects need their sensor only while their overlay may show (`overlaysAllowed`, or with
///     their own "run in Low Power Mode" switch on), and Lid Effects folding pauses while Motion Cues is on
///     (SlapMac's one mutual exclusion).
///   - Lid "below 70°" counts only while the lid is not closed: a Mac in clamshell mode polls at the rest rate
///     until the lid moves. The menu-bar angle is not a reason while the screen is locked (nobody sees it).
public enum EnergyPolicy {
    /// Accelerometer:
    ///   slap mode (not asleep, lid open, not anti-theft armed with the screen locked) or slapTestActive → 1250 µs
    ///   (advanced.reportIntervalUS);
    ///   anti-theft arming/armed/alarming → at least 10000 µs (100 Hz);  motion cues (unlocked) → at least 10000 µs;
    ///   asleep → off. Lowest interval wins; off when no reason remains.
    public static func accel(_ settings: SlapperSettings, _ context: SystemContext) -> AccelRequirement {
        let slapUS = slapIntervalUS(settings)
        guard !context.asleep else { return AccelRequirement(running: false, intervalUS: slapUS, reasons: []) }
        var reasons: [String] = []
        var interval: Int32?
        func need(_ reason: String, _ us: Int32) {
            reasons.append(reason)
            interval = min(interval ?? us, us)
        }
        if slapDetectorRuns(settings, context) { need(Reason.slap, slapUS) }
        if context.slapTestActive { need(Reason.slapTest, slapUS) }
        if antiTheftMonitoring(context.antiTheft) { need(Reason.antiTheft(context.antiTheft), backgroundIntervalUS) }
        if motionCuesActive(settings, context) { need(Reason.motionCues, backgroundIntervalUS) }
        return AccelRequirement(running: !reasons.isEmpty, intervalUS: interval ?? slapUS, reasons: reasons)
    }

    /// Lid sensor (read-only GetReport polling): running if creak, open/close, menuBarDisplay == .lidAngle,
    /// lid effects, anti-theft lid triggers while armed, or advanced.lidMotionGuard while slap mode runs.
    /// pollHz: 10 at rest; 30 while moving, below 70°, or when creak/lid effects need smooth tracking;
    /// 2 while asleep is impossible (off). Low Power Mode caps at 10 unless creak/effects are on.
    public static func lid(_ settings: SlapperSettings, _ context: SystemContext) -> LidRequirement {
        guard !context.asleep else { return LidRequirement(running: false, pollHz: lidRestHz, reasons: []) }
        let creak = settings.lid.creakEnabled
        let effects = lidEffectsActive(settings, context)
        var reasons: [String] = []
        if creak { reasons.append(Reason.creak) }
        if settings.lid.openCloseEnabled { reasons.append(Reason.openClose) }
        if settings.general.menuBarDisplay == .lidAngle && !context.screenLocked { reasons.append(Reason.menuBarAngle) }
        if effects { reasons.append(Reason.lidEffects) }
        if settings.antiTheft.lidTriggers && (context.antiTheft == .armed || context.antiTheft == .alarming) {
            reasons.append(Reason.antiTheftLid)
        }
        if settings.advanced.lidMotionGuard && slapDetectorRuns(settings, context) { reasons.append(Reason.slapLidGuard) }
        guard !reasons.isEmpty else { return LidRequirement(running: false, pollHz: lidRestHz, reasons: []) }

        let smooth = creak || effects
        let lowAngle = !context.lidClosed && (context.lidAngle.map { $0.isFinite && $0 < lidTrackingBelowAngle } ?? false)
        var hz = (context.lidMoving || lowAngle || smooth) ? lidTrackingHz : lidRestHz
        if context.lowPowerMode && !smooth { hz = min(hz, lidRestHz) }
        return LidRequirement(running: true, pollHz: hz, reasons: reasons)
    }

    /// SoundEngine.idleSuspendSeconds for the power source (advanced settings).
    public static func audioIdleSuspend(_ settings: SlapperSettings, onExternalPower: Bool) -> Double {
        let defaults = AdvancedSettings()
        return onExternalPower
            ? SettingsLimits.clamp(settings.advanced.audioIdleSuspendOnAC, SettingsLimits.audioIdleSuspend,
                                   fallback: defaults.audioIdleSuspendOnAC)
            : SettingsLimits.clamp(settings.advanced.audioIdleSuspendOnBattery, SettingsLimits.audioIdleSuspend,
                                   fallback: defaults.audioIdleSuspendOnBattery)
    }

    /// Visual overlays allowed now (Lid Effects / Motion Cues pause in Low Power Mode and while locked).
    /// Also not while asleep or with the lid closed (both overlays live on the built-in display).
    public static func overlaysAllowed(_ context: SystemContext) -> Bool {
        !context.lowPowerMode && !context.screenLocked && !context.asleep && !context.lidClosed
    }
}

// MARK: - Constants and shared predicates (additions to the stub contract)

extension EnergyPolicy {
    /// ReportInterval for the non-slap accelerometer consumers (anti-theft, Motion Cues): 100 Hz.
    public static let backgroundIntervalUS: Int32 = 10_000
    /// Lid poll rate at rest (report 7 refreshes at ~10 Hz when the lid is still).
    public static let lidRestHz: Double = 10
    /// Lid poll rate while moving, low, or for creak / Lid Effects.
    public static let lidTrackingHz: Double = 30
    /// Below this hinge angle (°) the lid is polled at the tracking rate (fast closes, predictive close sound).
    public static let lidTrackingBelowAngle: Double = 70

    /// The reason strings (about/debug page and log).
    public enum Reason {
        public static let slap = "拍打模式"
        public static let slapTest = "拍打測試"
        public static let motionCues = "暈車輔助"
        public static let creak = "蓋子吱嘎聲"
        public static let openClose = "開蓋／闔蓋音效"
        public static let menuBarAngle = "選單列角度"
        public static let lidEffects = "畫面效果"
        public static let antiTheftLid = "防盜（開闔蓋子時觸發）"
        public static let slapLidGuard = "開闔蓋子時不算拍打"

        public static func antiTheft(_ phase: AntiTheftPhase) -> String {
            switch phase {
            case .disabled: "防盜（關閉）"
            case .idle: "防盜（待命）"
            case .arming: "防盜（倒數中）"
            case .armed: "防盜（警戒中）"
            case .alarming: "防盜（警報中）"
            }
        }
    }

    /// The slap detector runs (and wants 800 Hz): Slap Mode on, not asleep, the lid open, and not while anti-theft
    /// guards a locked screen (then a touch is a tamper, at anti-theft's 100 Hz).
    public static func slapDetectorRuns(_ settings: SlapperSettings, _ context: SystemContext) -> Bool {
        settings.slap.enabled && !context.asleep && !context.lidClosed
            && !(antiTheftMonitoring(context.antiTheft) && context.screenLocked)
    }

    /// Motion Cues is on and its overlay may show (Low Power Mode only with motionCues.runInLowPowerMode).
    public static func motionCuesActive(_ settings: SlapperSettings, _ context: SystemContext) -> Bool {
        settings.motionCues.enabled && overlaysAllowed(context, runInLowPowerMode: settings.motionCues.runInLowPowerMode)
    }

    /// Lid Effects is on with a visual style, its overlay may show (Low Power Mode only with
    /// lidEffects.runInLowPowerMode), and Motion Cues is not pausing it.
    public static func lidEffectsActive(_ settings: SlapperSettings, _ context: SystemContext) -> Bool {
        settings.lidEffects.enabled && settings.lidEffects.style != .none
            && overlaysAllowed(context, runInLowPowerMode: settings.lidEffects.runInLowPowerMode)
            && !settings.motionCues.enabled
    }

    /// overlaysAllowed, with Low Power Mode ignored when the feature's own switch says so.
    public static func overlaysAllowed(_ context: SystemContext, runInLowPowerMode: Bool) -> Bool {
        var c = context
        if runInLowPowerMode { c.lowPowerMode = false }
        return overlaysAllowed(c)
    }

    /// Anti-theft phases that keep the accelerometer running (tamper detection, at least 100 Hz).
    static func antiTheftMonitoring(_ phase: AntiTheftPhase) -> Bool {
        phase == .arming || phase == .armed || phase == .alarming
    }

    /// advanced.reportIntervalUS clamped to its legal range (the detector thresholds assume 1250 µs).
    static func slapIntervalUS(_ settings: SlapperSettings) -> Int32 {
        Int32(SettingsLimits.clamp(settings.advanced.reportIntervalUS, SettingsLimits.reportIntervalUS))
    }
}
