// AntiTheftMachine.swift — the Anti-Theft state machine as a pure value
// type: inputs in, side-effect requests out. SlapSecurity's AntiTheftController performs the actions
// (siren, volume override, wallpaper, selfies, keep-awake) and journals everything it changes.
// See docs/ARCHITECTURE.md §5.7. Tested phase × input in Tests/SlapCoreTests/Security.
import Foundation

public struct AntiTheftConfig: Sendable, Equatable {
    public var armOnLock: Bool
    public var armingDelay: Double
    public var escalateOnTouch: Bool
    public var maxAlarmSeconds: Double
    /// Siren levels 1...maxLevel; each re-trigger while alarming steps up one level.
    public var maxLevel: Int = 4
    /// Re-triggers closer than this (s) to the last level step do not step the level again.
    public var retriggerSpacing: Double = 1.0
    public var swapWallpaper: Bool
    public var selfie: Bool
    public var selfieCount: Int
    public var selfieInterval: Double
    public var overrideVolume: Bool
    public var keepAwake: Bool
    /// Tamper inputs this long after arming (s) are ignored: the owner walking away, the desk settling.
    /// Same span as TamperConfig.settle, so injected tampers (SLAPPER_DEBUG_EVENTS) behave like detected ones.
    public var settleSeconds: Double = 2
    /// Trigger sources: AntiTheftSettings.motionTriggers, lidTriggers, powerUnplugTriggers and usbTriggers.
    /// Filtered here too, so a source the app forgets to gate stays silent.
    public var motionTriggers: Bool = true
    public var lidTriggers: Bool = true
    public var powerUnplugTriggers: Bool = false
    public var usbTriggers: Bool = false

    public init(settings: AntiTheftSettings) {
        armOnLock = settings.armOnLock; armingDelay = settings.armingDelay; escalateOnTouch = settings.escalateOnTouch
        maxAlarmSeconds = settings.maxAlarmSeconds; swapWallpaper = settings.swapWallpaper
        selfie = settings.selfieEnabled; selfieCount = settings.selfieCount; selfieInterval = settings.selfieInterval
        overrideVolume = settings.overrideSystemVolume; keepAwake = settings.keepAwakeLidClosed
        motionTriggers = settings.motionTriggers
        lidTriggers = settings.lidTriggers; powerUnplugTriggers = settings.powerUnplugTriggers
        usbTriggers = settings.usbTriggers
    }

    /// Whether `reason` may trigger the alarm under this configuration.
    public func accepts(_ reason: TamperReason) -> Bool {
        switch reason {
        case .motion: motionTriggers
        case .lidMoved: lidTriggers
        case .powerUnplugged: powerUnplugTriggers
        case .usbChanged: usbTriggers
        }
    }

    // Effective values: the settings codec already clamps, but the machine never trusts a hand-built config
    // with an endless alarm or a NaN deadline (docs/ARCHITECTURE.md §11.5: the siren always stops on its own).
    var effectiveArmingDelay: Double {
        SettingsLimits.clamp(armingDelay, SettingsLimits.armingDelay, fallback: AntiTheftSettings().armingDelay)
    }
    var effectiveMaxAlarmSeconds: Double {
        SettingsLimits.clamp(maxAlarmSeconds, SettingsLimits.maxAlarmSeconds, fallback: AntiTheftSettings().maxAlarmSeconds)
    }
    var effectiveMaxLevel: Int { max(1, maxLevel) }
    var effectiveSpacing: Double { retriggerSpacing.isFinite ? max(0, retriggerSpacing) : 1 }
    var effectiveSettle: Double { settleSeconds.isFinite ? max(0, settleSeconds) : 2 }
    var effectiveSelfieCount: Int { SettingsLimits.clamp(selfieCount, SettingsLimits.selfieCount) }
    var effectiveSelfieInterval: Double {
        SettingsLimits.clamp(selfieInterval, SettingsLimits.selfieInterval, fallback: AntiTheftSettings().selfieInterval)
    }
}

public enum AntiTheftInput: Sendable, Equatable {
    case enable(Bool)
    case screenLocked
    /// Unlock at the lock screen (Touch ID or password) — the owner disarms.
    case screenUnlocked
    /// Menu "Arm now" (screen stays unlocked; disarm then needs OwnerAuthenticator).
    case armNow
    /// OwnerAuthenticator succeeded (menu "Disarm" while unlocked).
    case ownerAuthenticated
    case tamper(TamperReason)
    /// Timer tick (the controller arms a timer at `nextDeadline`).
    case tick
}

public enum AntiTheftAction: Sendable, Equatable {
    case startSiren(level: Int)
    case setSirenLevel(Int)
    case stopSiren
    /// Raise/unmute the system output (journal the original first).
    case overrideSystemVolume
    case restoreSystemVolume
    case swapWallpaper
    case restoreWallpaper
    case takeSelfies(count: Int, interval: Double)
    case keepAwake(Bool)
    /// Start/stop the 100 Hz tamper pipeline (accelerometer + lid).
    case monitorTamper(Bool)
    case playCue(String)            // EventKey.alarmArmed / alarmDisarmed
    case log(String)
}

