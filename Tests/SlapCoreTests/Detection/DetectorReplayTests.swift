// DetectorReplay (slapper-replay --engine jerk|vote|both): the generic replay must match M1's TraceReplay for the
// jerk engine exactly, and the jerk/vote trigger comparison must pair events ≤ 50 ms apart.
import Foundation
import Testing
@testable import SlapCore

private typealias DT = DetectionTraces

/// 800 Hz trace: slaps of varied force plus typing; hid_idle_ms as slap-recorder writes it (50 Hz reads repeated,
/// the clock restarting at each keystroke).
private func recordedScene(seed: UInt64) -> (trace: RecorderTrace, start: Double, hits: [DT.Hit]) {
    var g = DT.Generator(seed: seed, rate: 800)
    let hits = g.slaps(count: 12, first: 1.5, spacing: 1.0...1.6, amplitude: 0.15...3.0)
    let keys = g.typing(first: 3, duration: 8, amplitude: 0.01...0.04)
    let h = DT.signal(hits), k = DT.signal(keys)
    let samples = g.trace(duration: 21, extra: { h.extra($0) + k.extra($0) }, active: { h.active($0) || k.active($0) })
    let keyTimes = keys.map { g.start + $0.tc }.sorted()
    var idle: [Double?] = []
    var lastRead = -Double.infinity
    var current: Double?
    for s in samples {
        if s.t - lastRead >= 0.02 {
            lastRead = s.t
            let last = keyTimes.last { $0 <= s.t }
            current = last.map { (s.t - $0) * 1000 } ?? 60_000
        }
        idle.append(current)
    }
    return (RecorderTrace(samples: samples, hidIdleMs: idle), g.start, hits)
}

@Suite("DetectorReplay")
struct DetectorReplayTests {
    @Test("jerk engine through DetectorReplay is identical to M1's TraceReplay", arguments: SensitivityPreset.allCases)
    func jerkMatchesTraceReplay(preset: SensitivityPreset) {
        let (trace, _, _) = recordedScene(seed: 21)
        for cooldown in [0.0, 0.75, 1.0] {
            let m1 = TraceReplay.run(trace, config: .preset(preset), cooldown: cooldown)
            let v2 = DetectorReplay.run(trace, detector: ImpactDetector(config: .preset(preset)),
                                        gateDetector: .preset(preset), cooldown: cooldown)
            #expect(v2.map(\.replay) == m1)
            #expect(v2.allSatisfy { $0.votes == nil })
        }
        #expect(!TraceReplay.run(trace, config: .preset(preset), cooldown: 0).isEmpty || preset == .veryLow)
    }

