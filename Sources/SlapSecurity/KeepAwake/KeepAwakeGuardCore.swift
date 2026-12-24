// KeepAwakeGuardCore.swift — the root guard's decisions, independent of how events arrive (KeepAwakeGuardRuntime
// wires kqueue, the FIFO, signals and the check timer to it). Single-threaded: call everything on one queue.
//
//   start: app gone, battery < 15 % on battery, or thermal ≥ serious → end without touching anything.
//          SleepDisabled already on: adopt it when a dead guard of ours left it on (restored at the end), else it is
//          the user's own setting and stays as it is. Otherwise journal (state restoreOnExit = true), THEN
//          `disablesleep 1`.
//   end:   "release" line, app exit (crash / kill -9 included), signal, low battery, heat → `disablesleep 0` if
//          restoreOnExit (3 attempts), remove the state file (kept as restoreFailed if every attempt failed).
//          If someone else switched SleepDisabled off meanwhile (two readings), the guard just ends.
// It runs only those two pmset commands, through KeepAwakeSystem.setSleepDisabled.
import Darwin
import Foundation

enum KeepAwakeReleaseReason: Equatable, CustomStringConvertible {
    case released
    case appExited
    case appGoneAtStart
    case lowBattery(Int)
    case thermal(ProcessInfo.ThermalState)
    case signal(Int32)
    case sleepReEnabledElsewhere
    case startFailed

    var description: String {
        switch self {
        case .released: "release requested"
        case .appExited: "app exited"
        case .appGoneAtStart: "app not running at start"
        case .lowBattery(let p): "low battery (\(p) %, on battery)"
        case .thermal(let t): "thermal state \(KeepAwakeGuardCore.name(t))"
        case .signal(let s): "signal \(s)"
        case .sleepReEnabledElsewhere: "SleepDisabled switched off by someone else"
        case .startFailed: "pmset -a disablesleep 1 failed"
        }
    }
}

final class KeepAwakeGuardCore {
    static let releaseCommand = "release"
    /// Below this percentage, on battery, the guard gives up (the Mac must be able to sleep before it dies).
    static let lowBatteryPercent = 15
    static let restoreAttempts = 3
    /// Consecutive "SleepDisabled is off" readings before the guard concludes someone else restored it.
    static let offReadingsToQuit = 2

    let appPID: pid_t
    let guardPID: pid_t
    let startedAt: Date
    private let system: KeepAwakeSystem
    private let persist: (KeepAwakeGuardState?) -> Void
    private let log: (String) -> Void
    private let pause: (TimeInterval) -> Void
    private let retryDelay: TimeInterval

    private(set) var state: KeepAwakeGuardState?
    private(set) var finishedReason: KeepAwakeReleaseReason?
    /// nil until finish: true = SleepDisabled restored (or nothing to restore).
    private(set) var restoreSucceeded: Bool?
    private var offReadings = 0

    /// `persist(nil)` removes the state file. `pause` sleeps between restore attempts (tests pass a no-op).
    init(appPID: pid_t, guardPID: pid_t = getpid(), system: KeepAwakeSystem, startedAt: Date = Date(),
         retryDelay: TimeInterval = 1, persist: @escaping (KeepAwakeGuardState?) -> Void,
         log: @escaping (String) -> Void, pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.appPID = appPID; self.guardPID = guardPID; self.system = system; self.startedAt = startedAt
        self.retryDelay = retryDelay; self.persist = persist; self.log = log; self.pause = pause
    }

    var isFinished: Bool { finishedReason != nil }
    var restoreOnExit: Bool { state?.restoreOnExit ?? false }

