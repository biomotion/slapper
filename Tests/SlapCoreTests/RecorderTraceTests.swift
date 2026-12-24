import Foundation
import Testing
@testable import SlapCore

/// Renders samples as a slap-recorder CSV (same header and number formats as probe-kit/accel/slap-recorder).
func recorderCSV(_ samples: [IMUSample], hidIdleMs: (Int) -> Double = { _ in 5000 }) -> String {
    var s = RecorderTrace.header + "\n"
    let t0 = samples.first?.t ?? 0
    for (i, x) in samples.enumerated() {
        s += String(format: "%.6f,%d,%.5f,%.5f,%.5f,%.3f,%.5f,%.2f,%.0f,%.3f\n",
                    x.t - t0, Int(x.seq), x.x, x.y, x.z, 36.5, 0.0, 0.0, hidIdleMs(i), 0.4)
    }
    return s
}

@Suite("RecorderTrace")
struct RecorderTraceTests {
    @Test("parses the recorder header and rows; -1 idle means unknown")
    func parse() throws {
        let csv = """
        t_s,seq,x_g,y_g,z_g,temp_c,lin_g,jerk_gps,hid_idle_ms,lag_ms
        0.000000,100,0.07500,0.00400,-1.00600,36.512,0.00000,0.00,-1,0.412
        0.001250,101,0.07510,0.00390,-1.00610,36.512,0.00012,0.21,35,0.398
        0.002500,102,0.07490,0.00410,-1.00590,36.512,0.00020,0.33,40,5.100

        """
        let tr = try RecorderTrace.parse(csv)
        #expect(tr.samples.count == 3)
        #expect(tr.samples[1] == IMUSample(t: 0.00125, x: 0.0751, y: 0.0039, z: -1.0061, seq: 101))
        #expect(tr.hidIdleMs == [nil, 35, 40])
        #expect(tr.lagMs[2] == 5.1)
        #expect(tr.seqGaps == 0)
        #expect(abs(tr.rateHz - 800) < 1e-6)
    }

    @Test("columns are found by name; CRLF tolerated; optional columns may be missing")
    func flexible() throws {
        let tr = try RecorderTrace.parse("z_g,x_g,y_g,t_s\r\n-1,0.1,0.2,5\r\n-1,0.1,0.2,5.00125\r\n")
        #expect(tr.samples.count == 2)
        #expect(tr.samples[0] == IMUSample(t: 5, x: 0.1, y: 0.2, z: -1))
        #expect(tr.hidIdleMs == [nil, nil])
        #expect(!tr.hasSeq)
    }

