// DelayedPlaybackTests.swift — play(_:after:channel:) and cancelDelayed(channel:) on the offline engine
// (manual rendering, virtual clock: never audible, deterministic). render(frames:) starts delayed plays when the
// virtual clock reaches them, so onsets are measured in rendered frames.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr = 48_000.0

@Suite struct DelayedPlaybackTests {
    let dir: FixtureDir
    let click: URL      // 0.1 s stereo 1 kHz, amplitude 0.5, click onset (the first sample is non-zero)
    let left: URL       // 0.1 s, left channel only (right is exactly 0)
    let right: URL      // 0.1 s, right channel only
    let oneSecond: URL  // 1.0 s stereo 440 Hz, amplitude 0.5

    init() throws {
        dir = try FixtureDir()
        click = try dir.sine("click.wav", sampleRate: sr, seconds: 0.1, freqs: [1000, 1000], amps: [0.5, 0.5], onsetClick: true)
        left = try dir.sine("left.wav", sampleRate: sr, seconds: 0.1, freqs: [1000, 1000], amps: [0.5, 0], onsetClick: true)
        right = try dir.sine("right.wav", sampleRate: sr, seconds: 0.1, freqs: [1000, 1000], amps: [0, 0.5], onsetClick: true)
        oneSecond = try dir.sine("one.wav", sampleRate: sr, seconds: 1.0, freqs: [440, 440], amps: [0.5, 0.5])
    }

    func makeEngine(voices: Int = 8, forceMute: Bool = false) throws -> SoundEngine {
        let engine = try SoundEngine(offlineSampleRate: sr, voices: voices, forceMute: forceMute)
        try engine.preload([click, left, right, oneSecond])
        return engine
    }

    /// Frames from a trigger to its first output sample on the offline graph (47 on macOS 27): measured with an
    /// immediate play(_:), so delayed starts can be checked to the frame.
    func graphLatency() throws -> Int {
        let engine = try SoundEngine(offlineSampleRate: sr)
        try engine.preload([click])
        engine.play(SoundRequest(url: click, volume: 1))
        let lat = try #require(Measure.firstAbove(try engine.render(frames: 4_800)))
        #expect(lat < 480, "graph latency \(lat) frames")                     // well under 10 ms
        return lat
    }

    /// Expects the first sample above 0 (from `from` s) at `t` seconds plus the graph latency, ±1 frame,
    /// and within the spec's ±10 ms of `t` itself.
    func expectOnset(_ out: AVAudioPCMBuffer, at t: Double, latency: Int, channel: Int? = nil, from: Double = 0,
                     sourceLocation: SourceLocation = #_sourceLocation) {
        guard let first = Measure.firstAbove(out, channel: channel, from: Int((from * sr).rounded())) else {
            Issue.record("no onset after \(from) s", sourceLocation: sourceLocation)
            return
        }
        let expected = Int((t * sr).rounded()) + latency
        #expect(abs(first - expected) <= 1, "onset frame \(first), expected \(expected)", sourceLocation: sourceLocation)
        #expect(abs(Double(first) / sr - t) <= 0.010, sourceLocation: sourceLocation)
    }

    /// Renders `seconds` in slices of `slice` frames and joins them.
    func render(_ engine: SoundEngine, seconds: Double, slice: AVAudioFrameCount = 4_096) throws -> AVAudioPCMBuffer {
        var parts: [AVAudioPCMBuffer] = []
        var left = AVAudioFrameCount((seconds * sr).rounded())
        while left > 0 {
            let n = min(slice, left)
            parts.append(try engine.render(frames: n))
            left -= n
        }
        return joined(parts)
    }

    // MARK: Timing