    /// Battery / heat condition that ends (or forbids) holding, nil when fine.
    static func environmentReason(battery: KeepAwakeBattery?, thermal: ProcessInfo.ThermalState) -> KeepAwakeReleaseReason? {
        if let b = battery, b.onBattery, b.percent < lowBatteryPercent { return .lowBattery(b.percent) }
        if thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .thermal(thermal) }
        return nil
    }

    static func name(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "level \(t.rawValue)"
        }
    }

    /// Returns false when there is nothing to hold (the guard has already finished).
    @discardableResult
    func start(adoptStale: Bool) -> Bool {
        guard !isFinished else { return false }
        guard system.isAlive(appPID) else { finish(.appGoneAtStart); return false }
        if let reason = Self.environmentReason(battery: system.battery(), thermal: system.thermalState()) {
            log("not starting: \(reason)")
            finish(reason)
            return false
        }
        let before = system.sleepDisabled()
        if before == true {
            let s = makeState(before: before, restoreOnExit: adoptStale, adopted: adoptStale, phase: .holding)
            record(s)
            log(adoptStale
                ? "SleepDisabled already on, left by an earlier guard of ours: adopted (restored to 0 at the end)"
                : "SleepDisabled already on (not set by Slapper): left as it is at the end")
            return true
        }
        // Journal first: a crash right after pmset still leaves evidence that we switched it on.
        record(makeState(before: before, restoreOnExit: true, adopted: false, phase: .starting))
        guard system.setSleepDisabled(true) else {
            log("pmset -a disablesleep 1 failed")
            finish(.startFailed)
            return false
        }
        var s = state ?? makeState(before: before, restoreOnExit: true, adopted: false, phase: .holding)
        s.phase = .holding
        record(s)
        log("holding: SleepDisabled before=\(Self.text(before)) now=\(Self.text(system.sleepDisabled()))")
        return true
    }

    /// A line from the FIFO. Only an exact "release" counts.
    func handleLine(_ line: String) {
        guard !isFinished else { return }
        if line == Self.releaseCommand {
            finish(.released)
        } else if !line.isEmpty {
            log("ignored FIFO line (\(line.utf8.count) bytes)")
        }
    }

    /// Periodic check (and backup for the kqueue exit event).
    func check() {
        guard !isFinished else { return }
        if !system.isAlive(appPID) { finish(.appExited); return }
        if let reason = Self.environmentReason(battery: system.battery(), thermal: system.thermalState()) {
            finish(reason)
            return
        }
        guard restoreOnExit else { return }
        if system.sleepDisabled() == false {
            offReadings += 1
            if offReadings >= Self.offReadingsToQuit { finish(.sleepReEnabledElsewhere) }
        } else {
            offReadings = 0
        }
    }

    /// Ends holding (idempotent): restores SleepDisabled if this guard owns it, then removes the state file.
    func finish(_ reason: KeepAwakeReleaseReason) {
        guard !isFinished else { return }
        finishedReason = reason
        guard restoreOnExit, reason != .sleepReEnabledElsewhere else {
            restoreSucceeded = true
            if state != nil { record(nil) }
            log("ending (\(reason)); nothing to restore")
            return
        }
        if var s = state { s.phase = .releasing; record(s) }
        var ok = false
        for attempt in 1...Self.restoreAttempts {
            if system.setSleepDisabled(false), system.sleepDisabled() != true {
                ok = true
                break
            }
            log("restore attempt \(attempt) failed (SleepDisabled=\(Self.text(system.sleepDisabled())))")
            if attempt < Self.restoreAttempts { pause(retryDelay) }
        }
        restoreSucceeded = ok
        if ok {
            record(nil)
            log("ending (\(reason)): SleepDisabled restored to 0")
        } else {
            if var s = state { s.phase = .restoreFailed; record(s) }
            log("ending (\(reason)): could NOT restore SleepDisabled — the app offers 還原睡眠設定")
        }
    }

    private func makeState(before: Bool?, restoreOnExit: Bool, adopted: Bool,
                           phase: KeepAwakeGuardState.Phase) -> KeepAwakeGuardState {
        KeepAwakeGuardState(guardPID: guardPID, appPID: appPID, startedAt: startedAt, sleepDisabledBefore: before,
                            restoreOnExit: restoreOnExit, adopted: adopted, phase: phase)
    }

    private func record(_ s: KeepAwakeGuardState?) {
        state = s ?? state
        persist(s)
    }

    static func text(_ b: Bool?) -> String {
        switch b {
        case true?: "1"
        case false?: "0"
        case nil: "?"
        }
    }
}