    @Test("errors: empty, missing columns, bad rows")
    func errors() {
        #expect(throws: TraceError.empty) { try RecorderTrace.parse("") }
        #expect(throws: TraceError.missingColumns(["x_g", "z_g"])) { try RecorderTrace.parse("t_s,y_g\n0,1\n") }
        #expect(throws: TraceError.badRow(line: 3, reason: "non-numeric t_s/x_g/y_g/z_g")) {
            try RecorderTrace.parse("t_s,x_g,y_g,z_g\n0,0,0,-1\n0.1,abc,0,-1\n")
        }
        #expect(throws: TraceError.self) { try RecorderTrace.parse("t_s,x_g,y_g,z_g\n0,0\n") }
    }

    @Test("sequence gaps are counted against the dominant step")
    func seqGaps() throws {
        var s = Synth(seed: 30)
        var samples = s.trace(duration: 1)
        for i in samples.indices { samples[i].seq = UInt16(truncatingIfNeeded: 65000 + i * 8) }   // 100 Hz-style step, wraps
        samples.remove(at: 300)
        samples.remove(at: 500)
        let tr = try RecorderTrace.parse(recorderCSV(samples))
        #expect(tr.seqGaps == 2)
    }

    @Test("replay: a slap far from typing is accepted, the same slap right after a key press is rejected")
    func replayGate() throws {
        var s = Synth(seed: 31)
        let samples = s.trace(duration: 4, extra: impulses([Impulse(t0: 1.0, amplitude: 0.35), Impulse(t0: 3.0, amplitude: 0.35)]))
        // A key press 30 ms before the second hit: idle drops to 0 at 2.97 s and grows from there.
        let csv = recorderCSV(samples) { i in
            let t = Double(i) / 800
            return t < 2.97 ? 5000 : (t - 2.97) * 1000
        }
        let tr = try RecorderTrace.parse(csv)
        let events = TraceReplay.run(tr, config: .preset(.high))
        try #require(events.count == 2)
        #expect(events[0].decision == .accept)
        #expect(events[1].decision == .reject("typing"))
        let since = try #require(events[1].secondsSinceHIDInput)
        #expect(abs(since - 0.03) < 0.005)
        // Same trace, unknown idle (recorder wrote -1): nothing is gated.
        let unknown = try RecorderTrace.parse(recorderCSV(samples) { _ in -1 })
        #expect(TraceReplay.run(unknown, config: .preset(.high)).map(\.decision) == [.accept, .accept])
    }

    @Test("replay applies the app's cooldown after the gate: a ringing slap that triggers twice plays once")
    func replayCooldown() throws {
        var s = Synth(seed: 33)
        // 30 Hz ringing with τ = 0.25 s re-crosses the threshold after the refractory period.
        let samples = s.trace(duration: 4, extra: impulses([Impulse(t0: 1.5, amplitude: 1.0, frequency: 30, decay: 0.25)]))
        let tr = try RecorderTrace.parse(recorderCSV(samples))
        let events = TraceReplay.run(tr, config: .preset(.high))
        try #require(events.count >= 2)                     // the detector does fire twice
        #expect(events[0].decision == .accept)
        #expect(events.dropFirst().allSatisfy { $0.decision == .reject("cooldown") })
        // Same order as SlapPipeline.evaluate: gate, then Cooldown(AppSettings().cooldown).
        var cooldown = Cooldown(interval: AppSettings().cooldown)
        let gate = ImpactGate()
        let app = events.filter { e in
            gate.evaluate(e.event, context: DetectorContext(secondsSinceHIDInput: e.secondsSinceHIDInput),
                          detector: .preset(.high)).isAccepted && cooldown.tryFire(at: e.event.time)
        }
        #expect(events.filter { $0.decision.isAccepted }.count == app.count)
        // cooldown 0 disables it: every gate-accepted event counts.
        let raw = TraceReplay.run(tr, config: .preset(.high), cooldown: 0)
        #expect(raw.map(\.event) == events.map(\.event))
        #expect(raw.allSatisfy { $0.decision.isAccepted })
    }

    @Test("replay: the recorder's 50 Hz hid_idle staircase does not shift the input time late")
    func replayIdleStaircase() throws {
        var s = Synth(seed: 34)
        let samples = s.trace(duration: 7, extra: impulses([Impulse(t0: 5.09, amplitude: 0.35)]))
        // slap-recorder reads HIDIdleTime every 20 ms (here at 0.007 + 0.02·n s of arrival time) and writes
        // that value on every row until the next read. Key press at 5.000 s, earlier input 10 s before start.
        let key = 5.0
        let csv = recorderCSV(samples) { i in
            let arrival = Double(i) / 800 + 0.0004
            let tick = ((arrival - 0.007) / 0.02).rounded(.down) * 0.02 + 0.007
            return (tick >= key ? tick - key : tick + 10) * 1000
        }
        let tr = try RecorderTrace.parse(csv)
        let events = TraceReplay.run(tr, config: .preset(.high))
        try #require(events.count == 1)
        // The app sees HIDIdleTime at the trigger: 90 ms > typingWindow (80 ms), so the 0.35 g tap is accepted.
        let since = try #require(events[0].secondsSinceHIDInput)
        #expect(abs(since - 0.090) < 0.002)
        #expect(events[0].decision == .accept)
    }

    @Test("replay of a CSV matches running the detector on the samples directly")
    func replayMatchesDetector() throws {
        var s = Synth(seed: 32)
        let samples = s.trace(duration: 5, extra: impulses([Impulse(t0: 1.0, amplitude: 0.8), Impulse(t0: 2.5, amplitude: 2.0)]))
        let tr = try RecorderTrace.parse(recorderCSV(samples))
        for p in SensitivityPreset.allCases {
            let direct = detect(tr.samples, p)
            let replay = TraceReplay.run(tr, config: .preset(p)).map(\.event)
            #expect(direct == replay)
        }
        #expect(TraceReplay.run(tr, config: .preset(.high)).map(\.event.tier) == [.slap, .punch])
    }
}
