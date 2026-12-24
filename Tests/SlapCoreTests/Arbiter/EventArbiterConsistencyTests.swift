// EventArbiterConsistencyTests.swift — impactSuppression(at:) agrees with admit, config mapping, robustness.
import Foundation
import Testing
@testable import SlapCore

private typealias F = ArbiterFixture

/// A random but reproducible stream of arbiter inputs.
private struct Scramble {
    var rng: SplitMix64
    var now: Double = 0

    init(seed: UInt64) { rng = SplitMix64(seed: seed) }

    mutating func unit() -> Double { Double(rng.next() >> 11) / Double(1 << 53) }
    mutating func pick<T>(_ xs: [T]) -> T { xs[Int(rng.next() % UInt64(xs.count))] }

    /// Mostly small steps (inside windows), sometimes long gaps, sometimes simultaneous.
    mutating func advance() {
        let r = unit()
        now += r < 0.1 ? 0 : r < 0.85 ? unit() * 0.6 : unit() * 6
    }

    mutating func event(at t: Double) -> SlapEvent {
        switch rng.next() % 9 {
        case 0, 1: F.impact(t)
        case 2: F.usb(t, pick([.attached, .detached]), port: Int(rng.next() % 2))
        case 3: F.power(t, pick([.connected, .disconnected]))
        case 4: F.lid(t, pick([.opened, .closed]), via: pick([.angle, .clamshell]))
        case 5: F.sleep(t, pick([.willSleep, .didWake]))
        case 6: F.lock(t, pick([true, false]))
        case 7: F.tamper(t)
        default: F.at(F.usb(t), time: t - unit() * 0.8)               // a burst routed late
        }
    }

    mutating func priority(for e: SlapEvent) -> SoundPriority {
        if case .impact = e.kind, unit() < 0.8 { return .impact }
        return pick(SoundPriority.allCases)
    }
}

@Suite("EventArbiter: impactSuppression agrees with admit")
struct ArbiterConsistencyTests {
    @Test("random streams: the pre-check equals admit's verdict, and the pre-check never mutates", arguments: [1, 7, 42, 2026] as [UInt64])
    func agreement(seed: UInt64) {
        var s = Scramble(seed: seed)
        var a = EventArbiter(config: ArbiterConfig(), launchedAt: 0.5)
        var checked = 0, suppressed = 0
        for _ in 0..<4000 {
            s.advance()
            switch s.rng.next() % 12 {
            case 0:
                a.setAlarmActive(s.unit() < 0.3, now: s.now)
            case 1:
                a.config.window = s.pick([0.25, 1.5, 3])
                a.config.plugImpactSuppression = s.pick([0, 0.5, 1.5, 5])
                a.config.impactLookahead = s.pick([0, 0.1, 0.3])
                a.config.minEventSpacing = s.pick([0, 0.25, 0.5])
                a.config.missedWakeTimeout = s.pick([5, 120, .infinity])
            case 2, 3:
                a.note(s.event(at: s.now), now: s.now)
            default:
                let e = s.event(at: s.now)
                _ = a.admit(e, priority: s.priority(for: e), now: s.now)
            }
            // Probe now, slightly later and slightly earlier (out-of-order evaluation).
            for t in [s.now, s.now + s.unit() * 2, s.now - s.unit() * 0.3] {
                let before = a
                let pre = a.impactSuppression(at: t)
                #expect(a == before)
                var copy = a
                let verdict = copy.admit(F.impact(t), priority: .impact, now: t)
                var copy2 = a
                let fromTrigger = copy2.admit(F.impact(t - 0.05), priority: .impact, now: t)   // trigger ≠ now
                #expect(verdict == fromTrigger)
                if let pre {
                    #expect(verdict == .suppress(reason: pre))
                    suppressed += 1
                } else {
                    #expect(verdict == .play)
                }
                checked += 1
            }
        }
        #expect(checked == 12000)
        #expect(suppressed > 1000 && suppressed < 11000)                  // the stream exercises both outcomes
    }

    @Test("every rule's reason shows up identically in both paths")
    func everyReason() {
        func both(_ a: EventArbiter, _ t: Double) -> (String?, ArbiterVerdict) {
            var b = a
            return (a.impactSuppression(at: t), b.admit(F.impact(t), priority: .impact, now: t))
        }
        var alarm = F.awake(); alarm.setAlarmActive(true, now: 1)
        var asleep = F.awake(); asleep.note(F.sleep(1, .willSleep))
        var jolt = F.awake(); jolt.note(F.usb(1))
        var spaced = F.awake(); _ = spaced.admit(F.lid(1, .closed), .lidDiscrete)
        var windowed = F.awake(); _ = windowed.admit(F.lid(1, .closed), .lidDiscrete)
        let cases: [(EventArbiter, Double, String?)] = [
            (alarm, 1.5, ArbiterReason.alarm), (asleep, 1.5, ArbiterReason.asleep),
            (jolt, 1.5, ArbiterReason.plugJolt), (spaced, 1.1, ArbiterReason.spacing),
            (windowed, 2, ArbiterReason.window), (F.awake(), 1, nil),
        ]
        for (arbiter, t, reason) in cases {
            let (pre, verdict) = both(arbiter, t)
            #expect(pre == reason)
            #expect(verdict == (reason.map { .suppress(reason: $0) } ?? .play))
        }
    }
}

