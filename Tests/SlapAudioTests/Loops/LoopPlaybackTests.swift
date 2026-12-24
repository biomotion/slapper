// LoopPlaybackTests.swift — loops on the offline manual-rendering engine (virtual clock: never audible,
// deterministic). render(frames:) runs the loop ticks every LoopBank.tickInterval of virtual time, so ramps are
// measured sample by sample: seamless wraps, ramps without jumps that follow the one-pole curve, the loop period
// at other rates, ducking, release to exact silence, one-shots that cannot steal a loop, and bit-exact mute.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr = LoopKit.sr
private func frame(_ t: Double) -> Int { LoopKit.frame(t) }

@Suite struct LoopPlaybackTests {
    let dir: FixtureDir
    let dc: LoopKit.Source          // 0.1 s, constant 0.5: the output is the envelope × 0.5
    let dcQuarter: LoopKit.Source   // 0.1 s, constant 0.25
    let print4410: LoopKit.Source   // 4410-frame seamless fingerprint, both channels
    let printLeft: LoopKit.Source   // the same on the left channel only
    let burst: LoopKit.Source       // 0.1 s period marker
    let rightTone: URL              // 1 s one-shot, right channel only

    init() throws {
        dir = try FixtureDir()
        dc = try LoopKit.dc(dir, "dc.caf", level: 0.5)
        dcQuarter = try LoopKit.dc(dir, "dc25.caf", level: 0.25)
        print4410 = try LoopKit.fingerprint(dir, "print.caf")
        printLeft = try LoopKit.fingerprint(dir, "printL.caf", rightSilent: true)
        burst = try LoopKit.burst(dir, "burst.caf")
        rightTone = try dir.sine("right.wav", sampleRate: sr, seconds: 1, freqs: [440, 440], amps: [0, 0.5])
    }

    func makeEngine(voices: Int = 8, loopVoices: Int = SoundEngine.loopVoiceCount, forceMute: Bool = false) throws -> SoundEngine {
        let engine = try SoundEngine(offlineSampleRate: sr, voices: voices, loopVoices: loopVoices, forceMute: forceMute)
        try engine.preload([dc.url, dcQuarter.url, print4410.url, printLeft.url, burst.url, rightTone])
        return engine
    }

    // MARK: Seamless wrap

