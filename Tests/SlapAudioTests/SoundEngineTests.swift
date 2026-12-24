// SoundEngineTests.swift — SoundEngine on the offline manual-rendering engine (no audio device, never audible).
// The offline engine has a virtual clock that advances only in render(frames:), so voice and busyUntil
// bookkeeping is deterministic.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr48 = 48_000.0

@Suite struct DecodingTests {
    let dir: FixtureDir
    init() throws { dir = try FixtureDir() }

    @Test func preloadOfMissingFileThrows() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let missing = dir.path("missing.wav")
        let error = #expect(throws: SoundEngineError.self) { try engine.preload([missing]) }
        guard case .unreadable(let url, _)? = error else {
            Issue.record("expected .unreadable, got \(String(describing: error))")
            return
        }
        #expect(url == missing.standardizedFileURL)
        #expect(engine.cachedCount == 0)
    }

    @Test func nonAudioAndEmptyFilesThrow() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let text = dir.path("notes.wav")
        try Data("not audio".utf8).write(to: text)
        let empty = try dir.sine("empty.wav", sampleRate: sr48, seconds: 0, freqs: [440], amps: [0.5])
        #expect(throws: SoundEngineError.self) { try engine.preload([text]) }
        let error = #expect(throws: SoundEngineError.self) { try engine.preload([empty]) }
        #expect(error == .empty(empty.standardizedFileURL))
    }

    @Test func goodFilesAreCachedEvenWhenAnotherFails() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let good = try dir.sine("good.wav", sampleRate: sr48, seconds: 0.2, freqs: [440], amps: [0.5])
        #expect(throws: SoundEngineError.self) { try engine.preload([dir.path("missing.caf"), good]) }
        #expect(engine.cachedBuffer(for: good) != nil)
        try engine.preload([good, good])                 // already cached: no-op
        #expect(engine.cachedCount == 1)
    }

    @Test func monoIsDuplicatedIntoBothChannels() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let url = try dir.sine("mono44.wav", sampleRate: 44_100, seconds: 0.5, freqs: [440], amps: [0.5])
        try engine.preload([url])
        let b = try #require(engine.cachedBuffer(for: url))
        #expect(b.format.channelCount == 2)
        #expect(b.format.sampleRate == sr48)
        #expect(!b.format.isInterleaved && b.format.commonFormat == .pcmFormatFloat32)
        #expect(abs(Int(b.frameLength) - 24_000) <= 64)
        #expect(Measure.maxChannelDifference(b) == 0)
        #expect(abs(Measure.peak(b, channel: 0) - 0.5) < 0.01)

        engine.play(SoundRequest(url: url, volume: 1))
        let out = try engine.render(frames: 4_800)
        #expect(Measure.peak(out) > 0.4)
        #expect(Measure.maxChannelDifference(out) == 0)
    }

    @Test func stereoChannelsArePreserved() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let same = try dir.sine("st48.caf", sampleRate: sr48, seconds: 0.5, freqs: [440, 660], amps: [0.5, 0.25])
        let resampled = try dir.sine("st44.wav", sampleRate: 44_100, seconds: 0.5, freqs: [440, 660], amps: [0.5, 0.25])
        try engine.preload([same, resampled])

        let a = try #require(engine.cachedBuffer(for: same))
        #expect(a.frameLength == 24_000)
        let reference = FixtureDir.sineBuffer(sampleRate: sr48, frames: 24_000, freqs: [440, 660], amps: [0.5, 0.25])
        var maxError: Float = 0
        for c in 0..<2 {
            for i in 0..<24_000 { maxError = max(maxError, abs(a.floatChannelData![c][i] - reference.floatChannelData![c][i])) }
        }
        #expect(maxError == 0)                           // same rate: samples untouched

        let b = try #require(engine.cachedBuffer(for: resampled))
        #expect(b.format.sampleRate == sr48 && b.format.channelCount == 2)
        #expect(abs(Int(b.frameLength) - 24_000) <= 64)
        #expect(abs(Measure.peak(b, channel: 0) - 0.5) < 0.01)
        #expect(abs(Measure.peak(b, channel: 1) - 0.25) < 0.01)
    }

    @Test func compressedFileDecodesCompletely() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let url = try dir.sine("aac.m4a", sampleRate: 44_100, seconds: 1.0, freqs: [440], amps: [0.5])
        try engine.preload([url])
        let b = try #require(engine.cachedBuffer(for: url))
        let seconds = Double(b.frameLength) / b.format.sampleRate
        #expect(abs(seconds - 1.0) < 0.05, "decoded \(seconds) s")
        #expect(b.format.channelCount == 2 && b.format.sampleRate == sr48)
        #expect(Measure.maxChannelDifference(b) == 0)
    }
}