    @Test("vote engine replay: votes per event, gate and cooldown decisions in the app's order")
    func voteReplay() {
        let (trace, start, hits) = recordedScene(seed: 22)
        let slider = 0.25
        let events = DetectorReplay.run(trace, detector: DetectorReplay.makeDetector(engine: .vote, slider: slider),
                                        gateDetector: SensitivityScale.detectorConfig(slider: slider), cooldown: 0)
        #expect(!events.isEmpty)
        for e in events {
            #expect(e.votes?.count == 4)
            #expect((e.votes ?? []).filter { $0 }.count >= VotingConfig().votesNeeded)
        }
        let found = DT.score(events.map(\.replay.event), hits: hits, start: start).found
        #expect(found >= 11)
        // Every accepted event is also accepted by the bare gate; cooldown 0 adds no rejections.
        #expect(events.allSatisfy { $0.replay.decision.isAccepted || $0.replay.decision == .reject("typing") })
        // With a 1 s cooldown some hits in quick succession are rejected as cooldown, never as anything else new.
        let cooled = DetectorReplay.run(trace, detector: VotingImpactDetector(config: .init()),
                                        gateDetector: .preset(.high), cooldown: 1.0)
        #expect(cooled.map(\.replay.event) == DetectorReplay.run(trace, detector: VotingImpactDetector(config: .init()),
                                                                  gateDetector: .preset(.high), cooldown: 0).map(\.replay.event))
    }

    @Test("a reused detector is reset before the replay")
    func reusedDetector() {
        let (trace, _, _) = recordedScene(seed: 23)
        let d = VotingImpactDetector(config: VotingConfig())
        let first = DetectorReplay.run(trace, detector: d, gateDetector: .preset(.high))
        let second = DetectorReplay.run(trace, detector: d, gateDetector: .preset(.high))
        #expect(first == second)
    }

    @Test("makeDetector builds the engine for a slider position")
    func makeDetector() {
        let v = DetectorReplay.makeDetector(engine: .vote, slider: 0.5) as? VotingImpactDetector
        #expect(v?.config == SensitivityScale.votingConfig(slider: 0.5))
        let j = DetectorReplay.makeDetector(engine: .jerk, slider: 0.75) as? ImpactDetector
        #expect(j?.config == .preset(.low))
    }

    @Test("compare: pairs within the tolerance, each event used once, unmatched listed per side")
    func compare() {
        let c = DetectorReplay.compare([1.0, 2.0, 3.0, 5.0], [1.01, 2.049, 3.06, 4.0], tolerance: 0.05)
        #expect(c.matched.map(\.a) == [0, 1])
        #expect(c.matched.map(\.b) == [0, 1])
        #expect(c.onlyA == [2, 3])
        #expect(c.onlyB == [2, 3])
        #expect(abs(c.meanAbsDT - (0.01 + 0.049) / 2) < 1e-12)

        // Boundary: exactly the tolerance matches.
        #expect(DetectorReplay.compare([1.0], [1.05], tolerance: 0.05).matched.count == 1)
        #expect(DetectorReplay.compare([1.0], [1.0501], tolerance: 0.05).matched.isEmpty)

        // Two candidates: the closer one wins, the other stays unmatched.
        let close = DetectorReplay.compare([1.00, 1.04], [1.045], tolerance: 0.05)
        #expect(close.matched.map(\.a) == [1])
        #expect(close.onlyA == [0])
        let closeB = DetectorReplay.compare([1.045], [1.00, 1.04], tolerance: 0.05)
        #expect(closeB.matched.map(\.b) == [1])
        #expect(closeB.onlyB == [0])

        // Unsorted input keeps the original indices; empty sides.
        let u = DetectorReplay.compare([3.0, 1.0], [1.001, 9.0])
        #expect(u.matched.map(\.a) == [1] && u.matched.map(\.b) == [0])
        #expect(u.onlyA == [0] && u.onlyB == [1])
        let e = DetectorReplay.compare([], [1, 2])
        #expect(e.matched.isEmpty && e.onlyA.isEmpty && e.onlyB == [0, 1] && e.meanAbsDT == 0)
    }

    @Test("both engines on the same scene find the same strong slaps (≤ 50 ms apart)")
    func enginesAgreeOnStrongSlaps() {
        var g = DT.Generator(seed: 24, rate: 800)
        let hits = g.slaps(count: 15, first: 1.5, spacing: 1.2...1.6, amplitude: 1.0...3.0)
        let sig = DT.signal(hits)
        let trace = RecorderTrace(samples: g.trace(duration: 26, extra: sig.extra, active: sig.active))
        let jerk = DetectorReplay.run(trace, detector: DetectorReplay.makeDetector(engine: .jerk, slider: 0.25),
                                      gateDetector: .preset(.high))
        let vote = DetectorReplay.run(trace, detector: DetectorReplay.makeDetector(engine: .vote, slider: 0.25),
                                      gateDetector: .preset(.high))
        let c = DetectorReplay.compare(jerk.map(\.replay.event.time), vote.map(\.replay.event.time))
        #expect(c.matched.count == 15, "jerk \(jerk.count) vote \(vote.count) matched \(c.matched.count)")
        #expect(c.onlyA.isEmpty && c.onlyB.isEmpty)
        #expect(c.meanAbsDT < 0.01)
        // Same semantics: tiers by peak g agree for clear cases.
        for m in c.matched {
            let a = jerk[m.a].replay.event, b = vote[m.b].replay.event
            #expect(abs(a.peakG - b.peakG) / max(a.peakG, b.peakG) < 0.35, "jerk \(a.peakG) vote \(b.peakG)")
        }
    }
}
