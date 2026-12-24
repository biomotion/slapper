// DetectorReplay.swift — offline replay of slap-recorder traces through either detector engine (slapper-replay
// --engine jerk|vote|both), and the jerk/vote trigger comparison.
import Foundation

/// A replayed event plus, for the vote engine, the families that voted in its peak-hold window.
public struct DetectorReplayEvent: Sendable, Equatable {
    public var replay: ReplayEvent
    /// VotingImpactDetector.lastEventVotes for this event (order: VotingImpactDetector.familyNames); nil for jerk.
    public var votes: [Bool]?

    public init(replay: ReplayEvent, votes: [Bool]? = nil) {
        self.replay = replay; self.votes = votes
    }
}

public enum DetectorReplay {
    /// The detector for a slider position (SensitivityScale), fresh state.
    public static func makeDetector(engine: DetectorEngine, slider: Double) -> any ImpactDetecting {
        switch engine {
        case .jerk: ImpactDetector(config: SensitivityScale.detectorConfig(slider: slider))
        case .vote: VotingImpactDetector(config: SensitivityScale.votingConfig(slider: slider))
        }
    }

    /// TraceReplay.run for any detector: `detector` (fresh, or it is reset first) → gate → cooldown, in the order
    /// SlapPipeline uses, so accepted events are the ones the app would play. `gateDetector` is what the gate's
    /// own-playback rule compares against (off in a replay: the recorder plays nothing). The typing context comes
    /// from hid_idle_ms exactly as in TraceReplay.run.
    public static func run(_ trace: RecorderTrace, detector: any ImpactDetecting, gateDetector: DetectorConfig,
                           gate: ImpactGate = ImpactGate(),
                           cooldown: Double = SlapModeSettings().cooldown) -> [DetectorReplayEvent] {
        detector.reset()
        let voting = detector as? VotingImpactDetector
        var cool = Cooldown(interval: cooldown)
        var lastInput: Double?
        var prevIdle: Double?
        var out: [DetectorReplayEvent] = []
        func record(_ e: ImpactEvent) {
            let since = lastInput.map { e.time - $0 }
            let ctx = DetectorContext(secondsSinceHIDInput: since, ownPlaybackActive: false)
            var decision = gate.evaluate(e, context: ctx, detector: gateDetector)
            if decision.isAccepted, !cool.tryFire(at: e.time) { decision = .reject("cooldown") }
            out.append(DetectorReplayEvent(replay: ReplayEvent(event: e, secondsSinceHIDInput: since, decision: decision),
                                           votes: voting?.lastEventVotes))
        }
        for i in trace.samples.indices {
            let s = trace.samples[i]
            let idle = trace.hidIdleMs[i]
            // Only the first row of each 50 Hz HIDIdleTime read dates the last input well (TraceReplay.run).
            if let idle, idle != prevIdle {
                let input = s.t + trace.lagMs[i] / 1000 - idle / 1000
                lastInput = max(lastInput ?? input, input)
            }
            prevIdle = idle
            if let e = detector.process(s) { record(e) }
        }
        if let e = detector.flush() { record(e) }
        return out
    }

    /// Jerk vs vote triggers: events at most `tolerance` seconds apart are the same hit.
    public struct Comparison: Sendable, Equatable {
        /// Index pairs (into a, into b) of the same hit, in time order.
        public var matched: [(a: Int, b: Int)]
        public var onlyA: [Int]
        public var onlyB: [Int]
        /// Mean |Δt| of the matched pairs (s), 0 when none.
        public var meanAbsDT: Double

        public static func == (l: Comparison, r: Comparison) -> Bool {
            l.matched.map(\.a) == r.matched.map(\.a) && l.matched.map(\.b) == r.matched.map(\.b)
                && l.onlyA == r.onlyA && l.onlyB == r.onlyB && l.meanAbsDT == r.meanAbsDT
        }
    }

    /// Greedy matching of two sorted time lists (each event is used at most once; the earlier one advances when
    /// the pair is further apart than `tolerance`, which allows 1 µs of rounding). Unsorted input is sorted by time
    /// first (indices stay original).
    public static func compare(_ a: [Double], _ b: [Double], tolerance: Double = 0.05) -> Comparison {
        let tolerance = tolerance + 1e-6
        let ia = a.indices.sorted { a[$0] < a[$1] }
        let ib = b.indices.sorted { b[$0] < b[$1] }
        var i = 0, j = 0
        var matched: [(a: Int, b: Int)] = []
        var onlyA: [Int] = [], onlyB: [Int] = []
        var sum = 0.0
        while i < ia.count, j < ib.count {
            let ta = a[ia[i]], tb = b[ib[j]]
            if abs(ta - tb) <= tolerance {
                // Prefer the closer partner when the next event of either list is nearer.
                if i + 1 < ia.count, abs(a[ia[i + 1]] - tb) < abs(ta - tb), a[ia[i + 1]] <= tb {
                    onlyA.append(ia[i]); i += 1; continue
                }
                if j + 1 < ib.count, abs(b[ib[j + 1]] - ta) < abs(ta - tb), b[ib[j + 1]] <= ta {
                    onlyB.append(ib[j]); j += 1; continue
                }
                matched.append((ia[i], ib[j]))
                sum += abs(ta - tb)
                i += 1; j += 1
            } else if ta < tb {
                onlyA.append(ia[i]); i += 1
            } else {
                onlyB.append(ib[j]); j += 1
            }
        }
        onlyA.append(contentsOf: ia[i...])
        onlyB.append(contentsOf: ib[j...])
        return Comparison(matched: matched, onlyA: onlyA.sorted(), onlyB: onlyB.sorted(),
                          meanAbsDT: matched.isEmpty ? 0 : sum / Double(matched.count))
    }
}
