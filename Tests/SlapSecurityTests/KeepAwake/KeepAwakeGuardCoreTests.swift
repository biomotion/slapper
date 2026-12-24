// KeepAwakeGuardCoreTests.swift — the root guard's decisions against FakeKeepAwakeSystem (no pmset ever runs):
// journal-before-change, what ends holding, adoption, the user's own setting, restore retries.
import Foundation
import Testing
@testable import SlapSecurity

private let app: pid_t = 5001

private final class Harness {
    let system: FakeKeepAwakeSystem
    let states = LockedBox<KeepAwakeGuardState?>()
    let logs = LockedBox<String>()
    let pauses = LockedBox<TimeInterval>()
    let core: KeepAwakeGuardCore

    init(sleepDisabled: Bool? = false, battery: KeepAwakeBattery? = nil) {
        let system = FakeKeepAwakeSystem(sleepDisabled: sleepDisabled, battery: battery)
        system.useRealLiveness = false
        system.setAlive(app, true)
        self.system = system
        let states = states, logs = logs, pauses = pauses
        core = KeepAwakeGuardCore(appPID: app, guardPID: 6001, system: system,
                                  startedAt: Date(timeIntervalSince1970: 1_800_000_000), retryDelay: 0.5,
                                  persist: { s in
                                      system.note(s.map { "persist \($0.phase.rawValue) restore=\($0.restoreOnExit)" } ?? "remove")
                                      states.append(s)
                                  },
                                  log: { logs.append($0) }, pause: { pauses.append($0) })
    }
}

@Suite("Keep Awake — guard decisions")
struct KeepAwakeGuardCoreTests {
    @Test("journals restoreOnExit BEFORE disablesleep 1, then holds")
    func startOrder() {
        let h = Harness()
        #expect(h.core.start(adoptStale: false))
        #expect(h.system.events == ["persist starting restore=true", "set 1", "persist holding restore=true"])
        let s = h.core.state
        #expect(s?.guardPID == 6001 && s?.appPID == app && s?.sleepDisabledBefore == false && s?.adopted == false)
        #expect(!h.core.isFinished)
    }

    @Test("release line restores 0 and removes the state")
    func release() {
        let h = Harness()
        h.core.start(adoptStale: false)
        h.core.handleLine("RELEASE")
        h.core.handleLine("release now")
        h.core.handleLine("")
        #expect(!h.core.isFinished)
        h.core.handleLine("release")
        #expect(h.core.finishedReason == .released)
        #expect(h.core.restoreSucceeded == true)
        #expect(h.system.calls == [true, false])
        #expect(h.system.events.suffix(3) == ["persist releasing restore=true", "set 0", "remove"])
        #expect(h.system.sleepDisabled() == false)
        // Idempotent: later events change nothing.
        h.core.handleLine("release")
        h.core.finish(.appExited)
        h.core.check()
        #expect(h.system.calls == [true, false])
        #expect(h.core.finishedReason == .released)
    }

    @Test("app exit, low battery and heat end holding with a restore")
    func endTriggers() {
        let appGone = Harness()
        appGone.core.start(adoptStale: false)
        appGone.system.setAlive(app, false)
        appGone.core.check()
        #expect(appGone.core.finishedReason == .appExited && appGone.system.calls == [true, false])

        let battery = Harness(battery: KeepAwakeBattery(percent: 40, onBattery: true))
        battery.core.start(adoptStale: false)
        battery.system.setBattery(KeepAwakeBattery(percent: 15, onBattery: true))
        battery.core.check()
        #expect(!battery.core.isFinished)
        battery.system.setBattery(KeepAwakeBattery(percent: 14, onBattery: true))
        battery.core.check()
        #expect(battery.core.finishedReason == .lowBattery(14) && battery.system.calls == [true, false])

        let heat = Harness()
        heat.core.start(adoptStale: false)
        heat.system.setThermal(.fair)
        heat.core.check()
        #expect(!heat.core.isFinished)
        heat.system.setThermal(.serious)
        heat.core.check()
        #expect(heat.core.finishedReason == .thermal(.serious) && heat.system.calls == [true, false])

        let signal = Harness()
        signal.core.start(adoptStale: false)
        signal.core.finish(.signal(SIGTERM))
        #expect(signal.core.finishedReason == .signal(SIGTERM) && signal.system.calls == [true, false])
    }