/// Transitions (docs/ARCHITECTURE.md §5.7):
///   disabled --enable(true)--> idle;  any --enable(false)--> disabled (+ every restore action)
///   idle --screenLocked [armOnLock] / armNow--> arming (deadline = now + armingDelay)
///   arming --tick ≥ deadline--> armed  [monitorTamper(true), swapWallpaper, keepAwake(true), playCue(armed)]
///   arming --screenUnlocked / ownerAuthenticated--> idle [restores]  (never armed: no disarm cue)
///   armed --screenUnlocked / ownerAuthenticated--> idle [restores, playCue(disarmed)]
///   armed --tamper--> alarming(level 1) [overrideSystemVolume, startSiren(1), takeSelfies]
///   alarming --tamper [escalateOnTouch, spacing ok]--> level+1 (≤ maxLevel) [setSirenLevel]
///   alarming --tick, maxAlarmSeconds since the last tamper--> armed [stopSiren, restoreSystemVolume]
///   alarming --screenUnlocked / ownerAuthenticated--> idle [stopSiren, restoreSystemVolume, restoreWallpaper,
///                                                          keepAwake(false), monitorTamper(false)]
/// Tamper inputs during the first 2 s after arming are ignored (settling).
///
/// Details the table leaves open:
/// - Every exit from arming/armed/alarming (disarm or enable(false)) sends the same full restore set, in the
///   quit order (siren → volume → wallpaper → keep-awake → tamper pipeline); enable(false) sends it in every
///   phase. Restores are idempotent in the controller (it restores what its journal holds), and an unconditional
///   set never misses a change made under an older config (e.g. keepAwake switched off while armed).
///   A disarm from armed or alarming ends with playCue(disarmed); a disarm during the arming countdown (the owner
///   unlocked before it ever armed) and enable(false) play no cue.
/// - Changes are conditional on the current config (wallpaper, keep-awake, volume, selfies); stopping is not.
/// - enable(true) never arms by itself, even if the screen happens to be locked: the next lock or Arm now does
///   (the machine keeps no lock state that could go stale).
/// - Every input first runs the due deadlines, so a late timer cannot leave a stale phase: a tamper after the
///   arming deadline arms first (and is then ignored as settling), an unlock after the alarm timeout returns to
///   armed first.
/// - armingDelay 0 arms inside the same call. The settle window starts when the armed actions are sent.
/// - The level spacing is measured from the last level step (the alarm start counts), so a steady stream of
///   tampers every 0.5 s (TamperDetector's limit) still climbs one level per second.
/// - Disabled/idle ignore tampers silently; arming logs them; the trigger-source filter (`config.accepts`) applies
///   while armed and alarming.
/// - Unaccepted inputs return no actions. `level` is 0 outside alarming.
public struct AntiTheftMachine: Sendable, Equatable {
    public var config: AntiTheftConfig
    public private(set) var phase: AntiTheftPhase
    public private(set) var level: Int

    /// arming: when armed is due.
    private var armingDeadline: Double?
    /// armed/alarming: when the armed actions were sent (start of the settle window).
    private var armedAt: Double?
    /// alarming: the last accepted tamper (the alarm timeout runs from it) and the last level step.
    private var lastTamper: Double?
    private var lastLevelStep: Double?

    /// The restore set, in the quit order of applicationWillTerminate (docs/ARCHITECTURE.md §5.7).
    public static let restoreActions: [AntiTheftAction] = [
        .stopSiren, .restoreSystemVolume, .restoreWallpaper, .keepAwake(false), .monitorTamper(false),
    ]

    public init(config: AntiTheftConfig, enabled: Bool) {
        self.config = config
        phase = enabled ? .idle : .disabled
        level = 0
    }

    public mutating func handle(_ input: AntiTheftInput, at now: Double) -> [AntiTheftAction] {
        // Disarming and disabling never depend on the clock; everything that schedules does.
        let timed = now.isFinite
        var out = timed ? advance(to: now) : []
        switch input {
        case .enable(let on):
            if on {
                guard phase == .disabled else { break }
                phase = .idle
                out.append(.log("anti-theft disabled -> idle (turned on)"))
            } else {
                // Restores even when already disabled: a cheap safety net, the controller restores only what
                // its journal holds.
                let was = phase
                reset(to: .disabled)
                if was != .disabled { out.append(.log("anti-theft \(was.rawValue) -> disabled (turned off)")) }
                out += Self.restoreActions
            }
        case .screenLocked:
            if phase == .idle, config.armOnLock, timed { out += startArming(at: now, cause: "screen locked") }
        case .armNow:
            if phase == .idle, timed { out += startArming(at: now, cause: "arm now") }
        case .screenUnlocked:
            if Self.isActive(phase) { out += disarm(cause: "screen unlocked") }
        case .ownerAuthenticated:
            if Self.isActive(phase) { out += disarm(cause: "owner authenticated") }
        case .tamper(let reason):
            if timed { out += tamper(reason, at: now) }
        case .tick:
            break
        }
        return out
    }

