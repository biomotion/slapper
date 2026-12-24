// LidOpenCloseDetectorTests.swift — the open/close hysteresis machine driven end to end (synthetic las polls →
// LidMotionEstimator → LidOpenCloseDetector) at 10/30 Hz with ±0.05° noise: slow close, fast close (≈3 readings),
// aborted close, jitter at the thresholds, open, clamshell fallback and repeated clamshell messages, the silent
// settle of a slow close without a clamshell message, and held opens (noteClamshell / reopen).
import Foundation
import Testing
@testable import SlapCore

private let t0 = lidBaseTime

private func run(_ path: LidPath, rate: (source: Double, poll: Double), sourcePhase: Double = 0.013,
                 seed: UInt64 = 21, config: LidOpenCloseConfig = LidOpenCloseConfig(),
                 initialAngle: Double? = nil, until end: Double? = nil) -> LidRun {
    var r = LidRun(config: config, initialAngle: initialAngle ?? path.angle(at: 0))
    r.feed(LidSampler(sourceHz: rate.source, pollHz: rate.poll, sourcePhase: sourcePhase, seed: seed).polls(path, to: end))
    return r
}

private func label(_ rate: (source: Double, poll: Double), _ extra: String = "") -> String {
    "source \(rate.source) Hz, poll \(rate.poll) Hz\(extra)"
}

private func reading(_ t: Double, _ angle: Double, _ v: Double) -> LidReading {
    LidReading(t: t0 + t, angle: angle, velocity: v)
}

@Suite("LidOpenCloseDetector")
struct LidOpenCloseDetectorTests {
    // MARK: Closing

    @Test("slow close (25 °/s): one close via the angle near 30°, then closed; the clamshell after it is ignored")
    func slowClose() {
        let path = LidPath([(0, 110), (1, 110), (5.4, 0), (6.4, 0)])
        for rate in lidRates {
            var r = run(path, rate: rate)
            r.clamshell(closed: true, at: 5.45)
            #expect(r.events.count == 1, "\(label(rate)): \(r.events)")
            let e = r.events.first
            #expect(e?.transition == .closed && e?.source == .angle, "\(label(rate))")
            // Fires while passing 30° (predictive lead 0.1 s × 25 °/s = 2.5°), never late.
            #expect(e.flatMap(\.angle).map { $0 > 27 && $0 <= 33 } == true, "\(label(rate)): \(String(describing: e))")
            #expect(r.detector.phase == .closed)
        }
    }

    @Test("very slow close (10 °/s) is below the speed gate: the clamshell message is the fallback, repeats ignored")
    func verySlowCloseFallsBackToClamshell() {
        let path = LidPath([(0, 110), (1, 110), (12, 0), (13, 0)])
        for rate in lidRates {
            // Before the lid has rested ≤ 5° for 1 s: still .open, the clamshell close is the close.
            var r = run(path, rate: rate, until: 12.2)
            #expect(r.events.isEmpty, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
            r.clamshell(closed: true, at: 12.1)
            r.clamshell(closed: true, at: 12.4)                     // repeated message
            #expect(r.events.map(\.transition) == [.closed] && r.events.first?.source == .clamshell, "\(label(rate))")
            #expect(r.detector.phase == .closed)
            // The whole path: closed silently after 1 s at ≤ 5°; a late clamshell message still plays the close once.
            var late = run(path, rate: rate)
            #expect(late.events.isEmpty && late.detector.phase == .closed, "\(label(rate)): \(late.events)")
            late.clamshell(closed: true, at: 13.1)
            late.clamshell(closed: true, at: 13.3)
            #expect(late.events.map(\.transition) == [.closed] && late.events.first?.source == .clamshell, "\(label(rate))")
        }
    }