    @Test("does not start when the app is gone, the battery is low or the Mac is hot")
    func refusesToStart() {
        let gone = Harness()
        gone.system.setAlive(app, false)
        #expect(!gone.core.start(adoptStale: false))
        #expect(gone.core.finishedReason == .appGoneAtStart && gone.system.calls.isEmpty)

        let low = Harness(battery: KeepAwakeBattery(percent: 9, onBattery: true))
        #expect(!low.core.start(adoptStale: false))
        #expect(low.core.finishedReason == .lowBattery(9) && low.system.calls.isEmpty)

        let hot = Harness()
        hot.system.setThermal(.critical)
        #expect(!hot.core.start(adoptStale: false))
        #expect(hot.core.finishedReason == .thermal(.critical) && hot.system.calls.isEmpty)
        #expect(hot.states.all.isEmpty, "nothing journaled when nothing changes")

        // Low percentage on AC (charging) is fine.
        let charging = Harness(battery: KeepAwakeBattery(percent: 5, onBattery: false))
        #expect(charging.core.start(adoptStale: false))
        #expect(charging.system.calls == [true])
    }

    @Test("SleepDisabled already on by the user: never touched")
    func usersOwnSetting() {
        let h = Harness(sleepDisabled: true)
        #expect(h.core.start(adoptStale: false))
        #expect(h.system.calls.isEmpty)
        #expect(h.core.state?.restoreOnExit == false && h.core.state?.sleepDisabledBefore == true)
        h.system.setValue(false)                         // the user switches it off: not our business
        h.core.check(); h.core.check()
        #expect(!h.core.isFinished)
        h.core.handleLine("release")
        #expect(h.system.calls.isEmpty)
        #expect(h.core.restoreSucceeded == true)
        #expect(h.states.last == .some(nil), "state file removed")
    }

    @Test("SleepDisabled left on by a dead guard of ours: adopted and restored at the end")
    func adoptsStale() {
        let h = Harness(sleepDisabled: true)
        #expect(h.core.start(adoptStale: true))
        #expect(h.system.calls.isEmpty)
        #expect(h.core.state?.restoreOnExit == true && h.core.state?.adopted == true)
        h.core.handleLine("release")
        #expect(h.system.calls == [false])
    }

    @Test("someone else switched it off: two readings, then end without pmset")
    func reEnabledElsewhere() {
        let h = Harness()
        h.core.start(adoptStale: false)
        h.system.setValue(false)
        h.core.check()
        #expect(!h.core.isFinished)
        h.system.setValue(true)
        h.core.check()                                   // a single blip resets the count
        h.system.setValue(false)
        h.core.check()
        #expect(!h.core.isFinished)
        h.core.check()
        #expect(h.core.finishedReason == .sleepReEnabledElsewhere)
        #expect(h.system.calls == [true])
        #expect(h.states.last == .some(nil))
    }

    @Test("restore is retried 3 times; total failure keeps the state as restoreFailed")
    func restoreFailure() {
        let h = Harness()
        h.core.start(adoptStale: false)
        h.system.failNext(false, times: 5)
        h.core.handleLine("release")
        #expect(h.system.calls == [true, false, false, false])
        #expect(h.pauses.all == [0.5, 0.5])
        #expect(h.core.restoreSucceeded == false)
        #expect(h.states.last??.phase == .restoreFailed)

        let second = Harness()
        second.core.start(adoptStale: false)
        second.system.failNext(false, times: 1)
        second.core.finish(.appExited)
        #expect(second.system.calls == [true, false, false])
        #expect(second.core.restoreSucceeded == true)
        #expect(second.states.last == .some(nil))
    }

    @Test("a failing disablesleep 1 still ends with a restore attempt")
    func startFailure() {
        let h = Harness()
        h.system.failNext(true)
        #expect(!h.core.start(adoptStale: false))
        #expect(h.core.finishedReason == .startFailed)
        #expect(h.system.calls == [true, false])
        #expect(h.system.events.first == "persist starting restore=true")
    }

    @Test("unreadable SleepDisabled is treated as off")
    func unreadable() {
        let h = Harness(sleepDisabled: nil)
        #expect(h.core.start(adoptStale: false))
        #expect(h.system.calls == [true])
        #expect(h.core.state?.sleepDisabledBefore == nil)
    }

    @Test("battery / heat thresholds")
    func thresholds() {
        typealias C = KeepAwakeGuardCore
        #expect(C.lowBatteryPercent == 15)
        #expect(C.environmentReason(battery: nil, thermal: .nominal) == nil)
        #expect(C.environmentReason(battery: KeepAwakeBattery(percent: 15, onBattery: true), thermal: .fair) == nil)
        #expect(C.environmentReason(battery: KeepAwakeBattery(percent: 14, onBattery: true), thermal: .nominal) == .lowBattery(14))
        #expect(C.environmentReason(battery: KeepAwakeBattery(percent: 0, onBattery: false), thermal: .nominal) == nil)
        #expect(C.environmentReason(battery: nil, thermal: .serious) == .thermal(.serious))
        #expect(C.environmentReason(battery: nil, thermal: .critical) == .thermal(.critical))
        #expect(C.environmentReason(battery: KeepAwakeBattery(percent: 3, onBattery: true), thermal: .critical) == .lowBattery(3))
    }
}
