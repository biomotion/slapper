// EventArbiterRuleTests.swift — one suite per §4.1 rule (docs/ARCHITECTURE.md), plus the plan's silent checks.
import Foundation
import Testing
@testable import SlapCore

private typealias F = ArbiterFixture
private let play = ArbiterVerdict.play
private func no(_ reason: String) -> ArbiterVerdict { .suppress(reason: reason) }

// MARK: - Rule 1: alarm

@Suite("EventArbiter rule 1: alarm exclusivity")
struct ArbiterAlarmTests {
    @Test("while alarming only .alarm and .preview play")
    func exclusive() {
        var a = F.awake()
        #expect(!a.isAlarmActive)
        a.setAlarmActive(true, now: 10)
        #expect(a.isAlarmActive)
        #expect(a.impactSuppression(at: 10.1) == ArbiterReason.alarm)
        #expect(a.hit(10.1) == no("alarm"))
        #expect(a.admit(F.usb(10.2), .usbRule) == no("alarm"))
        #expect(a.admit(F.usb(10.3), .usbDefault) == no("alarm"))
        #expect(a.admit(F.power(10.4), .power) == no("alarm"))
        #expect(a.admit(F.lid(10.5, .closed), .lidDiscrete) == no("alarm"))
        #expect(a.admit(F.tamper(10.6), .alarm) == play)
        #expect(a.admit(F.lock(10.7, false), .preview) == play)
        #expect(a.admit(F.tamper(10.8), .alarm) == play)                 // exclusive: no spacing/window
        a.setAlarmActive(false, now: 20)
        #expect(!a.isAlarmActive)
        #expect(a.impactSuppression(at: 20.1) == nil)
        #expect(a.hit(20.1) == play)
        #expect(a.admit(F.usb(21), .usbRule) == play)
    }

    @Test("the alarm reason wins over asleep; asleep still holds back alarm sounds")
    func orderWithSleep() {
        var a = F.awake()
        a.note(F.sleep(10, .willSleep))
        a.setAlarmActive(true, now: 10.1)
        #expect(a.hit(10.2) == no("alarm"))
        #expect(a.admit(F.usb(10.3), .usbRule) == no("alarm"))
        #expect(a.admit(F.tamper(10.4), .alarm) == no("asleep"))
        #expect(a.admit(F.lock(10.5, true), .preview) == no("asleep"))
    }

    @Test(".alarm/.preview skip grace, spacing and window, but hold back the sounds after them")
    func exclusiveIsUnconditionalButCounts() {
        var a = EventArbiter(launchedAt: 0)
        #expect(a.admit(F.usb(0.5), .preview) == play)                    // a preview inside the startup grace
        #expect(a.admit(F.usb(0.6), .preview) == play)                    // twice in 0.1 s
        #expect(a.admit(F.usb(0.7), .usbRule) == no("startup grace"))
        var b = F.awake()
        #expect(b.admit(F.usb(10), .usbRule) == play)
        #expect(b.admit(F.tamper(10.1), .alarm) == play)                  // inside spacing and window of a usbRule
        #expect(b.admit(F.lid(10.5, .closed), .lidDiscrete) == no("arbiter window"))
        var c = F.awake()
        #expect(c.admit(F.lock(10, false), .preview) == play)
        #expect(c.admit(F.lid(10.1, .closed), .lidDiscrete) == no("spacing"))
        #expect(c.impactSuppression(at: 10.5) == ArbiterReason.window)
        #expect(c.hit(10.5) == no("arbiter window"))
        #expect(c.hit(11.5) == play)
    }
}

// MARK: - Rule 2: sleep and grace