    @Test(arguments: [0.2, 0.05, 0.5, 1.25])
    func firstNonZeroSampleIsOnTime(delay: Double) throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: delay, channel: .announcer)
        let out = try render(engine, seconds: delay + 0.3)
        let onset = try #require(Measure.onsetSeconds(out))
        let errorMs = (onset - delay) * 1000
        print(String(format: "delay %.3f s: first non-zero sample at %.4f s (error %+.3f ms; graph latency %d frames)",
                     delay, onset, errorMs, latency))
        #expect(abs(errorMs) <= 10, "onset \(onset) s for delay \(delay) s")
        expectOnset(out, at: delay, latency: latency)                          // frame-accurate after the latency
        #expect(Measure.peak(out) > 0.49)
        #expect(engine.statistics.delayedPlays == 1)
    }

    @Test(arguments: [AVAudioFrameCount(128), 1_000, 4_096])
    func onsetDoesNotDependOnTheRenderSliceSize(slice: AVAudioFrameCount) throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.2, channel: .announcer)
        let out = try render(engine, seconds: 0.5, slice: slice)
        expectOnset(out, at: 0.2, latency: latency)
    }

    @Test func delayIsMeasuredFromTheCallWhileAnotherSoundPlays() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        _ = try render(engine, seconds: 0.3)                                    // time passes before the call
        engine.play(SoundRequest(url: left, volume: 1))                         // the slap: now
        engine.play(SoundRequest(url: right, volume: 1), after: 0.2, channel: .announcer)
        let out = try render(engine, seconds: 0.6)
        expectOnset(out, at: 0, latency: latency, channel: 0)
        expectOnset(out, at: 0.2, latency: latency, channel: 1)
        let slap = try #require(Measure.firstAbove(out, channel: 0))
        let line = try #require(Measure.firstAbove(out, channel: 1))
        #expect(abs(line - slap - 9_600) <= 1)                                  // 200 ms apart
        #expect(engine.statistics.plays == 2)
    }

    @Test(arguments: [0.0, -1.0, Double.nan, -Double.infinity])
    func nonPositiveDelaysPlayImmediately(delay: Double) throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        let t0 = engine.clockNow
        engine.play(SoundRequest(url: click, volume: 1), after: delay, channel: .slap)
        #expect(abs(engine.busyUntil - (t0 + 0.1 + SoundEngine.playbackTail)) < 1e-9)   // like play(_:)
        #expect(engine.pendingDelayed.isEmpty)
        let out = try render(engine, seconds: 0.2)
        #expect(Measure.firstAbove(out) == latency)
        #expect(engine.statistics.plays == 1 && engine.statistics.delayedPlays == 0)
    }

    @Test func playsStartInDueOrder() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        let soft = try dir.sine("soft.wav", sampleRate: sr, seconds: 0.02, freqs: [1000, 1000], amps: [0.1, 0.1], onsetClick: true)
        let mid = try dir.sine("mid.wav", sampleRate: sr, seconds: 0.02, freqs: [1000, 1000], amps: [0.2, 0.2], onsetClick: true)
        let loud = try dir.sine("loud.wav", sampleRate: sr, seconds: 0.02, freqs: [1000, 1000], amps: [0.4, 0.4], onsetClick: true)
        try engine.preload([soft, mid, loud])
        engine.play(SoundRequest(url: soft, volume: 1), after: 0.3, channel: .announcer)
        engine.play(SoundRequest(url: mid, volume: 1), after: 0.1, channel: .announcer)
        engine.play(SoundRequest(url: loud, volume: 1), after: 0.2, channel: .event)
        #expect(engine.pendingDelayed.map(\.due) == engine.pendingDelayed.map(\.due).sorted())
        let out = try render(engine, seconds: 0.5)
        func window(_ t: Double) -> Float { Measure.peak(out, frames: Int(t * sr)..<Int((t + 0.03) * sr)) }
        #expect(abs(window(0.1) - 0.2) < 0.005)
        #expect(abs(window(0.2) - 0.4) < 0.005)
        #expect(abs(window(0.3) - 0.1) < 0.005)
        #expect(Measure.peak(out, frames: 0..<Int(0.1 * sr) - 1) == 0)
        for t in [0.1, 0.2, 0.3] { expectOnset(out, at: t, latency: latency, from: t - 0.05) }
    }

    @Test func equalDueTimesStartOnTheSameFrame() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        let single = Measure.peak(try #require(engine.cachedBuffer(for: click)))
        engine.play(SoundRequest(url: click, volume: 0.25), after: 0.15, channel: .announcer)
        engine.play(SoundRequest(url: click, volume: 0.25), after: 0.15, channel: .event)
        let out = try render(engine, seconds: 0.4)
        #expect(abs(Measure.peak(out) / (single * 0.5) - 1) < 1e-4)            // two coherent copies
        expectOnset(out, at: 0.15, latency: latency)
        #expect(engine.statistics.delayedPlays == 2)
    }

    @Test(arguments: [Float(0.5), 2])
    func rateAndVolumeApplyToDelayedPlays(rate: Float) throws {
        let engine = try makeEngine()
        let source = Measure.peak(try #require(engine.cachedBuffer(for: oneSecond)))
        engine.play(SoundRequest(url: oneSecond, volume: 0.3, rate: rate), after: 0.1, channel: .announcer)
        let out = try render(engine, seconds: 0.1 + 1.0 / Double(rate) + 0.3)
        let expected = 1.0 / Double(rate)
        #expect(abs(Measure.audibleSeconds(out) / expected - 1) < 0.02)
        #expect(abs(Measure.peak(out) / (source * 0.3) - 1) < 0.03)            // varispeed interpolates
        let onset = try #require(Measure.onsetSeconds(out, threshold: 1e-4))
        #expect(abs(onset - 0.1) <= 0.010)
    }

    // MARK: Cancellation

    @Test func cancelledPlayNeverSounds() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.2, channel: .announcer)
        _ = try render(engine, seconds: 0.1)
        engine.cancelDelayed(channel: .announcer)
        #expect(engine.pendingDelayed.isEmpty)
        let out = try render(engine, seconds: 0.6)
        #expect(Measure.span(out, threshold: 0) == nil)                        // not one non-zero sample
        #expect(engine.statistics.plays == 0)
        #expect(!engine.isEngineRunning)                                        // never started for nothing
        #expect(engine.delayCounters == .init(scheduled: 1, fired: 0, cancelled: 1, dropped: 0))
    }

    @Test func cancelOnlyAffectsItsChannel() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        engine.play(SoundRequest(url: left, volume: 1), after: 0.10, channel: .announcer)
        engine.play(SoundRequest(url: left, volume: 1), after: 0.12, channel: .announcer)
        engine.play(SoundRequest(url: right, volume: 1), after: 0.15, channel: .event)
        engine.cancelDelayed(channel: .alarm)                                   // nothing of that channel: no-op
        #expect(engine.pendingDelayed.count == 3)
        engine.cancelDelayed(channel: .announcer)
        #expect(engine.pendingDelayed.map(\.channel) == [.event])
        let out = try render(engine, seconds: 0.5)
        #expect(Measure.peak(out, channel: 0) == 0)                             // both announcer lines are gone
        expectOnset(out, at: 0.15, latency: latency, channel: 1)               // the event plays on time
        #expect(engine.delayCounters == .init(scheduled: 3, fired: 1, cancelled: 2, dropped: 0))
    }

    @Test func cancelWithNilCancelsEveryChannel() throws {
        let engine = try makeEngine()
        for (i, channel) in SoundChannel.allCases.enumerated() {
            engine.play(SoundRequest(url: click, volume: 1), after: 0.05 + 0.01 * Double(i), channel: channel)
        }
        #expect(engine.pendingDelayed.count == SoundChannel.allCases.count)
        engine.cancelDelayed(channel: nil)
        let out = try render(engine, seconds: 0.3)
        #expect(Measure.span(out, threshold: 0) == nil)
        #expect(engine.delayCounters.cancelled == SoundChannel.allCases.count)
    }

    @Test func cancelAfterTheStartLeavesTheSoundPlaying() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: oneSecond, volume: 1), after: 0.1, channel: .announcer)
        let first = try render(engine, seconds: 0.2)                           // started at 0.1
        engine.cancelDelayed(channel: nil)
        let rest = try render(engine, seconds: 0.5)
        #expect(Measure.peak(first) > 0.45)
        #expect(Measure.peak(rest) > 0.45)                                      // not cut off
        #expect(engine.delayCounters == .init(scheduled: 1, fired: 1, cancelled: 0, dropped: 0))
    }

    @Test func cancelledThenRescheduledPlaysOnlyTheNewOne() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.1, channel: .announcer)
        engine.cancelDelayed(channel: .announcer)
        engine.play(SoundRequest(url: click, volume: 1), after: 0.25, channel: .announcer)
        let out = try render(engine, seconds: 0.5)
        expectOnset(out, at: 0.25, latency: latency)
        #expect(engine.statistics.delayedPlays == 1)
    }

    // MARK: busyUntil

    @Test func busyUntilIsAnnouncedAtScheduleTimeAndRetractedOnCancel() throws {
        let engine = try makeEngine()
        #expect(engine.busyUntil == 0)
        let t0 = engine.clockNow
        engine.play(SoundRequest(url: click, volume: 1))                        // 0.1 s now
        let slapBusy = t0 + 0.1 + SoundEngine.playbackTail
        #expect(abs(engine.busyUntil - slapBusy) < 1e-9)
        engine.play(SoundRequest(url: oneSecond, volume: 1, rate: 2), after: 0.2, channel: .announcer)
        let lineBusy = t0 + 0.2 + 0.5 + SoundEngine.playbackTail
        #expect(abs(engine.busyUntil - lineBusy) < 1e-9)                         // before play(after:) returned
        engine.cancelDelayed(channel: .announcer)
        #expect(abs(engine.busyUntil - slapBusy) < 1e-9)                         // retracted at once
        engine.flush()
        #expect(abs(engine.busyUntil - slapBusy) < 1e-9)
    }

    @Test func busyUntilStaysCoveredAcrossTheStart() throws {
        let engine = try makeEngine()
        let t0 = engine.clockNow
        engine.play(SoundRequest(url: oneSecond, volume: 1), after: 0.2, channel: .announcer)
        let announced = t0 + 0.2 + 1.0 + SoundEngine.playbackTail
        #expect(abs(engine.busyUntil - announced) < 1e-9)
        var previous = engine.busyUntil
        for _ in 0..<10 {                                                       // 0.5 s in 50 ms steps
            _ = try engine.render(frames: 2_400)
            #expect(engine.busyUntil >= previous - 1e-12)                       // never dips
            previous = engine.busyUntil
        }
        #expect(abs(engine.busyUntil - announced) <= 1 / sr)                     // started on its due frame
        #expect(engine.pendingDelayed.isEmpty)
    }

    @Test func uncachedClipIsDecodedAheadAndAnnounced() throws {
        let engine = try makeEngine()
        let late = try dir.sine("late44.wav", sampleRate: 44_100, seconds: 0.4, freqs: [330], amps: [0.4], onsetClick: true)
        let t0 = engine.clockNow
        engine.q.suspend()                                                      // hold the queue: observe the call alone
        engine.play(SoundRequest(url: late, volume: 1), after: 0.2, channel: .announcer)
        #expect(engine.busyUntil == 0)                                          // length unknown at the call
        engine.q.resume()
        engine.flush()                                                          // decoded on the queue
        #expect(engine.cachedBuffer(for: late) != nil)
        #expect(engine.statistics.plays == 0)                                   // decoded, not started
        let seconds = Double(try #require(engine.cachedBuffer(for: late)).frameLength) / sr
        #expect(abs(engine.busyUntil - (t0 + 0.2 + seconds + SoundEngine.playbackTail)) < 1e-9)
        let out = try render(engine, seconds: 0.8)
        let onset = try #require(Measure.onsetSeconds(out, threshold: 1e-3))
        #expect(abs(onset - 0.2) <= 0.010)
    }

    @Test func missingFileIsDroppedWithoutPlaying() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: dir.path("missing.caf"), volume: 1), after: 0.1, channel: .announcer)
        engine.flush()
        #expect(engine.pendingDelayed.isEmpty)
        #expect(engine.busyUntil == 0)
        let out = try render(engine, seconds: 0.3)
        #expect(Measure.span(out, threshold: 0) == nil)
        #expect(engine.statistics.plays == 0)
        #expect(engine.delayCounters == .init(scheduled: 1, fired: 0, cancelled: 0, dropped: 1))
    }

    // MARK: Engine policy

    @Test func pendingPlayKeepsTheEngineFromIdling() throws {
        let engine = try makeEngine()
        engine.idleSuspendSeconds = 0.05
        engine.play(SoundRequest(url: click, volume: 1))                        // starts the engine; ends at 0.1
        engine.play(SoundRequest(url: click, volume: 1), after: 0.4, channel: .announcer)
        engine.flush()
        _ = try render(engine, seconds: 0.3)                                    // idle since 0.1, but a play is due
        #expect(!engine.suspendIfIdleNow())
        let out = try render(engine, seconds: 0.2)                              // 0.3...0.5: starts at 0.4
        #expect(Measure.peak(out) > 0.49)
        #expect(engine.statistics.engineStarts == 1)
        _ = try render(engine, seconds: 0.2)                                    // 0.7 ≥ 0.5 + 0.05
        #expect(engine.suspendIfIdleNow())
    }

    @Test func delayedPlayRestartsAnIdlePausedEngine() throws {
        let latency = try graphLatency()
        let engine = try makeEngine()
        engine.idleSuspendSeconds = 0.05
        engine.play(SoundRequest(url: click, volume: 1))
        _ = try render(engine, seconds: 0.2)
        #expect(engine.suspendIfIdleNow())
        engine.play(SoundRequest(url: click, volume: 1), after: 0.1, channel: .announcer)
        let out = try render(engine, seconds: 0.3)
        expectOnset(out, at: 0.1, latency: latency)
        #expect(engine.statistics.engineStarts == 2)
    }

    @Test func forcedMuteIsBitExactSilenceForDelayedPlays() throws {
        let engine = try makeEngine(forceMute: true)
        engine.masterVolume = 1
        engine.play(SoundRequest(url: oneSecond, volume: 1))
        engine.play(SoundRequest(url: click, volume: 1), after: 0.1, channel: .announcer)
        engine.play(SoundRequest(url: oneSecond, volume: 1, rate: 1.5), after: 0.3, channel: .event)
        let out = try render(engine, seconds: 1.5)
        #expect(engine.mixerOutputVolume == 0)
        #expect(Measure.span(out, threshold: 0) == nil)                        // not one non-zero sample
        #expect(engine.statistics.plays == 3 && engine.statistics.delayedPlays == 2)
    }

    @Test func shutdownDropsPendingPlays() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1))
        let busy = engine.busyUntil
        engine.play(SoundRequest(url: oneSecond, volume: 1), after: 0.2, channel: .announcer)
        #expect(engine.busyUntil > busy)
        engine.shutdown()
        #expect(engine.pendingDelayed.isEmpty)
        #expect(engine.busyUntil == busy)                                       // the announcement is retracted
        engine.play(SoundRequest(url: click, volume: 1), after: 0.1, channel: .announcer)   // ignored
        engine.cancelDelayed(channel: nil)
        engine.flush()
        #expect(engine.pendingDelayed.isEmpty)
        #expect(engine.statistics.plays == 1 && engine.statistics.delayedPlays == 0)   // only the immediate one
        #expect(throws: SoundEngineError.shutDown) { _ = try engine.render(frames: 128) }
    }

    @Test func runawaySchedulingIsCapped() throws {
        let engine = try makeEngine()
        for i in 0..<(SoundEngine.maxPendingDelayed + 10) {
            engine.play(SoundRequest(url: click, volume: 0.01), after: 1 + Double(i) * 0.001, channel: .announcer)
        }
        #expect(engine.pendingDelayed.count == SoundEngine.maxPendingDelayed)
        engine.cancelDelayed(channel: nil)
        engine.play(SoundRequest(url: click, volume: 0.01), after: 0.1, channel: .announcer)
        #expect(engine.pendingDelayed.count == 1)                               // room again after the cancel
    }

    @Test func absurdDelaysAreClamped() throws {
        let engine = try makeEngine()
        let t0 = engine.clockNow
        engine.play(SoundRequest(url: click, volume: 1), after: .infinity, channel: .announcer)
        let pending = try #require(engine.pendingDelayed.first)
        #expect(abs(pending.due - (t0 + SoundEngine.maxDelaySeconds)) < 1e-6)
        let out = try render(engine, seconds: 0.2)                              // renders without stalling
        #expect(Measure.span(out, threshold: 0) == nil)
        engine.cancelDelayed(channel: nil)
    }

    @Test func concurrentSchedulingAndCancellingAreSafe() throws {
        let engine = try makeEngine()
        let urls = [click, left, right]
        let channels: [SoundChannel] = [.announcer, .event, .slap]
        DispatchQueue.concurrentPerform(iterations: 300) { i in
            switch i % 5 {
            case 0: engine.cancelDelayed(channel: channels[i % 3])
            case 1: engine.play(SoundRequest(url: urls[i % 3], volume: 0.05))
            default: engine.play(SoundRequest(url: urls[i % 3], volume: 0.05), after: Double(i % 7) * 0.01 + 0.001,
                                 channel: channels[i % 3])
            }
            _ = engine.busyUntil
        }
        engine.flush()
        _ = try render(engine, seconds: 0.3)
        let c = engine.delayCounters
        #expect(engine.pendingDelayed.isEmpty)
        #expect(c.scheduled == c.fired + c.cancelled + c.dropped)
        #expect(engine.statistics.delayedPlays == c.fired)
        #expect(engine.statistics.plays == c.fired + 60)
        #expect(engine.activeVoiceCount <= 8)
    }
}
