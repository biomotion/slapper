// LoopTimerTests.swift — the production tick path: an offline engine with the real clock, so loop ramps are
// advanced by the DeadlineTimer on the audio queue (manual rendering: no device, never audible). Checks the
// ≤ 100 Hz limit under a 1 kHz caller, that the timer stops once everything is settled, timer-driven release,
// and a few edge cases of the API (take-over then dropped start, warm-engine fade-in from silence).
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

@Suite(.serialized) struct LoopTimerTests {
    let dir: FixtureDir
    let dc: LoopKit.Source

    init() throws {
        dir = try FixtureDir()
        dc = try LoopKit.dc(dir, "dc.caf", level: 0.5)
    }

    @Test(.timeLimit(.minutes(1))) func realClockTicksStayAtOrBelow100HzAndStopWhenSettled() throws {
        let engine = try SoundEngine(offlineSampleRate: LoopKit.sr, realTimeClock: true)
        defer { engine.shutdown() }
        try engine.preload([dc.url])
        engine.startLoop(.creak, url: dc.url, gain: 0.5, rate: 0.9, fadeIn: 0.05)
        let t0 = MonotonicClock.now()
        var calls = 0
        while MonotonicClock.now() - t0 < 0.5 {                             // ≈ 1 kHz of updates for 0.5 s
            let phase = MonotonicClock.now() - t0
            engine.updateLoop(.creak, gain: Float(0.5 + 0.3 * sin(2 * .pi * 4 * phase)),
                              rate: Float(1 + 0.1 * sin(2 * .pi * 2 * phase)), ramp: 0.03)
            calls += 1
            usleep(1_000)
        }
        let elapsed = MonotonicClock.now() - t0
        let busy = engine.statistics
        print(String(format: "LOOP TIMER %d updateLoop calls in %.3f s → %d ticks, %d node writes, min spacing %.2f ms",
                     calls, elapsed, busy.loopTicks, busy.loopParamWrites, (busy.minLoopTickSpacing ?? 0) * 1000))
        #expect(calls > 200)
        #expect(Double(busy.loopTicks) <= elapsed * 100 + 2, "\(busy.loopTicks) ticks in \(elapsed) s")
        #expect(busy.loopTicks >= 10)
        #expect((busy.minLoopTickSpacing ?? 0) >= LoopBank.tickInterval - 2e-4)
        #expect(busy.loopParamWrites <= busy.loopTicks)

        // Settled (ramps are 30 ms): the timer stops, no more ticks.
        #expect(waitFor(1) { engine.loopSnapshot.nextTickDue == nil })
        let settled = engine.statistics.loopTicks
        usleep(200_000)
        #expect(engine.statistics.loopTicks == settled)
        #expect(engine.isLoopActive(.creak))

        // Stop: the fade and the release run on the timer alone (nothing renders here).
        engine.stopLoop(.creak, fadeOut: 0.05)
        #expect(waitFor(1) { engine.scheduledLoopVoices == 0 })
        #expect(!engine.loopSnapshot.inUse && engine.statistics.loopReleases == 1)
        #expect(waitFor(1) { engine.loopSnapshot.nextTickDue == nil })
    }

    @Test(.timeLimit(.minutes(1))) func duckReleaseIsTimedByTheTimer() throws {
        let engine = try SoundEngine(offlineSampleRate: LoopKit.sr, realTimeClock: true)
        defer { engine.shutdown() }
        try engine.preload([dc.url])
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        #expect(waitFor(1) { engine.loopSnapshot.nextTickDue == nil && engine.scheduledLoopVoices == 1 })
        engine.duckLoop(.creak, factor: 0.3, duration: 0.15)
        #expect(waitFor(1) { abs(engine.loopSnapshot.slots[0].volume - 0.3) < 1e-6 })
        #expect(waitFor(2) { engine.loopSnapshot.slots[0].volume == 1 })    // window over, ramped back
        #expect(waitFor(1) { engine.loopSnapshot.nextTickDue == nil })
    }

    @Test func takenOverVoiceIsStoppedWhenItsNewStartIsDropped() throws {
        let engine = try SoundEngine(offlineSampleRate: LoopKit.sr, loopVoices: 1)
        try engine.preload([dc.url])
        engine.startLoop("a", url: dc.url, gain: 1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.1)
        engine.stopLoop("a", fadeOut: 5)                                    // slow fade: still playing
        _ = try LoopKit.render(engine, seconds: 0.05)
        engine.q.sync {                                                     // the queue cannot run in between:
            engine.startLoop("b", url: dc.url, gain: 1, fadeIn: 0)          // b takes over a's fading voice …
            engine.stopLoop("b")                                            // … and is dropped before scheduling
        }
        engine.flush()
        #expect(engine.scheduledLoopVoices == 0 && !engine.loopSnapshot.inUse)
        #expect(engine.statistics.loopOrphansStopped == 1)
        #expect(engine.loopSnapshot.counters.steals == 1)
        let out = try LoopKit.render(engine, seconds: 0.2)
        // Stopped at once (no time to fade: rare, all voices busy): only the graph's ≈ 47-frame latency tail is left.
        let last = Measure.span(out, threshold: 0)?.last ?? -1
        #expect(last < 64, "the old loop must not keep playing: last non-zero frame \(last)")
    }

    @Test func fadeInOnAWarmEngineStartsFromSilence() throws {
        // A loop voice that never played, on an engine that has been running: the mixer must not slew from a
        // stale volume (the player default is 1), or the loop would start with a click.
        let engine = try SoundEngine(offlineSampleRate: LoopKit.sr)
        try engine.preload([dc.url])
        engine.warmUp()
        _ = try LoopKit.render(engine, seconds: 0.2)
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0.05)
        let out = try LoopKit.render(engine, seconds: 0.2)
        let x = LoopKit.samples(out)
        let step = LoopKit.maxStep(x)
        #expect(step.step < 1e-3, "onset step \(step.step) at frame \(step.at)")
        let onset = try #require(Measure.firstAbove(out))
        #expect(x[onset] < 0.01)
        #expect(abs(x[x.count - 1] - 0.5) < 1e-6)
    }
}