@Suite("EventArbiter rule 2: sleep, startup and wake grace")
struct ArbiterSleepTests {
    @Test("willSleep … didWake suppresses everything")
    func asleep() {
        var a = F.awake()
        a.note(F.sleep(10, .willSleep))
        #expect(a.impactSuppression(at: 10.5) == ArbiterReason.asleep)
        #expect(a.hit(10.5) == no("asleep"))
        #expect(a.admit(F.usb(11), .usbRule) == no("asleep"))
        #expect(a.admit(F.power(11.5), .power) == no("asleep"))
        #expect(a.admit(F.lid(12, .opened), .lidDiscrete) == no("asleep"))
        #expect(a.admit(F.tamper(12.5), .alarm) == no("asleep"))
        #expect(a.admit(F.lock(13, false), .preview) == no("asleep"))
        a.note(F.sleep(14, .didWake))
        #expect(a.hit(14.1) == play)                                      // impacts have no wake grace
    }

    @Test("wake grace: usb, power and lid-close edges absorbed for 4 s; a lid open still plays")
    func wakeGrace() {
        var a = F.awake()
        a.note(F.sleep(10, .willSleep))
        a.note(F.sleep(20, .didWake))
        #expect(a.admit(F.lid(20.5, .opened, via: .clamshell), .lidDiscrete) == play)  // opening the lid woke it
        #expect(a.admit(F.usb(22), .usbRule) == no("wake grace"))
        #expect(a.admit(F.power(23), .power) == no("wake grace"))
        #expect(a.admit(F.lid(23.5, .closed), .lidDiscrete) == no("wake grace"))
        #expect(a.admit(F.usb(23.75, .detached), .usbDefault) == no("wake grace"))
        #expect(a.admit(F.usb(24), .usbDefault) == play)                   // exactly wakeGrace later
    }

    @Test("startup grace: usb, power and both lid edges absorbed for 2 s after launch; impacts are not")
    func startupGrace() {
        var a = EventArbiter(launchedAt: 100)
        #expect(a.hit(100.1) == play)
        #expect(a.admit(F.usb(100.5), .usbRule) == no("startup grace"))
        #expect(a.admit(F.lid(101, .opened), .lidDiscrete) == no("startup grace"))
        #expect(a.admit(F.lid(101.5, .closed), .lidDiscrete) == no("startup grace"))
        #expect(a.admit(F.power(101.75), .power) == no("startup grace"))
        #expect(a.admit(F.usb(102), .usbDefault) == play)                  // exactly startupGrace later
        var b = EventArbiter(launchedAt: 100)
        #expect(b.admit(F.lock(100.5, true), .usbRule) == play)            // other kinds have no grace
    }

    @Test("grace is judged by when the edge happened, so a late-delivered burst stays absorbed")
    func lateDelivery() {
        var a = EventArbiter(launchedAt: 0)
        #expect(a.admit(F.usb(1.8), priority: .usbRule, now: 2.4) == no("startup grace"))
        a.note(F.sleep(10, .willSleep), now: 10)
        a.note(F.sleep(10.5, .didWake), now: 10.6)                        // grace from the wake's own time
        #expect(a.admit(F.usb(14.25), priority: .usbRule, now: 16) == no("wake grace"))
        #expect(a.admit(F.usb(14.5), priority: .usbRule, now: 16.5) == play)
        // An event time in the future is capped at now; a non-finite one means now.
        var b = EventArbiter(launchedAt: 0)
        #expect(b.admit(F.usb(50), priority: .usbRule, now: 1) == no("startup grace"))
        #expect(b.admit(F.usb(.nan), priority: .usbRule, now: 5) == play)
    }

    @Test("plan check 5: sleep@3, usb.attach@4, wake@5, usb.attach@6 → both USB sounds absorbed")
    func planCheck5() {
        var a = EventArbiter(launchedAt: 0)
        a.note(F.sleep(3, .willSleep))
        #expect(a.admit(F.usb(4), .usbDefault) == no("asleep"))
        a.note(F.sleep(5, .didWake))
        #expect(a.admit(F.usb(6), priority: .usbDefault, now: 6.45) == no("wake grace"))   // after the coalescer
        #expect(a.admit(F.usb(9.5), .usbDefault) == play)
    }