    /// When the controller must send `.tick` next (arming deadline or alarm timeout), nil if none.
    public var nextDeadline: Double? {
        switch phase {
        case .arming: armingDeadline
        case .alarming: lastTamper.map { $0 + config.effectiveMaxAlarmSeconds }
        case .disabled, .idle, .armed: nil
        }
    }

    /// Short log form of a tamper reason ("motion 0.120 g tilt 1.4°", "lid +6.0°", …).
    public static func describe(_ reason: TamperReason) -> String {
        switch reason {
        case .motion(let g, let tilt): "motion \(fmt(g, 3)) g tilt \(fmt(tilt, 1))°"
        case .lidMoved(let d): "lid \(d >= 0 ? "+" : "")\(fmt(d, 1))°"
        case .powerUnplugged: "charger unplugged"
        case .usbChanged: "usb changed"
        }
    }

    // MARK: - Transitions

    private static func isActive(_ phase: AntiTheftPhase) -> Bool {
        phase == .arming || phase == .armed || phase == .alarming
    }

    /// Due deadlines: arming → armed, alarm timeout → armed.
    private mutating func advance(to now: Double) -> [AntiTheftAction] {
        switch phase {
        case .arming:
            guard let due = armingDeadline, now >= due else { return [] }
            return arm(at: now)
        case .alarming:
            guard let due = nextDeadline, now >= due else { return [] }
            let quiet = config.effectiveMaxAlarmSeconds
            phase = .armed
            level = 0; lastTamper = nil; lastLevelStep = nil
            return [.log("anti-theft alarming -> armed (no trigger for \(Self.fmt(quiet, 0)) s)"),
                    .stopSiren, .restoreSystemVolume]
        case .disabled, .idle, .armed:
            return []
        }
    }

    private mutating func startArming(at now: Double, cause: String) -> [AntiTheftAction] {
        let delay = config.effectiveArmingDelay
        phase = .arming
        armingDeadline = now + delay
        var out: [AntiTheftAction] = [.log("anti-theft idle -> arming (\(cause), armed in \(Self.fmt(delay, 1)) s)")]
        out += advance(to: now)                       // armingDelay 0: armed at once
        return out
    }

    private mutating func arm(at now: Double) -> [AntiTheftAction] {
        phase = .armed
        armingDeadline = nil
        armedAt = now
        level = 0
        var out: [AntiTheftAction] = [.log("anti-theft arming -> armed"), .monitorTamper(true)]
        if config.swapWallpaper { out.append(.swapWallpaper) }
        if config.keepAwake { out.append(.keepAwake(true)) }
        out.append(.playCue(EventKey.alarmArmed))
        return out
    }

    private mutating func disarm(cause: String) -> [AntiTheftAction] {
        let was = phase
        reset(to: .idle)
        var out: [AntiTheftAction] = [.log("anti-theft \(was.rawValue) -> idle (\(cause))")] + Self.restoreActions
        // The disarm cue only after a real watch: unlocking during the countdown never armed, so it stays quiet.
        if was == .armed || was == .alarming { out.append(.playCue(EventKey.alarmDisarmed)) }
        return out
    }

    private mutating func tamper(_ reason: TamperReason, at now: Double) -> [AntiTheftAction] {
        let what = Self.describe(reason)
        switch phase {
        case .disabled, .idle:
            return []
        case .arming:
            return [.log("anti-theft tamper ignored (not armed yet): \(what)")]
        case .armed:
            guard config.accepts(reason) else { return [.log("anti-theft tamper ignored (source off): \(what)")] }
            if let at = armedAt, now < at + config.effectiveSettle {
                return [.log("anti-theft tamper ignored (settling, \(Self.fmt(now - at, 2)) s after arming): \(what)")]
            }
            phase = .alarming
            level = 1
            lastTamper = now
            lastLevelStep = now
            var out: [AntiTheftAction] = [.log("anti-theft armed -> alarming level 1 (\(what))")]
            if config.overrideVolume { out.append(.overrideSystemVolume) }
            out.append(.startSiren(level: 1))
            if config.selfie {
                out.append(.takeSelfies(count: config.effectiveSelfieCount, interval: config.effectiveSelfieInterval))
            }
            return out
        case .alarming:
            guard config.accepts(reason) else { return [] }
            // Every accepted touch restarts the timeout (a clock step backwards never shortens it).
            lastTamper = max(lastTamper ?? now, now)
            guard config.escalateOnTouch, level < config.effectiveMaxLevel,
                  now - (lastLevelStep ?? -Double.infinity) >= config.effectiveSpacing - 1e-9 else { return [] }
            level += 1
            lastLevelStep = now
            return [.log("anti-theft siren level \(level - 1) -> \(level) (\(what))"), .setSirenLevel(level)]
        }
    }

    private mutating func reset(to phase: AntiTheftPhase) {
        self.phase = phase
        level = 0
        armingDeadline = nil; armedAt = nil; lastTamper = nil; lastLevelStep = nil
    }

    static func fmt(_ x: Double, _ digits: Int) -> String {
        guard x.isFinite else { return "\(x)" }
        return String(format: "%.\(digits)f", x)
    }
}