    @Test func wrapIsSampleExactAtRateOne() throws {
        let engine = try makeEngine()
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0)
        #expect(engine.isLoopActive(.siren))
        let out = try LoopKit.render(engine, seconds: 1.0)
        let left = LoopKit.samples(out), right = LoopKit.samples(out, channel: 1)
        let onset = try #require(Measure.firstAbove(out))
        #expect(onset < 480, "loop onset \(onset) frames")
        // From 50 ms on (well past any mixer volume slew): x[i] == source[i − k] for ten wraps, no gap, no overlap.
        let range = frame(0.05)..<Int(out.frameLength)
        let fit = LoopKit.alignment(left, print4410, range: range)
        #expect(fit.maxError < 1e-6, "max error \(fit.maxError) at offset \(fit.offset)")
        #expect(range.count / print4410.frames >= 9)
        #expect(left == right)
        #expect(engine.busyUntil == 0)
        #expect(engine.voiceNodes.allSatisfy { !$0.player.isPlaying } || engine.activeVoiceCount == 0)
        #expect(engine.loopVoiceNodes[0].varispeed.bypass)                 // rate 1: varispeed bypassed
        let stats = engine.statistics
        #expect(stats.loopStarts == 1 && stats.plays == 0)
    }

    @Test(arguments: [Float(0.8), 1.1, 1.6])
    func wrapIsContinuousThroughTheVarispeed(rate: Float) throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: print4410.url, gain: 1, rate: rate, fadeIn: 0)
        let out = try LoopKit.render(engine, seconds: 1.0)
        let x = LoopKit.samples(out)
        #expect(!engine.loopVoiceNodes[0].varispeed.bypass && engine.loopVoiceNodes[0].varispeed.rate == rate)
        let range = frame(0.05)..<x.count
        let step = LoopKit.maxStep(x, in: range)
        let natural = print4410.maxStep() * rate
        #expect(step.step <= natural * 1.05 + 1e-4, "max step \(step.step) at \(step.at), natural \(natural)")
        // No dropout anywhere: every 10 ms window carries the loop's energy.
        let window = 480
        var rms: [Float] = []
        for w in stride(from: range.lowerBound, to: x.count - window, by: window) {
            var s: Float = 0
            for i in w..<(w + window) { s += x[i] * x[i] }
            rms.append((s / Float(window)).squareRoot())
        }
        let mean = rms.reduce(0, +) / Float(rms.count)
        #expect(rms.min()! > 0.6 * mean, "min window rms \(rms.min()!) vs mean \(mean)")
    }

    // MARK: Rate

    @Test(arguments: [Float(0.5), 0.8, 1, 1.25, 2])
    func rateSetsTheLoopPeriod(rate: Float) throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: burst.url, gain: 1, rate: rate, fadeIn: 0)
        let out = try LoopKit.render(engine, seconds: 1.5)
        let onsets = LoopKit.onsets(LoopKit.samples(out))
        let spacings = zip(onsets, onsets.dropFirst()).map { $1 - $0 }
        let expected = Double(burst.frames) / Double(rate)
        #expect(spacings.count >= 6)
        #expect(spacings.allSatisfy { abs(Double($0) - expected) <= 2 }, "spacings \(spacings), expected \(expected)")
    }

    @Test func rateRampChangesThePeriodWithoutRestarting() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: burst.url, gain: 1, rate: 0.8, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.5)
        engine.updateLoop(.creak, gain: 1, rate: 2, ramp: 0.1)
        let out = try LoopKit.render(engine, seconds: 1.0)
        let onsets = LoopKit.onsets(LoopKit.samples(out)).filter { $0 > frame(0.2) }   // ramp done (99 % at 0.1 s)
        let spacings = zip(onsets, onsets.dropFirst()).map { $1 - $0 }
        #expect(spacings.count >= 4)
        #expect(spacings.allSatisfy { abs($0 - 2_400) <= 2 }, "spacings \(spacings)")
        #expect(engine.statistics.loopStarts == 1)
        #expect(abs(engine.loopVoiceNodes[0].varispeed.rate - 2) < 1e-6)
    }

    // MARK: Gain ramps

    @Test func gainRampHasNoJumpsAndFollowsTheOnePole() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        let before = try LoopKit.render(engine, seconds: 0.2)
        engine.updateLoop(.creak, gain: 0.2, rate: 1, ramp: 0.2)
        let after = try LoopKit.render(engine, seconds: 0.5)
        let x = LoopKit.samples(joined([before, after]))
        let t0 = Int(before.frameLength)
        let env = { (t: Double) in x[t0 + frame(t)] / 0.5 }
        let onePole = { (t: Double) in Float(0.2 + 0.8 * exp(-t * log(100.0) / 0.2)) }
        // No step anywhere: a jump of the gain would show as a step of up to 0.4 here.
        let step = LoopKit.maxStep(x, in: frame(0.05)..<x.count)
        #expect(step.step < 1e-3, "max step \(step.step) at \(step.at)")
        // The envelope follows the one-pole (sampled 2 ms after a tick, once the mixer has slewed to it); the
        // mixer's own ≤ 25 ms slew alone would have reached 0.2 long before t = 0.1 s.
        for t in [0.05, 0.1, 0.15, 0.2] {
            #expect(abs(env(t + 0.002) - onePole(t)) < 0.01, "t = \(t): envelope \(env(t + 0.002)), one-pole \(onePole(t))")
        }
        #expect(env(0.1) > 0.25)
        // Monotone, and exact once settled.
        let ramp = Array(x[t0..<(t0 + frame(0.3))])
        #expect(zip(ramp, ramp.dropFirst()).allSatisfy { $1 <= $0 + 1e-7 })
        #expect(abs(env(0.45) - 0.2) < 1e-6)
    }

    @Test func gainRampUpIsSmoothToo() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 0.1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.1)
        engine.updateLoop(.creak, gain: 0.9, rate: 1, ramp: 0.05)
        let out = try LoopKit.render(engine, seconds: 0.3)
        let x = LoopKit.samples(out)
        #expect(LoopKit.maxStep(x).step < 1e-3)
        #expect(abs(x[frame(0.052)] / 0.5 - (0.9 - 0.8 * 0.01)) < 0.01)
        #expect(abs(x[frame(0.25)] - 0.45) < 1e-6)
    }

    @Test func fadeInIsSmoothAndStopEndsInExactSilence() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 0.8, fadeIn: 0.1)
        let fadeIn = try LoopKit.render(engine, seconds: 0.3)
        let a = LoopKit.samples(fadeIn)
        let onset = try #require(Measure.firstAbove(fadeIn))
        #expect(LoopKit.maxStep(a).step < 1e-3, "fade-in max step \(LoopKit.maxStep(a))")
        #expect(a[onset + frame(0.03)] / 0.5 < 0.8 * 0.8, "still fading in at 30 ms")
        #expect(abs(a[onset + frame(0.102)] / 0.5 - 0.8 * 0.99) < 0.01)
        #expect(abs(a[frame(0.29)] - 0.4) < 1e-6)

        let t = engine.clockNow
        engine.stopLoop(.creak, fadeOut: 0.08)
        #expect(!engine.isLoopActive(.creak))                               // at once
        #expect(engine.loopsAudibleUntil >= t + SoundEngine.playbackTail)   // the fade is still audible
        engine.stopLoop(.creak, fadeOut: 0.08)                              // idempotent
        let fadeOut = try LoopKit.render(engine, seconds: 0.5)
        let b = LoopKit.samples(fadeOut)
        let all = LoopKit.samples(joined([fadeIn, fadeOut]))
        #expect(LoopKit.maxStep(all).step < 1e-3, "fade-out max step \(LoopKit.maxStep(all))")
        // 90 % of the fade at half its time (sampled 2 ms after the tick, once the mixer has slewed to it).
        #expect(abs(b[frame(0.042)] / 0.5 - 0.8 * 0.1) < 0.01, "half the fade: \(b[frame(0.042)] / 0.5)")
        let lastNonZero = try #require(Measure.span(fadeOut, threshold: 0)?.last)
        #expect(Double(lastNonZero) / sr < 0.08 + 0.011, "last non-zero sample at \(Double(lastNonZero) / sr) s")
        #expect(b[frame(0.13)...].allSatisfy { $0 == 0 })
        #expect(engine.scheduledLoopVoices == 0 && !engine.loopSnapshot.inUse)
        #expect(engine.statistics.loopReleases == 1)
        #expect(!engine.loopVoiceNodes[0].player.isPlaying)
        let later = try LoopKit.render(engine, seconds: 0.5)
        #expect(Measure.span(later, threshold: 0) == nil)
        #expect(engine.loopSnapshot.nextTickDue == nil)                     // no ticks while nothing ramps
    }

    // MARK: Ducking

    @Test func duckLowersTheLoopAndRampsBack() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.1)
        engine.duckLoop(.creak, factor: 0.3, duration: 0.3)
        let out = try LoopKit.render(engine, seconds: 1.0)
        let x = LoopKit.samples(out)
        let env = { (t: Double) in x[frame(t)] / 0.5 }
        #expect(LoopKit.maxStep(x).step < 1e-3)
        #expect(abs(env(0.042) - 0.307) < 0.02, "attack: \(env(0.042))")
        #expect(abs(env(0.25) - 0.3) < 1e-4)
        #expect(abs(env(0.3 + LoopBank.duckRelease / 2 + 0.002) - 0.93) < 0.02, "release: \(env(0.452))")
        #expect(abs(env(0.95) - 1) < 1e-4)
        #expect(engine.isLoopActive(.creak))
    }

    @Test func loopStartedDuringADuckStartsDucked() throws {
        let engine = try makeEngine()
        engine.duckLoop(.creak, factor: 0.3, duration: 0.5)
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        let out = try LoopKit.render(engine, seconds: 1.2)
        let x = LoopKit.samples(out)
        #expect(abs(x[frame(0.2)] - 0.15) < 1e-4)
        #expect(abs(x[frame(1.15)] - 0.5) < 1e-3)
        #expect(LoopKit.maxStep(x, in: frame(0.05)..<x.count).step < 1e-3)
    }

    // MARK: Coexistence with one-shots

    @Test func nineOneShotsDoNotStealTheLoop() throws {
        let engine = try makeEngine(voices: 8)
        engine.startLoop(.siren, url: printLeft.url, gain: 1, fadeIn: 0)
        let head = try LoopKit.render(engine, seconds: 0.1)
        // Volume 1: a one-shot voice of a running engine slews from its previous volume (the pre-roll's 1) for up
        // to 25 ms, so another volume would not give 8 exact copies (M1 behaviour, not what this test is about).
        for _ in 0..<9 { engine.play(SoundRequest(url: rightTone, volume: 1)) }
        engine.flush()
        #expect(engine.statistics.steals == 1)                              // inside the one-shot pool only
        #expect(engine.activeVoiceCount == 8)
        let body = try LoopKit.render(engine, seconds: 0.5)
        let out = joined([head, body])
        let left = LoopKit.samples(out), right = LoopKit.samples(out, channel: 1)
        let fit = LoopKit.alignment(left, printLeft, range: frame(0.05)..<left.count)
        #expect(fit.maxError < 1e-6, "loop disturbed: max error \(fit.maxError)")
        let copies = Measure.peak(body, channel: 1) / 0.5
        #expect(abs(copies - 8) < 1e-2, "right = \(copies) × one voice; onsets \(LoopKit.onsets(right, threshold: 0.001, quiet: 100))")
        #expect(right[..<frame(0.1)].allSatisfy { $0 == 0 })
        #expect(engine.isLoopActive(.siren) && engine.loopVoiceNodes[0].player.isPlaying)
    }

    @Test func loopsNeverExtendBusyUntil() throws {
        let engine = try makeEngine()
        let t0 = engine.clockNow
        engine.startLoop(.creak, url: dc.url, gain: 0.5, fadeIn: 0.05)
        #expect(engine.loopsAudibleUntil == t0 + SoundEngine.playbackTail)  // announced before the queue ran
        _ = try LoopKit.render(engine, seconds: 1)
        #expect(engine.busyUntil == 0)
        let t1 = engine.clockNow
        #expect(engine.loopsAudibleUntil == t1 + SoundEngine.playbackTail)
        engine.play(SoundRequest(url: rightTone, volume: 0.5))              // one-shots keep their semantics
        #expect(abs(engine.busyUntil - (t1 + 1 + SoundEngine.playbackTail)) < 1e-9)
        engine.updateLoop(.creak, gain: 0, rate: 1, ramp: 0.05)
        _ = try LoopKit.render(engine, seconds: 0.3)
        let silentUntil = engine.loopsAudibleUntil
        #expect(silentUntil > t1 + SoundEngine.playbackTail && silentUntil < t1 + 0.06 + SoundEngine.playbackTail,
                "\(silentUntil - t1)")
        #expect(engine.isLoopActive(.creak))                                // silent but still running
        engine.masterVolume = 0.5                                           // nothing audible: unchanged
        #expect(engine.loopsAudibleUntil == silentUntil)
    }

    @Test func masterVolumeScalesLoopsAndZeroIsSilent() throws {
        let engine = try makeEngine()
        engine.masterVolume = 0.5
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        let a = try LoopKit.render(engine, seconds: 0.2)
        #expect(abs(LoopKit.samples(a)[frame(0.15)] - 0.25) < 1e-6)
        let t = engine.clockNow
        engine.masterVolume = 0
        #expect(engine.loopsAudibleUntil == t + SoundEngine.playbackTail)   // audible up to the change
        _ = try engine.render(frames: 4_096)                                // the mixer ramps across one slice
        let b = try LoopKit.render(engine, seconds: 0.3)
        #expect(Measure.span(b, threshold: 0) == nil)
        #expect(engine.isLoopActive(.creak))
    }

    @Test func muteIsBitExactSilenceForLoopsToo() throws {
        let engine = try makeEngine(forceMute: true)
        engine.startLoop(.creak, url: print4410.url, gain: 1, rate: 1.3, fadeIn: 0.02)
        engine.startLoop(.siren, url: dc.url, gain: 1, fadeIn: 0)
        engine.play(SoundRequest(url: rightTone, volume: 1))
        engine.play(SoundRequest(url: rightTone, volume: 1), after: 0.2, channel: .announcer)
        var parts = [try LoopKit.render(engine, seconds: 0.3)]
        engine.updateLoop(.creak, gain: 0.7, rate: 0.9, ramp: 0.1)
        engine.duckLoop(.siren, factor: 0.3, duration: 0.2)
        parts.append(try LoopKit.render(engine, seconds: 0.4))
        engine.stopLoop(.creak)
        engine.stopLoop(.siren, fadeOut: 0)
        parts.append(try LoopKit.render(engine, seconds: 0.4))
        let out = joined(parts)
        #expect(engine.isEngineRunning && engine.mixerOutputVolume == 0)
        #expect(Measure.span(out, threshold: 0) == nil)                     // not a single non-zero sample
        #expect(engine.statistics.loopStarts == 2 && engine.statistics.loopReleases == 2)
        #expect(engine.statistics.delayedPlays == 1)
    }

    // MARK: Retarget, revive, crossfade, no-ops

    @Test func retargetWithTheSameFileKeepsTheBufferRunning() throws {
        let engine = try makeEngine()
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0)
        let a = try LoopKit.render(engine, seconds: 0.25)
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0.05)
        let b = try LoopKit.render(engine, seconds: 0.5)
        let x = LoopKit.samples(joined([a, b]))
        let fit = LoopKit.alignment(x, print4410, range: frame(0.05)..<x.count)   // one offset across the call
        #expect(fit.maxError < 1e-6)
        #expect(engine.statistics.loopStarts == 1)
        #expect(engine.loopSnapshot.counters.retargets == 1)
    }

    @Test func restartingAFadingLoopRevivesItInPlace() throws {
        let engine = try makeEngine()
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0)
        let a = try LoopKit.render(engine, seconds: 0.25)
        let before = LoopKit.alignment(LoopKit.samples(a), print4410, range: frame(0.05)..<Int(a.frameLength))
        engine.stopLoop(.siren, fadeOut: 0.5)
        let b = try LoopKit.render(engine, seconds: 0.1)
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0.05)
        #expect(engine.isLoopActive(.siren))
        let c = try LoopKit.render(engine, seconds: 0.5)
        let x = LoopKit.samples(joined([a, b, c]))
        let tail = frame(0.25 + 0.1 + 0.2)..<x.count                         // faded back in by then
        let after = LoopKit.alignment(x, print4410, range: tail)
        #expect(after.maxError < 1e-6 && after.offset == before.offset, "offset \(before.offset) → \(after.offset)")
        #expect(LoopKit.maxStep(x, in: frame(0.05)..<x.count).step <= print4410.maxStep() + 1e-3)
        #expect(engine.statistics.loopStarts == 1 && engine.statistics.loopReleases == 0)
        #expect(engine.loopSnapshot.counters.revivals == 1)
    }

    @Test func anotherFileCrossfadesAndReleasesTheOldVoice() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        let a = try LoopKit.render(engine, seconds: 0.2)
        engine.startLoop(.creak, url: dcQuarter.url, gain: 1, fadeIn: 0.1)
        engine.flush()
        #expect(engine.scheduledLoopVoices == 2)
        let b = try LoopKit.render(engine, seconds: 0.5)
        let x = LoopKit.samples(joined([a, b]))
        let step = LoopKit.maxStep(x, in: frame(0.05)..<x.count)
        #expect(step.step < 1e-3, "max step \(step.step) at \(Double(step.at) / sr) s: \(x[max(0, step.at - 3)...(step.at + 3)])")
        #expect(abs(x[x.count - 10] - 0.25) < 1e-6)
        #expect(engine.scheduledLoopVoices == 1)
        let stats = engine.statistics
        #expect(stats.loopStarts == 2 && stats.loopReleases == 1)
        #expect(engine.loopSnapshot.counters.crossfades == 1)
        #expect(engine.isLoopActive(.creak))
    }

    @Test func updateAndStopOfALoopThatIsNotRunningAreNoOps() throws {
        let engine = try makeEngine()
        engine.updateLoop(.siren, gain: 1, rate: 2, ramp: 0.05)
        engine.stopLoop(.siren)
        engine.flush()
        #expect(!engine.isLoopActive(.siren) && !engine.loopSnapshot.inUse)
        #expect(!engine.isEngineRunning)                                    // nothing started the engine
        #expect(engine.loopsAudibleUntil == 0)
        let out = try LoopKit.render(engine, seconds: 0.1)
        #expect(Measure.span(out, threshold: 0) == nil)
    }

    // MARK: Update rate

    @Test func parameterUpdatesStayAtOrBelow100Hz() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 0.5, rate: 0.9, fadeIn: 0)
        var parts: [AVAudioPCMBuffer] = []
        for k in 0..<1_000 {                                                // 1 kHz of updates for 1 s
            let phase = Double(k) / 1_000
            engine.updateLoop(.creak, gain: Float(0.5 + 0.3 * sin(2 * .pi * 3 * phase)),
                              rate: Float(1 + 0.1 * sin(2 * .pi * phase)), ramp: 0.02)
            parts.append(try engine.render(frames: 48))
        }
        let stats = engine.statistics
        #expect(stats.loopTicks <= 101, "\(stats.loopTicks) ticks in 1 s")
        #expect(stats.loopTicks >= 95)
        #expect(stats.loopParamWrites <= stats.loopTicks)
        #expect((stats.minLoopTickSpacing ?? 0) >= LoopBank.tickInterval - 1.1e-5, "\(String(describing: stats.minLoopTickSpacing))")
        let x = LoopKit.samples(joined(parts))
        #expect(LoopKit.maxStep(x, in: frame(0.05)..<x.count).step < 1e-3)  // 1 kHz calls, still no zipper
    }

    // MARK: Engine policy

    @Test func idlePolicyWaitsForTheLastLoop() throws {
        let engine = try makeEngine()
        engine.idleSuspendSeconds = 0.2
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 1)
        #expect(!engine.suspendIfIdleNow())                                 // a loop voice is in use
        engine.stopLoop(.creak, fadeOut: 0.05)
        _ = try LoopKit.render(engine, seconds: 0.15)                       // released at about 0.07 s
        #expect(!engine.loopSnapshot.inUse)
        #expect(!engine.suspendIfIdleNow())                                 // idle counts from the release
        _ = try LoopKit.render(engine, seconds: 0.2)
        #expect(engine.suspendIfIdleNow())
        #expect(!engine.isEngineRunning)
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)           // restarts the engine
        let out = try LoopKit.render(engine, seconds: 0.1)
        #expect(engine.isEngineRunning && Measure.peak(out) > 0.49)
    }

    @Test func outputRateChangeRestartsTheLoop() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: burst.url, gain: 1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.3)
        try engine.simulateOutputChange(sampleRate: 44_100)
        #expect(engine.isEngineRunning && engine.canonicalFormat.sampleRate == 44_100)
        #expect(engine.statistics.loopRestarts == 1)
        let out = try LoopKit.render(engine, seconds: 1.0, sampleRate: 44_100)
        #expect(out.format.sampleRate == 44_100)
        let onsets = LoopKit.onsets(LoopKit.samples(out))
        let spacings = zip(onsets, onsets.dropFirst()).map { $1 - $0 }
        #expect(spacings.count >= 6 && spacings.allSatisfy { abs($0 - 4_410) <= 2 }, "spacings \(spacings)")
        #expect(engine.isLoopActive(.creak))
        engine.stopLoop(.creak)
        _ = try LoopKit.render(engine, seconds: 0.3, sampleRate: 44_100)
        #expect(engine.scheduledLoopVoices == 0)
    }

    @Test func missingFileLeavesTheLoopInactive() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dir.path("missing.caf"), gain: 1)
        engine.flush()                                                      // the queue tried and failed
        #expect(!engine.isLoopActive(.creak))
        #expect(engine.loopSnapshot.counters.failed == 1 && !engine.isEngineRunning)
        #expect(engine.loopsAudibleUntil < engine.clockNow + SoundEngine.playbackTail)
    }

    @Test func uncachedLoopIsDecodedOnTheQueue() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        let late = try LoopKit.dc(dir, "late.caf", level: 0.4)
        engine.startLoop(.creak, url: late.url, gain: 1, fadeIn: 0)
        let out = try LoopKit.render(engine, seconds: 0.2)
        #expect(engine.cachedBuffer(for: late.url) != nil)
        #expect(abs(LoopKit.samples(out)[frame(0.15)] - 0.4) < 1e-6)
    }

    @Test func evictionNeverStopsOrDropsAPlayingLoop() throws {
        let engine = try makeEngine()
        engine.startLoop(.siren, url: print4410.url, gain: 1, fadeIn: 0)
        _ = try LoopKit.render(engine, seconds: 0.1)
        engine.cacheLimitBytes = 1
        let extra = try dir.sine("extra.wav", sampleRate: sr, seconds: 0.2, freqs: [330], amps: [0.3])
        try engine.preload([extra])                                         // trims every unprotected clip
        #expect(engine.cachedBuffer(for: print4410.url) != nil)             // the loop's clip is protected
        #expect(engine.cachedBuffer(for: dc.url) == nil)
        engine.evictCache(keeping: [])                                      // explicit: released, still playing
        #expect(engine.cachedBuffer(for: print4410.url) == nil)
        let out = try LoopKit.render(engine, seconds: 0.3)
        let fit = LoopKit.alignment(LoopKit.samples(out), print4410, range: 0..<Int(out.frameLength))
        #expect(fit.maxError < 1e-6)
    }

    @Test func busyLoopVoicesRefuseAndAFadingVoiceIsTakenOver() throws {
        let engine = try makeEngine(loopVoices: 2)
        engine.startLoop("a", url: dc.url, gain: 0.5, fadeIn: 0)
        engine.startLoop("b", url: dcQuarter.url, gain: 1, fadeIn: 0)
        engine.startLoop("c", url: print4410.url, gain: 1, fadeIn: 0)       // refused (logged)
        #expect(!engine.isLoopActive("c") && engine.isLoopActive("a") && engine.isLoopActive("b"))
        let first = try LoopKit.render(engine, seconds: 0.2)
        #expect(abs(LoopKit.samples(first)[frame(0.15)] - 0.5) < 1e-6)      // 0.25 + 0.25
        engine.stopLoop("a", fadeOut: 2)
        engine.startLoop("c", url: dc.url, gain: 1, fadeIn: 0)              // takes over a's fading voice
        #expect(engine.isLoopActive("c"))
        let out = try LoopKit.render(engine, seconds: 0.2)
        #expect(abs(LoopKit.samples(out)[frame(0.15)] - 0.75) < 1e-6)        // b 0.25 + c 0.5
        #expect(engine.loopSnapshot.counters.steals == 1 && engine.loopSnapshot.counters.refused == 1)
        #expect(engine.statistics.loopStarts == 3)
    }

    @Test func shutdownStopsLoopsAndLaterCallsAreIgnored() throws {
        let engine = try makeEngine()
        engine.startLoop(.creak, url: dc.url, gain: 1, fadeIn: 0)
        engine.duckLoop(.creak, factor: 0.5, duration: 5)
        _ = try LoopKit.render(engine, seconds: 0.1)
        let until = engine.loopsAudibleUntil
        engine.shutdown()
        #expect(!engine.isLoopActive(.creak) && !engine.loopSnapshot.inUse)
        engine.startLoop(.creak, url: dc.url, gain: 1)
        engine.updateLoop(.creak, gain: 1, rate: 1)
        engine.duckLoop(.creak, factor: 0.1, duration: 1)
        engine.stopLoop(.creak)
        engine.flush()
        #expect(!engine.isLoopActive(.creak))
        #expect(engine.loopsAudibleUntil <= until)
        #expect(throws: SoundEngineError.shutDown) { _ = try engine.render(frames: 128) }
    }

    @Test func concurrentLoopCallsAreSafe() throws {
        let engine = try makeEngine(loopVoices: 3)
        let ids: [LoopID] = ["a", "b", "c", "d"]
        let urls = [dc.url, print4410.url]
        DispatchQueue.concurrentPerform(iterations: 400) { i in
            let id = ids[i % ids.count]
            switch i % 5 {
            case 0: engine.startLoop(id, url: urls[i % 2], gain: 0.2, rate: i % 3 == 0 ? 1 : 1.2, fadeIn: 0.01)
            case 1: engine.updateLoop(id, gain: Float(i % 10) / 10, rate: 0.9, ramp: 0.02)
            case 2: engine.duckLoop(id, factor: 0.5, duration: 0.05)
            case 3: engine.stopLoop(id, fadeOut: 0.01)
            default:
                engine.masterVolume = Float(i % 7) / 7
                _ = engine.loopsAudibleUntil
                _ = engine.isLoopActive(id)
            }
        }
        engine.flush()
        #expect(engine.scheduledLoopVoices <= 3)
        _ = try LoopKit.render(engine, seconds: 0.2)
        for id in ids { engine.stopLoop(id, fadeOut: 0.01) }
        _ = try LoopKit.render(engine, seconds: 0.2)
        #expect(!engine.loopSnapshot.inUse && engine.scheduledLoopVoices == 0)
        let s = engine.loopSnapshot.counters, stats = engine.statistics
        #expect(s.starts + s.revivals >= 1)
        #expect(stats.loopReleases + stats.loopOrphansStopped <= stats.loopStarts)
        engine.shutdown()
    }
}