    @Test("sleep separates sounds even though MonotonicClock stops: old windows and plug jolts are dropped")
    func wakeClearsHistory() {
        var a = F.awake()
        #expect(a.admit(F.lid(10, .closed), .lidDiscrete) == play)
        a.note(F.sleep(10.2, .willSleep))
        a.note(F.sleep(10.4, .didWake))
        #expect(a.admit(F.lid(10.9, .opened), .lidDiscrete) == play)       // same priority, 0.9 s on the clock
        var b = F.awake()
        b.note(F.usb(10))
        b.note(F.sleep(10.1, .willSleep))
        b.note(F.sleep(10.3, .didWake))
        #expect(b.impactSuppression(at: 10.5) == nil)
        #expect(b.hit(10.5) == play)
    }

    @Test("a missed didWake lifts the asleep rule after missedWakeTimeout, then the wake grace runs")
    func missedWake() {
        var a = F.awake()
        a.note(F.sleep(10, .willSleep))
        #expect(a.hit(129.75) == no("asleep"))
        #expect(a.impactSuppression(at: 130) == nil)
        #expect(a.hit(130) == play)
        #expect(a.admit(F.usb(131), .usbDefault) == no("wake grace"))
        #expect(a.admit(F.usb(134), .usbDefault) == play)
        for timeout in [0, -1, Double.infinity, .nan] {
            var b = F.awake { $0.missedWakeTimeout = timeout }
            b.note(F.sleep(10, .willSleep))
            #expect(b.hit(5000) == no("asleep"))
        }
    }

    @Test("a didWake without willSleep restarts the wake grace; a second willSleep keeps sleeping")
    func repeatedEdges() {
        var a = F.awake()
        a.note(F.sleep(50, .didWake))
        #expect(a.admit(F.usb(52), .usbDefault) == no("wake grace"))
        a.note(F.sleep(60, .willSleep))
        a.note(F.sleep(61, .willSleep))
        #expect(a.hit(62) == no("asleep"))
        a.note(F.sleep(63, .didWake))
        #expect(a.hit(63.5) == play)
    }

    @Test("sleep edges passed to admit do the same bookkeeping as note")
    func admitSleepEdges() {
        var a = F.awake()
        #expect(a.admit(F.sleep(10, .willSleep), .usbDefault) == no("asleep"))
        #expect(a.hit(10.5) == no("asleep"))
        _ = a.admit(F.sleep(12, .didWake), .usbDefault)
        #expect(a.hit(12.5) == play)
        #expect(a.admit(F.usb(13), .usbRule) == no("wake grace"))
    }
}

// MARK: - Rule 3: plug jolt

@Suite("EventArbiter rule 3: plug jolt")
struct ArbiterPlugJoltTests {
    @Test("impacts within 1.5 s after a USB edge are suppressed")
    func afterUSB() {
        var a = F.awake()
        #expect(a.admit(F.usb(5), .usbDefault) == play)
        #expect(a.impactSuppression(at: 5.5) == ArbiterReason.plugJolt)
        #expect(a.hit(5.5) == no("plug jolt"))
        #expect(a.hit(6.25) == no("plug jolt"))
        #expect(a.hit(6.5) == play)                                       // exactly 1.5 s later
    }

    @Test("charger edges and detaches count too")
    func powerAndDetach() {
        var a = F.awake()
        #expect(a.admit(F.power(5, .disconnected, watts: nil), .power) == play)
        #expect(a.hit(6) == no("plug jolt"))
        var b = F.awake()
        #expect(b.admit(F.usb(5, .detached), .usbRule) == play)
        #expect(b.hit(5.75) == no("plug jolt"))
    }