    /// Review finding (phase B): with no clamshell message (its delivery on macOS 27 is unverified), a slow close
    /// left the detector .open and the next opening was silent.
    @Test("slow close (10 °/s) to 0° without any clamshell message: the next opening still plays")
    func slowCloseWithoutClamshell() {
        let path = LidPath([(0, 110), (1, 110), (12, 0), (17, 0), (19.75, 110), (21, 110)])
        for rate in lidRates {
            let r = run(path, rate: rate)
            #expect(r.events.map(\.transition) == [.opened] && r.events.first?.source == .angle, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
        // A lid held just above closed (6°) is not taken as closed; at 4° for less than 1 s neither.
        var d = LidOpenCloseDetector(initialAngle: 110)
        for i in 0..<30 { _ = d.ingest(reading(Double(i) * 0.1, 6, 0)) }
        #expect(d.phase == .open)
        for i in 0..<9 { _ = d.ingest(reading(3 + Double(i) * 0.1, 4, 0)) }
        #expect(d.phase == .open)
        _ = d.ingest(reading(4.0, 4, 0))
        #expect(d.phase == .closed)
        var off = LidOpenCloseConfig()
        off.closedSettle = 0
        var e = LidOpenCloseDetector(config: off, initialAngle: 110)
        for i in 0..<50 { _ = e.ingest(reading(Double(i) * 0.1, 0, 0)) }
        #expect(e.phase == .open)
    }

    @Test("a held open: noteClamshell keeps the detector closed, reopen emits it later (not when already open)")
    func heldOpen() {
        var d = LidOpenCloseDetector(initialAngle: 0)
        #expect(d.phase == .closed)
        var trial = d
        #expect(trial.clamshell(closed: false, at: 10)?.0 == .opened)   // what the caller held back
        d.noteClamshell(closed: false)
        #expect(d.phase == .closed)
        #expect(d.clamshell(closed: false, at: 10.2) == nil)             // the same edge is not reported twice
        let later = d.reopen(via: .clamshell, at: 11)
        #expect(later?.0 == .opened && later?.1 == .clamshell && d.phase == .open)
        #expect(d.reopen(via: .clamshell, at: 12) == nil)                // open already
        #expect(d.clamshell(closed: true, at: 13)?.0 == .closed)          // the close after it still reports
        // A held angle open: the detector is unchanged, so the next reading fires it.
        var a = LidOpenCloseDetector(initialAngle: 0)
        var copy = a
        #expect(copy.ingest(reading(20, 21, 40))?.0 == .opened)
        #expect(a.phase == .closed)
        #expect(a.ingest(reading(20.1, 25, 40))?.0 == .opened)
    }

    @Test("fast close in 0.3 s (≈3 readings at 10 Hz): fires on a reading before the lid shuts, at any sample phase")
    func fastClose() {
        let path = LidPath([(0, 110), (1, 110), (1.3, 0), (2.3, 0)])
        for poll in [10.0, 30.0] {
            for phase in stride(from: 0.0, to: 0.1, by: 0.01) {
                let rate = (source: 10.0, poll: poll)
                var r = run(path, rate: rate, sourcePhase: phase)
                let movingValues = Set(r.readings.filter { $0.angle > 5 && $0.angle < 105 }.map(\.angle)).count
                r.clamshell(closed: true, at: 1.35)
                let where_ = label(rate, ", phase \(phase)")
                #expect(movingValues >= 2 && movingValues <= 3, "\(where_): \(movingValues) values during the close")
                #expect(r.events.count == 1, "\(where_): \(r.events)")
                #expect(r.events.first?.transition == .closed && r.events.first?.source == .angle, "\(where_)")
                // The lid still reads open (> closedAngle) on the firing reading: the sound starts before it shuts.
                #expect(r.events.first.flatMap(\.angle).map { $0 > 5 } == true, "\(where_): \(r.events)")
                #expect(r.detector.phase == .closed)
            }
        }
    }

    @Test("without the predictive lead, some sample phases only fire on the already-shut reading")
    func fastCloseWithoutLead() {
        let path = LidPath([(0, 110), (1, 110), (1.3, 0), (2.3, 0)])
        var config = LidOpenCloseConfig()
        config.leadTime = 0
        var late = 0
        for phase in stride(from: 0.0, to: 0.1, by: 0.01) {
            let r = run(path, rate: (10, 10), sourcePhase: phase, config: config)
            #expect(r.events.count == 1 && r.events.first?.source == .angle)
            if let a = r.events.first?.angle, a <= 5 { late += 1 }
        }
        #expect(late >= 1, "lead time 0 fired late in \(late) of 10 phases")
    }

    @Test("3 readings 110° → 55° → 0°: the close still fires from the angle (on the shut reading), once")
    func threeReadingClose() {
        var r = LidRun(initialAngle: 110)
        r.feed([(0, 110), (0.1, 110.02), (0.2, 109.98), (0.3, 110.01), (0.45, 55), (0.6, 0), (0.7, 0.02)]
            .map { LidPoll(t: t0 + $0.0, angle: $0.1) })
        r.clamshell(closed: true, at: 0.62)
        #expect(r.events.count == 1, "\(r.events)")
        #expect(r.events.first?.source == .angle && r.events.first?.angle == 0)
        #expect(r.detector.phase == .closed)
    }

    // MARK: Aborted closes and jitter

    @Test("aborted close: fired at 30°, stopped at 25°, back up — no open sound; the next close fires again")
    func abortedClose() {
        let down = 85.0 / 60, up = 85.0 / 60
        let path = LidPath([(0, 110), (0.5, 110), (0.5 + down, 25), (0.8 + down, 25), (0.8 + down + up, 110),
                            (1.8 + down + up, 110), (2.1 + down + up, 0), (3 + down + up, 0)])
        for rate in lidRates {
            let r = run(path, rate: rate)
            #expect(r.events.map(\.transition) == [.closed, .closed], "\(label(rate)): \(r.events)")
            #expect(r.events.allSatisfy { $0.source == .angle })
            if r.events.count == 2 { #expect(r.events[1].t - r.events[0].t > 2) }
            #expect(r.detector.phase == .closed)
        }
        // Stopping at 50° never fires at all.
        let shallow = LidPath([(0, 110), (0.5, 110), (1.5, 50), (1.8, 50), (2.8, 110), (3.5, 110)])
        for rate in lidRates {
            let r = run(shallow, rate: rate)
            #expect(r.events.isEmpty, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
    }

    @Test("a near close that reverses below 20° rises through the open angle: close then open")
    func nearCloseThenOpen() {
        let leg = 98.0 / 60
        let path = LidPath([(0, 110), (0.5, 110), (0.5 + leg, 12), (0.7 + leg, 12), (0.7 + 2 * leg, 110), (1.2 + 2 * leg, 110)])
        for rate in lidRates {
            let r = run(path, rate: rate)
            #expect(r.events.map(\.transition) == [.closed, .opened], "\(label(rate)): \(r.events)")
            #expect(r.events.last.flatMap(\.angle).map { $0 >= 20 && $0 < 27 } == true, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
    }

    @Test("noise at 30° (and at 20° while closed) never fires")
    func noiseAtThresholds() {
        for rate in lidRates {
            let atClose = run(LidPath([(0, 30), (6, 30)]), rate: rate)
            #expect(atClose.events.isEmpty && atClose.detector.phase == .open, "\(label(rate)): \(atClose.events)")
            let atOpen = run(LidPath([(0, 20), (6, 20)]), rate: rate, initialAngle: 2)
            #expect(atOpen.events.isEmpty && atOpen.detector.phase == .closed, "\(label(rate)): \(atOpen.events)")
            let atClosed = run(LidPath([(0, 5), (6, 5)]), rate: rate, initialAngle: 110)
            #expect(atClosed.events.isEmpty, "\(label(rate)): \(atClosed.events)")
        }
    }

    @Test("wiggling the lid across 30° at 20 °/s fires one close only; going back up re-arms silently")
    func wiggleAtCloseAngle() {
        var keys: [(Double, Double)] = [(0, 110), (0.5, 110), (8.2, 33)]          // approach at 10 °/s: below the gate
        var t = 8.2
        for i in 0..<8 {
            t += 0.3
            keys.append((t, i % 2 == 0 ? 27 : 33))
        }
        keys.append((t + 7.7, 110))
        keys.append((t + 8.5, 110))
        for rate in lidRates {
            let r = run(LidPath(keys), rate: rate)
            #expect(r.events.map(\.transition) == [.closed], "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
    }

    @Test("wiggling slowly across 20° while closed does not open; a slow open still opens above the re-arm angle")
    func slowWiggleAtOpenAngle() {
        var keys: [(Double, Double)] = [(0, 2), (0.5, 2), (4.1, 20)]            // 5 °/s
        var t = 4.1
        for i in 0..<6 {
            t += 0.9
            keys.append((t, i % 2 == 0 ? 17 : 23))                             // 6° legs at ≈ 6.7 °/s: below the gate
        }
        keys.append((t + 6, 50))                                                // 4.5 °/s
        keys.append((t + 7, 50))
        for rate in lidRates {
            let r = run(LidPath(keys), rate: rate, initialAngle: 2)
            #expect(r.events.map(\.transition) == [.opened], "\(label(rate)): \(r.events)")
            #expect(r.events.first.flatMap(\.angle).map { $0 > 45 && $0 < 47 } == true, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
    }

    // MARK: Opening

    @Test("open from closed at 60 °/s: one open via the angle just above 20°")
    func open() {
        let path = LidPath([(0, 1), (0.5, 1), (0.5 + 109.0 / 60, 110), (3, 110)])
        for rate in lidRates {
            let r = run(path, rate: rate)
            #expect(r.detector.phase == .open)
            #expect(r.events.map(\.transition) == [.opened] && r.events.first?.source == .angle, "\(label(rate)): \(r.events)")
            #expect(r.events.first.flatMap(\.angle).map { $0 >= 20 && $0 < 27 } == true, "\(label(rate)): \(r.events)")
        }
    }

    @Test("readings resuming after sleep with the lid already up open once, angle or clamshell, whichever is first")
    func wake() {
        // Close bottoms out at 6° (never ≤ closedAngle), the Mac sleeps, readings resume 30 s later at 95°.
        let close = LidPath([(0, 110), (0.5, 110), (0.5 + 104.0 / 60, 6), (3, 6)])
        let after = LidSampler(sourceHz: 10, pollHz: 30, seed: 9).polls(LidPath([(0, 95), (1, 95)]))
            .map { LidPoll(t: $0.t + 33, angle: $0.angle) }
        var r = run(close, rate: (10, 30))
        #expect(r.detector.phase == .closing)
        r.feed(after)
        #expect(r.events.map(\.transition) == [.closed, .opened], "\(r.events)")
        #expect(r.events.last?.source == .angle && r.events.last?.angle.map { $0 > 90 } == true)

        // The clamshell open edge arrives first: it opens, the resumed readings add nothing.
        var c = run(close, rate: (10, 30))
        c.clamshell(closed: true, at: 2.4)
        #expect(c.detector.phase == .closed)
        c.clamshell(closed: false, at: 32.8)
        c.feed(after)
        #expect(c.events.map(\.transition) == [.closed, .opened], "\(c.events)")
        #expect(c.events.map(\.source) == [.angle, .clamshell])
    }

    @Test("checkpoint B debug script lid.angle=100@2,60@2.5,25@2.8,3@3.2,40@6: close from the angle, then open")
    func debugScriptSequence() {
        var r = LidRun(initialAngle: 100)
        r.feed([(2, 100), (2.5, 60), (2.8, 25), (3.2, 3), (6, 40)].map { LidPoll(t: t0 + $0.0, angle: $0.1) })
        #expect(r.events.map(\.transition) == [.closed, .opened], "\(r.events)")
        #expect(r.events.map(\.source) == [.angle, .angle])
        #expect(r.events.map(\.angle) == [25, 40])
        #expect(r.detector.phase == .open)
    }

    // MARK: Clamshell

    @Test("clamshell fallback: edges emit only against the phase, repeats of the last state are ignored")
    func clamshellEdges() {
        var d = LidOpenCloseDetector(initialAngle: 110)
        #expect(d.clamshell(closed: false, at: t0) == nil)                        // already open
        #expect(d.clamshell(closed: true, at: t0 + 1).map { [$0.0 == .closed, $0.1 == .clamshell] } == [true, true])
        #expect(d.phase == .closed)
        #expect(d.clamshell(closed: true, at: t0 + 1.5) == nil)                    // repeat
        #expect(d.clamshell(closed: true, at: t0 + 5) == nil)
        #expect(d.clamshell(closed: false, at: t0 + 6).map { [$0.0 == .opened, $0.1 == .clamshell] } == [true, true])
        #expect(d.phase == .open)
        #expect(d.clamshell(closed: false, at: t0 + 6.2) == nil)                   // repeat
        // A closed edge while the angle path is already closing: no second close, phase becomes closed.
        _ = d.ingest(reading(10, 28, -100))
        #expect(d.phase == .closing)
        #expect(d.clamshell(closed: true, at: t0 + 10.1) == nil)
        #expect(d.phase == .closed)
        // An open edge while closing (sensor never read ≤ 5°) opens.
        var e = LidOpenCloseDetector(initialAngle: 110)
        _ = e.ingest(reading(0, 25, -80))
        _ = e.ingest(reading(0.1, 7, -80))
        #expect(e.phase == .closing)
        #expect(e.clamshell(closed: false, at: t0 + 3).map { $0.0 == .opened } == true)
        // A non-finite time still emits (no cooldown can be armed from it).
        var n = LidOpenCloseDetector(initialAngle: 110)
        #expect(n.clamshell(closed: true, at: .nan).map { $0.0 == .closed } == true)
        #expect(n.clamshell(closed: false, at: t0).map { $0.0 == .opened } == true)
    }

    @Test("slam race: the clamshell closes first while the lagging las still reads > 45° — no bogus open")
    func clamshellBeforeLaggingAngle() {
        var r = LidRun(initialAngle: 110)
        r.feed([(0, 110), (0.1, 110.02), (0.2, 92)].map { LidPoll(t: t0 + $0.0, angle: $0.1) })
        r.clamshell(closed: true, at: 0.22)                                         // lid already shut
        r.feed([(0.3, 55), (0.4, 18), (0.5, 0.4), (0.6, 0.38)].map { LidPoll(t: t0 + $0.0, angle: $0.1) })
        #expect(r.events.map(\.transition) == [.closed] && r.events.first?.source == .clamshell, "\(r.events)")
        #expect(r.detector.phase == .closed)
        // The same lagging reading while merely closing (angle fired at 40°) is not an abort either.
        var d = LidOpenCloseDetector(initialAngle: 110)
        #expect(d.ingest(reading(0, 40, -300)) != nil)
        #expect(d.ingest(reading(0.1, 12, -300)) == nil && d.phase == .closing)
        #expect(d.clamshell(closed: true, at: t0 + 0.12) == nil && d.phase == .closed)
        #expect(d.ingest(reading(0.2, 50, -150)) == nil && d.phase == .closed)
    }

    @Test("clamshell edges right after the angle transitions are swallowed (one sound per open/close)")
    func clamshellAfterAngle() {
        let path = LidPath([(0, 110), (1, 110), (1.3, 0), (3, 0), (3 + 109.0 / 100, 110), (5, 110)])
        for rate in lidRates {
            var r = LidRun(initialAngle: 110)
            let polls = LidSampler(sourceHz: rate.source, pollHz: rate.poll, seed: 4).polls(path)
            r.feed(polls.filter { $0.t < t0 + 1.35 })
            r.clamshell(closed: true, at: 1.35)
            r.feed(polls.filter { $0.t >= t0 + 1.35 && $0.t < t0 + 3.45 })
            r.clamshell(closed: false, at: 3.45)
            r.feed(polls.filter { $0.t >= t0 + 3.45 })
            #expect(r.events.map(\.transition) == [.closed, .opened], "\(label(rate)): \(r.events)")
            #expect(r.events.allSatisfy { $0.source == .angle }, "\(label(rate)): \(r.events)")
        }
        // Very slow close (clamshell closes it), then a fast open by the angle; the late clamshell open is ignored.
        var s = run(LidPath([(0, 110), (1, 110), (12, 0), (13, 0)]), rate: (10, 30))
        s.clamshell(closed: true, at: 12.1)
        s.feed(LidSampler(sourceHz: 10, pollHz: 30, seed: 8).polls(LidPath([(0, 0), (0.5, 0), (1.6, 110), (2, 110)]))
            .map { LidPoll(t: $0.t + 13, angle: $0.angle) })
        s.clamshell(closed: false, at: 14.0)
        #expect(s.events.map(\.transition) == [.closed, .opened], "\(s.events)")
        #expect(s.events.map(\.source) == [.clamshell, .angle])
    }

    // MARK: Rules in isolation

    @Test("close: speed gate, level (not edge) trigger below 30°, predictive lead and its 45° cap")
    func closeRules() {
        var d = LidOpenCloseDetector(initialAngle: 110)
        #expect(d.ingest(reading(0, 25, -14)) == nil)                              // too slow
        #expect(d.ingest(reading(0.1, 24, -16)).map { $0.0 == .closed && $0.1 == .angle } == true)

        var lead = LidOpenCloseDetector(initialAngle: 110)
        #expect(lead.ingest(reading(0, 46, -1000)) == nil)                         // above the predictive cap
        #expect(lead.ingest(reading(0.05, 40, -50)) == nil)                        // 40 − 5 = 35 > 30
        #expect(lead.ingest(reading(0.1, 44, -200)) != nil)                        // 44 − 20 = 24 ≤ 30

        var config = LidOpenCloseConfig()
        config.leadTime = 0
        var exact = LidOpenCloseDetector(config: config, initialAngle: 110)
        #expect(exact.ingest(reading(0, 30.5, -300)) == nil)
        #expect(exact.ingest(reading(0.1, 30, -300)) != nil)
        // A reading already at ≤ closedAngle completes the close at once.
        var shut = LidOpenCloseDetector(initialAngle: 110)
        _ = shut.ingest(reading(0, 3, -300))
        #expect(shut.phase == .closed)
    }

    @Test("open: speed gate, rising through 20° after the close, slow open above the re-arm angle")
    func openRules() {
        var d = LidOpenCloseDetector(initialAngle: 2)
        #expect(d.phase == .closed)
        #expect(d.ingest(reading(0, 22, 9)) == nil)                                // too slow
        #expect(d.ingest(reading(0.1, 19, 30)) == nil)                             // below 20°
        #expect(d.ingest(reading(0.2, 21, 11)).map { $0.0 == .opened && $0.1 == .angle } == true)
        #expect(d.phase == .open)

        var slow = LidOpenCloseDetector(initialAngle: 2)
        #expect(slow.ingest(reading(0, 44, 3)) == nil)
        #expect(slow.ingest(reading(1, 46, 0)).map { $0.0 == .opened } == true)    // above rearm, any speed

        // Closing that never went below 20°: rising fast is an aborted close (no open), re-armed above 45°.
        var abort = LidOpenCloseDetector(initialAngle: 110)
        _ = abort.ingest(reading(0, 28, -60))
        #expect(abort.ingest(reading(0.1, 26, 40)) == nil)
        #expect(abort.ingest(reading(0.2, 40, 60)) == nil && abort.phase == .closing)
        #expect(abort.ingest(reading(0.3, 46, 60)) == nil && abort.phase == .open)
    }

    @Test("cooldown: a second close within 1 s is silent but still tracked; after 1 s it fires again")
    func cooldown() {
        var d = LidOpenCloseDetector(initialAngle: 110)
        #expect(d.ingest(reading(0, 28, -100)) != nil)
        #expect(d.ingest(reading(0.2, 50, 100)) == nil && d.phase == .open)
        #expect(d.ingest(reading(0.5, 28, -100)) == nil && d.phase == .closing)    // within 1 s of the first
        #expect(d.ingest(reading(0.7, 50, 100)) == nil && d.phase == .open)
        #expect(d.ingest(reading(1.2, 28, -100)).map { $0.0 == .closed } == true)
        // Opens are cooled down separately.
        var o = LidOpenCloseDetector(initialAngle: 2)
        #expect(o.ingest(reading(0, 25, 50)) != nil)
        _ = o.ingest(reading(0.2, 10, -100))                                        // close (fires: other kind)
        #expect(o.ingest(reading(0.4, 25, 50)) == nil && o.phase == .open)         // open within 1 s: silent
    }

    @Test("initial phase from the first angle; garbage readings are ignored")
    func initialPhase() {
        #expect(LidOpenCloseDetector(initialAngle: 3).phase == .closed)
        #expect(LidOpenCloseDetector(initialAngle: 5).phase == .closed)
        #expect(LidOpenCloseDetector(initialAngle: 10).phase == .open)
        #expect(LidOpenCloseDetector(initialAngle: 110).phase == .open)
        #expect(LidOpenCloseDetector(initialAngle: nil).phase == .open)
        #expect(LidOpenCloseDetector(initialAngle: .nan).phase == .open)
        var d = LidOpenCloseDetector(initialAngle: 110)
        #expect(d.ingest(LidReading(t: t0, angle: .nan, velocity: -100)) == nil)
        #expect(d.ingest(LidReading(t: t0, angle: 20, velocity: .nan)) == nil && d.phase == .open)
    }

    @Test("settings: trigger angles come from LidModeSettings; the re-arm angle stays above a high close angle")
    func settingsAngles() {
        var s = LidModeSettings()
        s.closeTriggerAngle = 60
        s.openTriggerAngle = 40
        let c = LidOpenCloseConfig(settings: s)
        #expect(c.closeAngle == 60 && c.openAngle == 40)
        #expect(c.closedAngle == 5 && c.rearmAngle == 45 && c.closeVelocity == -15 && c.openVelocity == 10 && c.cooldown == 1)
        #expect(LidOpenCloseConfig(settings: LidModeSettings()) == LidOpenCloseConfig())
        // Close at 60°, stop at 50°, wiggle up to 70° (below 60 + 15), then back up: one close, no open.
        let path = LidPath([(0, 110), (0.5, 110), (1.5, 50), (2, 50), (2.5, 70), (3, 55), (4, 110), (5, 110)])
        for rate in lidRates {
            let r = run(path, rate: rate, config: c)
            #expect(r.events.map(\.transition) == [.closed], "\(label(rate)): \(r.events)")
            #expect(r.events.first.flatMap(\.angle).map { $0 <= 60.5 && $0 > 53 } == true, "\(label(rate)): \(r.events)")
            #expect(r.detector.phase == .open)
        }
    }
}