@Suite("EventArbiter: config and robustness")
struct ArbiterConfigTests {
    @Test("defaults and the mapping from advanced settings")
    func config() {
        let c = ArbiterConfig()
        #expect(c.window == 1.5 && c.plugImpactSuppression == 1.5 && c.minEventSpacing == 0.25)
        #expect(c.startupGrace == 2 && c.wakeGrace == 4 && c.impactLookahead == 0 && c.missedWakeTimeout == 120)
        #expect(ArbiterConfig(settings: AdvancedSettings()) == c)
        var adv = AdvancedSettings()
        adv.arbiterWindow = 3
        adv.plugImpactSuppression = 0.5
        adv.impactLookahead = 0.2
        let m = ArbiterConfig(settings: adv)
        #expect(m.window == 3 && m.plugImpactSuppression == 0.5 && m.impactLookahead == 0.2)
        #expect(m.minEventSpacing == 0.25 && m.startupGrace == 2 && m.wakeGrace == 4)
    }

    @Test("non-finite config values act as defaults, negative ones as 0")
    func badConfig() {
        var nan = F.awake {
            $0.window = .nan; $0.plugImpactSuppression = .infinity; $0.minEventSpacing = -.infinity
            $0.impactLookahead = .nan; $0.wakeGrace = .nan
        }
        #expect(nan.admit(F.usb(10), .usbRule) == .play)
        #expect(nan.hit(11) == .suppress(reason: "plug jolt"))            // default 1.5 s
        #expect(nan.hit(11.5) == .play)
        #expect(nan.admit(F.lid(20, .closed), .lidDiscrete) == .play)
        #expect(nan.admit(F.power(20.125), .power) == .suppress(reason: "spacing"))         // -inf → 0.25
        #expect(nan.admit(F.power(20.5), .power) == .suppress(reason: "arbiter window"))    // NaN → 1.5
        #expect(nan.admit(F.power(21.5), .power) == .play)
        var negative = F.awake { $0.window = -1; $0.minEventSpacing = -1; $0.plugImpactSuppression = -1 }
        #expect(negative.admit(F.usb(10), .usbRule) == .play)
        #expect(negative.admit(F.usb(10, port: 1), .usbRule) == .play)    // no spacing, no window
        #expect(negative.hit(10) == .play)                                // no plug jolt
    }

    @Test("a non-finite now gets rules 1–2 only and records nothing")
    func nonFiniteNow() {
        var a = F.awake()
        #expect(a.admit(F.usb(10), priority: .usbRule, now: .nan) == .play)
        #expect(a.admit(F.power(10.1), .power) == .play)                  // nothing was recorded at NaN
        a.setAlarmActive(true, now: .nan)
        #expect(a.admit(F.usb(20), priority: .usbRule, now: .nan) == .suppress(reason: "alarm"))
        #expect(a.impactSuppression(at: .nan) == ArbiterReason.alarm)
        let b = EventArbiter(launchedAt: .nan)
        #expect(b.impactSuppression(at: 0) == nil)
    }

    @Test("a clock that jumps backwards re-arms instead of blocking until it catches up")
    func backwardsClock() {
        var a = F.awake()
        #expect(a.admit(F.usb(100), .usbRule) == .play)
        #expect(a.admit(F.usb(99.9, port: 1), .usbRule) == .suppress(reason: "spacing"))   // simultaneous-ish
        #expect(a.admit(F.power(50), .power) == .play)                    // far in the past: stale entries dropped
        #expect(a.hit(50.5) == .suppress(reason: "plug jolt"))            // from the power edge at 50
    }

    @Test("value semantics: copies are independent; non-sound kinds noted change nothing")
    func valueSemantics() {
        var a = F.awake()
        _ = a.admit(F.usb(10), .usbRule)
        var b = a
        b.setAlarmActive(true, now: 10.5)
        #expect(!a.isAlarmActive && b.isAlarmActive)
        #expect(a != b)
        let before = a
        a.note(F.impact(10))
        a.note(F.lid(10, .closed))
        a.note(F.lock(10, true))
        a.note(F.tamper(10))
        #expect(a == before)
    }
}