    @Test("an edge whose sound is off (note) or held back still suppresses the jolt")
    func recordedRegardlessOfVerdict() {
        var a = F.awake()
        a.note(F.usb(5))
        #expect(a.hit(5.4) == no("plug jolt"))
        var b = F.awake()
        #expect(b.admit(F.usb(5), .usbRule) == play)
        #expect(b.admit(F.usb(5.5, port: 1), .usbDefault) == no("arbiter window"))
        #expect(b.hit(6.75) == no("plug jolt"))                            // 1.75 s after the first, 1.25 after the second
        #expect(b.hit(7) == play)
        var c = EventArbiter(launchedAt: 0)
        #expect(c.admit(F.power(1), .power) == no("startup grace"))
        #expect(c.hit(1.5) == no("plug jolt"))
    }

    @Test("the window runs from when the edge was routed (a coalesced burst arrives late)")
    func routedLate() {
        var a = F.awake()
        _ = a.admit(F.usb(10), priority: .usbDefault, now: 10.75)
        #expect(a.hit(12.0) == no("plug jolt"))                           // 2 s after the edge, 1.25 after routing
        #expect(a.hit(12.25) == play)
    }

    @Test("a hit just before a known edge is its jolt; earlier ones only with impactLookahead")
    func lookahead() {
        var a = F.awake()
        a.note(F.usb(10))
        #expect(a.impactSuppression(at: 9.95) == ArbiterReason.plugJolt)   // trigger time vs emit (0.1 s slack)
        #expect(a.impactSuppression(at: 9.8) == nil)
        a.config.impactLookahead = 0.3
        #expect(a.impactSuppression(at: 9.65) == ArbiterReason.plugJolt)
        #expect(a.impactSuppression(at: 9.55) == nil)
        #expect(a.admit(F.impact(9.6), priority: .impact, now: 9.65) == no("plug jolt"))
    }

    @Test("plugImpactSuppression scales the window; 0 turns the rule off")
    func configurable() {
        var off = F.awake { $0.plugImpactSuppression = 0 }
        #expect(off.admit(F.usb(5), .usbDefault) == play)
        #expect(off.hit(5.5) == play)                                     // and it upgrades over the default USB sound
        var long = F.awake { $0.plugImpactSuppression = 3 }
        long.note(F.power(5))
        #expect(long.hit(7.75) == no("plug jolt"))
        #expect(long.hit(8) == play)
    }

    @Test("only usb/power edges jolt: after a lid sound the reason is the window")
    func onlyPlugs() {
        var a = F.awake()
        a.note(F.lid(5, .closed))
        a.note(F.lock(5, true))
        a.note(F.tamper(5))
        #expect(a.hit(5.5) == play)
        var b = F.awake()
        #expect(b.admit(F.lid(5, .closed), .lidDiscrete) == play)
        #expect(b.hit(5.5) == no("arbiter window"))
    }
}

// MARK: - Rule 4: spacing

@Suite("EventArbiter rule 4: minimum spacing")
struct ArbiterSpacingTests {
    @Test("two event sounds at least 0.25 s apart, regardless of priority")
    func spacing() {
        var a = F.awake()
        #expect(a.admit(F.lid(10, .closed), .lidDiscrete) == play)
        #expect(a.admit(F.usb(10.125), .usbRule) == no("spacing"))
        #expect(a.admit(F.usb(10.25), .usbRule) == play)                  // exactly minEventSpacing later
        #expect(a.admit(F.power(10.375), .power) == no("spacing"))
        var b = F.awake { $0.minEventSpacing = 0.5 }
        #expect(b.admit(F.power(10), .power) == play)
        #expect(b.admit(F.usb(10.375), .usbCategory) == no("spacing"))
        #expect(b.admit(F.usb(10.5), .usbCategory) == play)
    }

    @Test("spacing is checked before the window (same priority 0.1 s later reads 'spacing')")
    func beforeWindow() {
        var a = F.awake()
        #expect(a.admit(F.usb(10), .usbDefault) == play)
        #expect(a.admit(F.usb(10.1, port: 1), .usbDefault) == no("spacing"))
        #expect(a.admit(F.usb(10.5, port: 1), .usbDefault) == no("arbiter window"))
    }

