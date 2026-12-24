// ComboLatencyTests.swift — the combo chain end judged from a detector stream (the call order of SlapPipeline:
// detector.process → planner.plan → planner.tick). A detector reports a hit peakHold after its trigger time,
// which is the time the combo counts with, so the tick must use SlapPlanner.chainClock, not the sample time.
import Foundation
import Testing
@testable import SlapCore

@Suite("Combo chain end vs detection latency")
struct ComboLatencyTests {
    struct Run {
        var counts: [Int] = []
        /// Sample time of every chain end, and whether it played a K.O.
        var ends: [(t: Double, ko: Bool)] = []
    }

    /// Nine hits 0.5 s apart, then one more `lastGap` after the ninth. Ticks after EVERY sample (stricter than
    /// the pipeline's 20 ms), with or without the latency compensation.
    func run(lastGap: Double, compensated: Bool) throws -> Run {
        var synth = Synth(seed: 7)
        let config = DetectorConfig.preset(.high)
        var times = (0..<9).map { 1.0 + Double($0) * 0.5 }
        times.append(times[8] + lastGap)
        let samples = synth.trace(duration: times[9] + 3.5,
                                  extra: impulses(times.map { Impulse(t0: $0, amplitude: 1.0) }))
        let detector = ImpactDetector(config: config)
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: SlapPlannerOptions(playMode: .combo, masterVolume: 1, cooldown: 0.1),
                                  seed: 1)
        var out = Run()
        for s in samples {
            if let e = detector.process(s) { out.counts.append(planner.plan(for: e).combo?.count ?? -1) }
            let now = compensated ? SlapPlanner.chainClock(latestSample: s.t, detectionLatency: config.peakHold) : s.t
            let alive = planner.comboState.count > 0
            let plan = planner.tick(now: now)
            if alive, planner.comboState.count == 0 { out.ends.append((s.t, plan?.combo?.ko == true)) }
        }
        return out
    }

    @Test("a hit 1.97 s (and exactly 2 s) after the previous trigger continues the chain")
    func justInsideTheWindow() throws {
        for gap in [1.97, 1.999, 2.0] {
            let r = try run(lastGap: gap, compensated: true)
            #expect(r.counts == Array(1...10), "gap \(gap): \(r.counts)")
            // One chain end, after the 10th hit (≥ 2 s later), with the K.O. (tier 8 reached).
            #expect(r.ends.count == 1 && r.ends.first?.ko == true, "gap \(gap)")
        }
    }

    @Test("without the compensation the same hit is cut off: K.O. first, then a new chain at 1 (the bug)")
    func uncompensatedBreaksTheChain() throws {
        let r = try run(lastGap: 1.97, compensated: false)
        #expect(r.counts.last == 1)
        #expect(r.ends.first?.ko == true)
    }

    @Test("a 2.1 s gap still ends the chain before the late hit (FEATURES 2.7)")
    func outsideTheWindow() throws {
        let r = try run(lastGap: 2.1, compensated: true)
        #expect(r.counts == Array(1...9) + [1])
        #expect(r.ends.first?.ko == true)
    }

    @Test("chainClock subtracts the latency (garbage latency counts as 0)")
    func chainClock() {
        #expect(SlapPlanner.chainClock(latestSample: 10, detectionLatency: 0.05) == 9.95)
        #expect(SlapPlanner.chainClock(latestSample: 10, detectionLatency: -1) == 10)
        #expect(SlapPlanner.chainClock(latestSample: 10, detectionLatency: .nan) == 10)
    }
}