@Suite struct PlaybackTests {
    let dir: FixtureDir
    let oneSecond: URL      // 48 kHz stereo 440 Hz, amplitude 0.5, 1.0 s
    let halfSecond: URL     // 48 kHz mono 440 Hz, amplitude 0.5, 0.5 s
    let short: URL          // 48 kHz mono 0.2 s

    init() throws {
        dir = try FixtureDir()
        oneSecond = try dir.sine("one.wav", sampleRate: sr48, seconds: 1.0, freqs: [440, 440], amps: [0.5, 0.5])
        halfSecond = try dir.sine("half.wav", sampleRate: sr48, seconds: 0.5, freqs: [440], amps: [0.5])
        short = try dir.sine("short.wav", sampleRate: sr48, seconds: 0.2, freqs: [440], amps: [0.5])
    }

    func makeEngine(voices: Int = 8) throws -> SoundEngine {
        let engine = try SoundEngine(offlineSampleRate: sr48, voices: voices)
        try engine.preload([oneSecond, halfSecond, short])
        return engine
    }

    @Test(arguments: [Float(1), 0.5, 0.25, 0.1])
    func outputPeakScalesLinearlyWithVolume(volume: Float) throws {
        let engine = try makeEngine()
        let source = Measure.peak(try #require(engine.cachedBuffer(for: oneSecond)))
        engine.play(SoundRequest(url: oneSecond, volume: volume))
        let out = try engine.render(frames: 14_400)
        let ratio = Measure.peak(out) / (source * volume)
        #expect(abs(ratio - 1) < 1e-4, "peak ratio \(ratio)")
    }

    @Test func masterVolumeScalesOutput() throws {
        let engine = try makeEngine()
        let source = Measure.peak(try #require(engine.cachedBuffer(for: oneSecond)))
        engine.masterVolume = 0.5
        #expect(engine.masterVolume == 0.5)
        engine.play(SoundRequest(url: oneSecond, volume: 0.8))
        let out = try engine.render(frames: 14_400)
        #expect(abs(Measure.peak(out) / (source * 0.4) - 1) < 1e-4)
        #expect(engine.mixerOutputVolume == 0.5)

        // A change while playing is ramped across one render slice (de-zippering), then it is exact.
        engine.masterVolume = 0
        let ramp = try engine.render(frames: 4_096)      // = maximumFrameCount: one slice
        #expect(Measure.peak(ramp) > 0)
        let silent = try engine.render(frames: 4_800)
        #expect(Measure.peak(silent) == 0)              // outputVolume 0 is bit-exact silence

        engine.masterVolume = 2
        #expect(engine.masterVolume == 1)
        engine.masterVolume = -1
        #expect(engine.masterVolume == 0)
        engine.masterVolume = .nan
        #expect(engine.masterVolume == 0)
    }

    @Test func masterVolumeZeroBeforeStartIsSilentFromTheFirstSample() throws {
        let engine = try makeEngine()
        engine.masterVolume = 0
        engine.play(SoundRequest(url: oneSecond, volume: 1))
        let out = try engine.render(frames: 24_000)
        #expect(engine.isEngineRunning)
        #expect(Measure.span(out, threshold: 0) == nil)  // not a single non-zero sample
    }

    @Test func nineOverlappingPlaysOnEightVoicesStealOne() throws {
        let engine = try makeEngine(voices: 8)
        let source = Measure.peak(try #require(engine.cachedBuffer(for: oneSecond)))
        for _ in 0..<9 { engine.play(SoundRequest(url: oneSecond, volume: 0.1)) }
        engine.flush()
        #expect(engine.activeVoiceCount == 8)
        let stats = engine.statistics
        #expect(stats.plays == 9)
        #expect(stats.steals == 1)
        #expect(stats.lastVoice == 0)                    // the voice that started earliest is stolen
        // All voices start on the same render cycle and the stolen voice restarts its buffer: 8 coherent copies.
        let out = try engine.render(frames: 9_600)
        let copies = Measure.peak(out) / (source * 0.1)
        #expect(abs(copies - 8) < 1e-3, "output = \(copies) × one voice")
    }

    @Test func leastRecentlyUsedIdleVoiceThenOldestIsStolen() throws {
        // Timeline (s): v0 short 0.0-0.2 | v1 short 0.5-0.7 | v2 one 0.5-1.5 | v0 one 0.6-1.6 | v1 one 0.8-1.8 | steal v2
        let engine = try makeEngine(voices: 3)
        engine.play(SoundRequest(url: short, volume: 0.1))
        engine.flush()
        #expect(engine.statistics.lastVoice == 0)
        _ = try engine.render(frames: 24_000)            // t = 0.5: voice 0 is idle again
        engine.play(SoundRequest(url: short, volume: 0.1))
        engine.flush()
        #expect(engine.statistics.lastVoice == 1)        // never-used voices before the recently used one
        engine.play(SoundRequest(url: oneSecond, volume: 0.1))
        engine.flush()
        #expect(engine.statistics.lastVoice == 2)
        _ = try engine.render(frames: 4_800)             // t = 0.6: only voice 0 is idle
        engine.play(SoundRequest(url: oneSecond, volume: 0.1))
        engine.flush()
        #expect(engine.statistics.lastVoice == 0)
        _ = try engine.render(frames: 9_600)             // t = 0.8: only voice 1 is idle
        engine.play(SoundRequest(url: oneSecond, volume: 0.1))
        engine.flush()
        #expect(engine.statistics.lastVoice == 1)
        #expect(engine.statistics.steals == 0)
        _ = try engine.render(frames: 4_800)             // t = 0.9
        engine.play(SoundRequest(url: oneSecond, volume: 0.1))   // all three busy: steal the earliest start (v2)
        engine.flush()
        #expect(engine.statistics.lastVoice == 2)
        #expect(engine.statistics.steals == 1)
        #expect(engine.activeVoiceCount == 3)
    }

    @Test func busyUntilMath() throws {
        let engine = try makeEngine()
        #expect(engine.busyUntil == 0)
        let t0 = engine.clockNow
        engine.play(SoundRequest(url: oneSecond, volume: 0.5))
        #expect(abs(engine.busyUntil - (t0 + 1.0 + 0.2)) < 1e-9)   // published before play() returns
        engine.play(SoundRequest(url: halfSecond, volume: 0.5, rate: 2))
        engine.flush()
        #expect(abs(engine.busyUntil - (t0 + 1.2)) < 1e-9)          // max(previous, t0 + 0.25 + 0.2)
        _ = try engine.render(frames: 48_000)
        let t1 = engine.clockNow
        #expect(abs(t1 - (t0 + 1)) < 1e-9)
        engine.play(SoundRequest(url: oneSecond, volume: 0.5, rate: 0.5))
        #expect(abs(engine.busyUntil - (t1 + 2.0 + 0.2)) < 1e-9)
        engine.flush()
        #expect(abs(engine.busyUntil - (t1 + 2.2)) < 1e-9)
    }

    @Test(arguments: [Float(0.5), 1, 2])
    func rateChangesRenderedDuration(rate: Float) throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: halfSecond, volume: 1, rate: rate))
        engine.flush()
        #expect(engine.voiceNodes[0].varispeed.bypass == (rate == 1))
        #expect(engine.voiceNodes[0].varispeed.rate == rate)
        let out = try engine.render(frames: 72_000)       // 1.5 s
        let seconds = Measure.audibleSeconds(out)
        let expected = 0.5 / Double(rate)
        #expect(abs(seconds / expected - 1) < 0.02, "rate \(rate): \(seconds) s, expected \(expected) s")
    }