    @Test("impacts never space each other (the user's cooldown, down to 0.1 s, decides)")
    func rapidFire() {
        var a = F.awake()
        for i in 0..<20 {
            #expect(a.hit(10 + Double(i) * 0.1) == play)
        }
    }

    @Test("an impact does not space a following event sound; an event sound does space an impact")
    func impactsAndEvents() {
        var a = F.awake()
        #expect(a.hit(10) == play)
        #expect(a.admit(F.usb(10.1), .usbDefault) == play)
        var b = F.awake()
        #expect(b.hit(20) == play)
        #expect(b.admit(F.lid(20.05, .closed), .lidDiscrete) == play)
        #expect(b.impactSuppression(at: 20.2) == ArbiterReason.spacing)
        #expect(b.hit(20.2) == no("spacing"))
        #expect(b.hit(20.5) == no("arbiter window"))
    }
}

// MARK: - Rules 5/6: window and upgrade

@Suite("EventArbiter rules 5–6: window and upgrade")
struct ArbiterWindowTests {
    @Test("inside the window same-or-lower priorities drop; afterwards a new window opens")
    func window() {
        var a = F.awake()
        #expect(a.admit(F.usb(10), .usbRule) == play)
        #expect(a.admit(F.power(11), .power) == no("arbiter window"))
        #expect(a.admit(F.usb(11.25, port: 1), .usbRule) == no("arbiter window"))
        #expect(a.admit(F.lid(11.5, .closed), .lidDiscrete) == play)      // exactly 1.5 s: a new window
        #expect(a.admit(F.power(12), .power) == no("arbiter window"))
    }

    @Test("a later higher priority still plays (upgrade) and opens its own window")
    func upgrade() {
        var a = F.awake()
        #expect(a.admit(F.power(10), .power) == play)                     // 40
        #expect(a.admit(F.lid(10.5, .opened), .lidDiscrete) == play)      // 45 > 40
        #expect(a.admit(F.usb(11), .usbCategory) == play)                 // 50
        #expect(a.admit(F.usb(11.5, port: 1), .usbRule) == play)          // 100
        #expect(a.admit(F.power(12), .power) == no("arbiter window"))     // held back by the newer windows
        #expect(a.admit(F.usb(12.75, port: 1), .usbCategory) == no("arbiter window"))
        #expect(a.admit(F.power(13), .power) == play)                     // usbRule's window ended at 13.0
    }

    @Test("an upgrade restarts the window rather than extending the first one")
    func upgradeRestarts() {
        var a = F.awake()
        #expect(a.admit(F.power(10), .power) == play)
        #expect(a.admit(F.lid(11, .closed), .lidDiscrete) == play)
        #expect(a.admit(F.power(12), .power) == no("arbiter window"))     // the first window (10–11.5) is over
        #expect(a.admit(F.power(12.5), .power) == play)
    }

    @Test("suppressed sounds open no window")
    func suppressedDoNotCount() {
        var a = F.awake()
        #expect(a.admit(F.usb(10), .usbRule) == play)
        #expect(a.admit(F.usb(10.5, port: 1), .usbCategory) == no("arbiter window"))
        #expect(a.admit(F.power(11.5), .power) == play)
    }

    @Test("impacts take part: a higher sound after a slap upgrades, a slap after a higher sound drops")
    func impactsInWindows() {
        var a = F.awake()
        #expect(a.hit(10) == play)
        #expect(a.admit(F.lid(10.5, .closed), .lidDiscrete) == play)
        #expect(a.hit(11) == no("arbiter window"))
        #expect(a.hit(12) == play)
        // An impact holds back a lower non-plug sound…
        #expect(a.admit(F.lock(12.5, true), .usbDefault) == no("arbiter window"))
        // …but never a usb/power sound (the hit was probably that plug's jolt).
        #expect(a.admit(F.usb(12.75), .usbDefault) == play)
        #expect(a.admit(F.usb(13.25, port: 1), .usbDefault) == no("arbiter window"))
        #expect(a.admit(F.usb(13.5, port: 1), .portGeneric) == no("arbiter window"))
    }

    @Test("a slap after a default USB sound upgrades when the plug-jolt rule is off; not after a rule sound")
    func impactUpgradesOverDefault() {
        var a = F.awake { $0.plugImpactSuppression = 0 }
        #expect(a.admit(F.usb(10), .usbDefault) == play)
        #expect(a.hit(10.5) == play)
        #expect(a.admit(F.usb(20), .usbRule) == play)
        #expect(a.hit(20.5) == no("arbiter window"))
    }

    @Test("window length follows the config")
    func configurableWindow() {
        var a = F.awake { $0.window = 3 }
        #expect(a.admit(F.lid(10, .closed), .lidDiscrete) == play)
        #expect(a.admit(F.power(12.75), .power) == no("arbiter window"))
        #expect(a.admit(F.power(13), .power) == play)
        var b = F.awake { $0.window = 0.25 }
        #expect(b.admit(F.usb(10), .usbRule) == play)
        #expect(b.admit(F.power(10.25), .power) == play)
    }

    @Test("combo cadence: ten slaps 0.5 s apart all pass; a USB rule sound mid-chain mutes the next 1.5 s")
    func comboCadence() {
        var a = F.awake()
        for i in 0..<10 { #expect(a.hit(10 + Double(i) * 0.5) == play) }
        #expect(a.admit(F.usb(15.25), .usbRule) == play)                  // upgrade over the slaps
        #expect(a.hit(15.5) == no("plug jolt"))
        #expect(a.hit(16.5) == no("plug jolt"))
        #expect(a.hit(16.75) == play)                                     // 1.5 s after the plug, window ended too
    }
}

// MARK: - The plan's silent checks and the stub's examples

@Suite("EventArbiter acceptance scenarios")
struct ArbiterScenarioTests {
    @Test("plan check 2 / FEATURES 3.7: impact@3 + usb.attach@3.4 both play; usb.attach@5 + impact@5.5 → plug jolt")
    func planCheck2() {
        var a = EventArbiter(launchedAt: 0)
        #expect(a.impactSuppression(at: 3) == nil)
        #expect(a.hit(3) == play)
        #expect(a.admit(F.usb(3.4), priority: .usbDefault, now: 3.85) == play)      // no rule: the default sound
        var b = EventArbiter(launchedAt: 0)
        #expect(b.admit(F.usb(5), priority: .usbDefault, now: 5.45) == play)
        #expect(b.impactSuppression(at: 5.5) == ArbiterReason.plugJolt)
        #expect(b.hit(5.5) == no("plug jolt"))
    }

    @Test("stub example: a USB rule sound right after a slap still plays, a slap right after it does not")
    func stubExample() {
        var a = F.awake()
        #expect(a.hit(10) == play)
        #expect(a.admit(F.usb(10.4), .usbRule) == play)
        #expect(a.hit(10.9) == no("plug jolt"))
    }

    @Test("dock charging: the power edge after the dock's USB burst is de-duplicated")
    func dockCharging() {
        var a = F.awake()
        #expect(a.admit(F.usb(10), .usbCategory) == play)                 // the dock (category .dock)
        #expect(a.admit(F.power(10.6), .power) == no("arbiter window"))
        var b = F.awake()
        #expect(b.admit(F.power(10), .power) == play)
        #expect(b.admit(F.usb(10.6), .usbDefault) == no("arbiter window"))
    }

    @Test("lid close then a quick reopen: the predictive close plays, the jolt slap does not")
    func lidClose() {
        var a = F.awake()
        #expect(a.admit(F.lid(10, .closed), .lidDiscrete) == play)
        #expect(a.hit(10.1) == no("spacing"))
        #expect(a.admit(F.lid(10.25, .closed, via: .clamshell), .lidDiscrete) == no("arbiter window"))
        #expect(a.admit(F.lid(12, .opened), .lidDiscrete) == play)
    }
}