    @Test func requestValuesAreSanitized() {
        #expect(SoundEngine.sanitizedRate(.nan) == 1)
        #expect(SoundEngine.sanitizedRate(0) == 1)
        #expect(SoundEngine.sanitizedRate(-2) == 1)
        #expect(SoundEngine.sanitizedRate(10) == 4)
        #expect(SoundEngine.sanitizedRate(0.1) == 0.25)
        #expect(SoundEngine.sanitizedRate(1.1) == 1.1)
        #expect(SoundEngine.sanitizedVolume(.nan) == 0)
        #expect(SoundEngine.sanitizedVolume(-1) == 0)
        #expect(SoundEngine.sanitizedVolume(3) == 1)
        #expect(SoundEngine.sanitizedVolume(0.3) == 0.3)
    }

    @Test func uncachedURLIsDecodedOnFirstPlay() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let url = try dir.sine("late.wav", sampleRate: 22_050, seconds: 0.3, freqs: [330], amps: [0.4])
        engine.play(SoundRequest(url: url, volume: 1))
        let out = try engine.render(frames: 9_600)
        #expect(engine.cachedBuffer(for: url) != nil)
        #expect(Measure.peak(out) > 0.35)
        #expect(engine.busyUntil > 0)
        engine.play(SoundRequest(url: dir.path("missing.wav"), volume: 1))   // logged and ignored
        engine.flush()
        #expect(engine.statistics.plays == 1)
    }

    @Test func engineStartsLazilyAndIdleSuspendPausesIt() throws {
        let engine = try makeEngine()
        #expect(!engine.isEngineRunning)
        #expect(Measure.peak(try engine.render(frames: 4_800)) == 0)
        engine.idleSuspendSeconds = 0.5
        #expect(engine.idleSuspendSeconds == 0.5)
        engine.play(SoundRequest(url: short, volume: 1))          // 0.2 s clip
        engine.flush()
        #expect(engine.isEngineRunning)
        _ = try engine.render(frames: 14_400)                     // t = 0.3 s: not idle long enough
        #expect(!engine.suspendIfIdleNow())
        _ = try engine.render(frames: 24_000)                     // t = 0.8 s ≥ 0.2 + 0.5
        #expect(engine.suspendIfIdleNow())
        #expect(!engine.isEngineRunning)
        #expect(Measure.peak(try engine.render(frames: 4_800)) == 0)
        engine.play(SoundRequest(url: short, volume: 1))          // restarts and re-prerolls
        let out = try engine.render(frames: 4_800)
        #expect(engine.isEngineRunning)
        #expect(Measure.peak(out) > 0.4)
        let stats = engine.statistics
        #expect(stats.engineStarts == 2 && stats.idlePauses == 1)
        engine.idleSuspendSeconds = .infinity
        _ = try engine.render(frames: 48_000)
        #expect(!engine.suspendIfIdleNow())
        engine.idleSuspendSeconds = 1e12                         // "never" as well (no DispatchTime overflow)
        #expect(!engine.suspendIfIdleNow())
        engine.idleSuspendSeconds = -5
        #expect(engine.idleSuspendSeconds == 0)
        #expect(engine.suspendIfIdleNow())
    }

    @Test func warmUpStartsTheEngine() throws {
        let engine = try makeEngine()
        engine.warmUp()
        #expect(engine.isEngineRunning)
        #expect(engine.statistics.engineStarts == 1)
        engine.play(SoundRequest(url: short, volume: 1))
        #expect(Measure.peak(try engine.render(frames: 4_800)) > 0.4)
        #expect(engine.statistics.engineStarts == 1)
    }

    @Test func configurationChangeReconvertsCacheAndRestarts() throws {
        let engine = try SoundEngine(offlineSampleRate: sr48)
        let mono44 = try dir.sine("cfg44.wav", sampleRate: 44_100, seconds: 1.0, freqs: [440], amps: [0.5])
        try engine.preload([mono44, oneSecond])
        #expect(engine.cachedBuffer(for: mono44)?.format.sampleRate == sr48)
        engine.play(SoundRequest(url: mono44, volume: 1))
        _ = try engine.render(frames: 4_800)
        #expect(engine.isEngineRunning)

        try engine.simulateOutputChange(sampleRate: 44_100)
        #expect(engine.statistics.configChanges == 1)
        #expect(engine.canonicalFormat.sampleRate == 44_100)
        #expect(engine.isEngineRunning)                           // it had been running: restarted
        for url in [mono44, oneSecond] {
            let b = try #require(engine.cachedBuffer(for: url))
            #expect(b.format.sampleRate == 44_100 && b.format.channelCount == 2)
            #expect(abs(Int(b.frameLength) - 44_100) <= 64)
        }
        engine.play(SoundRequest(url: oneSecond, volume: 1))
        let out = try engine.render(frames: 66_150)                // 1.5 s at 44.1 kHz
        #expect(out.format.sampleRate == 44_100)
        #expect(abs(Measure.audibleSeconds(out) - 1.0) < 0.02)
        #expect(abs(Measure.peak(out) - 0.5) < 0.01)
    }

    @Test func configurationChangeDoesNotStartAnIdleEngine() throws {
        let engine = try makeEngine()
        try engine.simulateOutputChange(sampleRate: 44_100)
        #expect(!engine.isEngineRunning)
        #expect(engine.cachedBuffer(for: oneSecond)?.format.sampleRate == 44_100)
        engine.play(SoundRequest(url: oneSecond, volume: 1))
        #expect(Measure.peak(try engine.render(frames: 4_410)) > 0.4)
    }

    @Test func shutdownIsIdempotent() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: oneSecond, volume: 1))
        _ = try engine.render(frames: 4_800)
        let busy = engine.busyUntil
        engine.shutdown()
        engine.shutdown()
        #expect(!engine.isEngineRunning)
        #expect(engine.cachedCount == 0)
        engine.play(SoundRequest(url: oneSecond, volume: 1))      // ignored, no crash
        engine.warmUp()
        engine.masterVolume = 0.3
        engine.idleSuspendSeconds = 1
        engine.flush()
        #expect(!engine.isEngineRunning)
        #expect(engine.busyUntil == busy)
        #expect(engine.statistics.plays == 1)
        #expect(throws: SoundEngineError.shutDown) { try engine.preload([oneSecond]) }
        #expect(throws: SoundEngineError.shutDown) { _ = try engine.render(frames: 128) }
    }

    @Test func concurrentCallersAreSafe() throws {
        let engine = try makeEngine()
        let urls = [oneSecond, halfSecond, short]
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            engine.masterVolume = Float(i % 10) / 10
            engine.play(SoundRequest(url: urls[i % 3], volume: 0.1, rate: i % 2 == 0 ? 1 : 1.5))
            _ = engine.busyUntil
            _ = engine.masterVolume
        }
        engine.flush()
        #expect(engine.statistics.plays == 200)
        #expect(engine.activeVoiceCount <= 8)
        #expect((0...1).contains(engine.masterVolume))
        _ = try engine.render(frames: 9_600)
        engine.shutdown()
    }

    @Test func muteEnvironmentParsing() {
        #expect(!SoundEngine.muteRequested(nil))
        #expect(!SoundEngine.muteRequested(""))
        #expect(!SoundEngine.muteRequested("0"))
        #expect(!SoundEngine.muteRequested("false"))
        #expect(SoundEngine.muteRequested("1"))
        #expect(SoundEngine.muteRequested("yes"))
    }
}
