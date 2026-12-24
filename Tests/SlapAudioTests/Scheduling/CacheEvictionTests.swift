// CacheEvictionTests.swift — cachedBytes accounting and evictCache(keeping:) on the offline engine.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr = 48_000.0
/// Decoded canonical audio: Float32 × 2 channels.
private let bytesPerFrame = 8

@Suite struct CacheEvictionTests {
    let dir: FixtureDir
    let a: URL      // 1.0 s stereo 48 kHz float (same layout as the cache: no conversion)
    let b: URL      // 0.5 s mono 44.1 kHz (resampled, duplicated to stereo)
    let c: URL      // 0.25 s stereo 48 kHz

    init() throws {
        dir = try FixtureDir()
        a = try dir.sine("a.wav", sampleRate: sr, seconds: 1.0, freqs: [440, 440], amps: [0.5, 0.5])
        b = try dir.sine("b.wav", sampleRate: 44_100, seconds: 0.5, freqs: [550], amps: [0.5])
        c = try dir.sine("c.caf", sampleRate: sr, seconds: 0.25, freqs: [660, 660], amps: [0.5, 0.5])
    }

    func makeEngine() throws -> SoundEngine {
        let engine = try SoundEngine(offlineSampleRate: sr)
        try engine.preload([a, b, c])
        return engine
    }

    func bytes(_ engine: SoundEngine, _ url: URL) throws -> Int {
        AudioDecoder.byteCount(try #require(engine.cachedBuffer(for: url)))
    }

    @Test func cachedBytesCountsTheDecodedBuffers() throws {
        let fresh = try SoundEngine(offlineSampleRate: sr)
        #expect(fresh.cachedBytes == 0)
        let engine = try makeEngine()
        let total = try bytes(engine, a) + bytes(engine, b) + bytes(engine, c)
        #expect(engine.cachedBytes == total)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
        // ≈ 375 KB per second (48 000 frames × 8 bytes), with at most maxSlackFrames of spare capacity per clip.
        let content = (48_000 + 24_000 + 12_000) * bytesPerFrame
        let slack = 3 * Int(AudioDecoder.maxSlackFrames) * bytesPerFrame
        #expect(engine.cachedBytes >= content - 64 * bytesPerFrame && engine.cachedBytes <= content + slack,
                "cachedBytes \(engine.cachedBytes), content \(content)")
        print("cachedBytes for 1.75 s of audio: \(engine.cachedBytes) bytes (content \(content))")
    }

    @Test func decodedBuffersAreRightSized() throws {
        let engine = try makeEngine()
        for url in [a, b, c] {
            let buffer = try #require(engine.cachedBuffer(for: url))
            #expect(buffer.frameCapacity - buffer.frameLength <= AudioDecoder.maxSlackFrames,
                    "\(url.lastPathComponent): capacity \(buffer.frameCapacity), length \(buffer.frameLength)")
        }
        // read() alone over-allocates by a read chunk: the same-layout file is the case compaction fixes.
        let raw = try AudioDecoder.read(a, maxSeconds: 60)
        #expect(raw.frameCapacity > raw.frameLength + AudioDecoder.maxSlackFrames)
        let compact = try AudioDecoder.compacted(raw)
        #expect(compact.frameCapacity == compact.frameLength && compact.frameLength == raw.frameLength)
        for ch in 0..<Int(raw.format.channelCount) {
            for i in stride(from: 0, to: Int(raw.frameLength), by: 997) {
                #expect(compact.floatChannelData![ch][i] == raw.floatChannelData![ch][i])
            }
        }
    }

    @Test func byteCountMatchesTheAllocation() throws {
        let stereo = AVAudioPCMBuffer(pcmFormat: AudioDecoder.canonicalFormat(sampleRate: sr), frameCapacity: 1_000)!
        #expect(AudioDecoder.byteCount(stereo) == 8_000)
        let mono = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!, frameCapacity: 1_000)!
        #expect(AudioDecoder.byteCount(mono) == 4_000)
        let interleaved = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sr, channels: 2, interleaved: true)!
        #expect(AudioDecoder.byteCount(AVAudioPCMBuffer(pcmFormat: interleaved, frameCapacity: 1_000)!) == 4_000)
    }

    @Test func evictKeepsOnlyTheGivenURLs() throws {
        let engine = try makeEngine()
        let keep = try bytes(engine, a)
        let before = engine.cachedBytes
        engine.evictCache(keeping: [a])                                     // blocks until done
        #expect(engine.cachedCount == 1)
        #expect(engine.cachedBuffer(for: a) != nil)
        #expect(engine.cachedBuffer(for: b) == nil && engine.cachedBuffer(for: c) == nil)
        #expect(engine.cachedBytes == keep && engine.cachedBytes < before)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
        engine.evictCache(keeping: [a])                                     // idempotent
        #expect(engine.cachedBytes == keep)
    }

    @Test func evictedClipsAreDecodedAgain() throws {
        let engine = try makeEngine()
        let oldB = try #require(engine.cachedBuffer(for: b))
        let oldC = try #require(engine.cachedBuffer(for: c))
        engine.evictCache(keeping: [a])

        // preload() no longer skips it: a new buffer with the same content.
        try engine.preload([b])
        let newB = try #require(engine.cachedBuffer(for: b))
        #expect(newB !== oldB)
        #expect(newB.frameLength == oldB.frameLength)
        #expect(abs(Measure.peak(newB) - Measure.peak(oldB)) < 1e-6)

        // play() of an evicted clip: its length is unknown (busyUntil waits for the decode), then it sounds.
        #expect(engine.busyUntil == 0)
        engine.q.suspend()                                                  // hold the queue: observe the call alone
        engine.play(SoundRequest(url: c, volume: 1))
        #expect(engine.busyUntil == 0)
        engine.q.resume()
        let out = try engine.render(frames: 24_000)
        #expect(Measure.peak(out) > 0.45)
        let newC = try #require(engine.cachedBuffer(for: c))
        #expect(newC !== oldC)
        #expect(engine.busyUntil > 0)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
        #expect(engine.cachedCount == 3)
    }

    @Test func evictingEverythingReleasesAllBytes() throws {
        let engine = try makeEngine()
        engine.evictCache(keeping: [])
        #expect(engine.cachedBytes == 0 && engine.cachedCount == 0)
        engine.play(SoundRequest(url: a, volume: 1))                        // still playable
        #expect(Measure.peak(try engine.render(frames: 4_800)) > 0.45)
    }

    @Test func keepMatchesEquivalentFileURLs() throws {
        let engine = try makeEngine()
        let sub = dir.url.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let dotted = URL(fileURLWithPath: sub.path + "/../" + a.lastPathComponent)      // same file, other spelling
        #expect(dotted != a)
        engine.evictCache(keeping: [dotted, dir.path("not-cached.wav")])
        #expect(engine.cachedBuffer(for: a) != nil)
        #expect(engine.cachedCount == 1)
    }

    @Test func evictDoesNotCutAPlayingSound() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: a, volume: 1))
        _ = try engine.render(frames: 4_800)
        engine.evictCache(keeping: [])
        #expect(engine.cachedBytes == 0)
        let rest = try engine.render(frames: 24_000)                        // 0.1...0.6 s of the 1 s clip
        #expect(Measure.peak(rest) > 0.45)
        #expect(Measure.span(rest)?.last == 24_000 - 1)                      // still sounding at the end
    }

    @Test func evictedClipOfAPendingDelayedPlayStillPlaysOnTime() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: c, volume: 1), after: 0.2, channel: .announcer)
        engine.flush()
        engine.evictCache(keeping: [a])
        let out = try engine.render(frames: 24_000)
        let onset = try #require(Measure.onsetSeconds(out, threshold: 1e-4))
        #expect(abs(onset - 0.2) <= 0.010)
        #expect(engine.cachedBuffer(for: c) != nil)                         // decoded again when it started
    }

    @Test func outputRateChangeKeepsTheByteCountConsistent() throws {
        let engine = try makeEngine()
        let at48 = engine.cachedBytes
        try engine.simulateOutputChange(sampleRate: 44_100)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
        #expect(engine.cachedBytes < at48)                                  // fewer frames per second
        let content44 = Int((1.75 * 44_100).rounded()) * bytesPerFrame
        #expect(abs(engine.cachedBytes - content44) <= 3 * Int(AudioDecoder.maxSlackFrames) * bytesPerFrame)
        engine.evictCache(keeping: [b])
        #expect(engine.cachedBytes == (try bytes(engine, b)))
    }

    @Test func shutdownReleasesTheCacheAndEvictIsANoOp() throws {
        let engine = try makeEngine()
        #expect(engine.cachedBytes > 0)
        engine.shutdown()
        #expect(engine.cachedBytes == 0)
        engine.evictCache(keeping: [a])                                     // no crash, nothing to do
        #expect(engine.cachedBytes == 0 && engine.cachedCount == 0)
    }

    @Test func concurrentEvictPlayAndPreloadStayConsistent() throws {
        let engine = try makeEngine()
        let urls = [a, b, c]
        DispatchQueue.concurrentPerform(iterations: 120) { i in
            switch i % 4 {
            case 0: engine.evictCache(keeping: [urls[i % 3]])
            case 1: try? engine.preload([urls[(i + 1) % 3]])
            case 2: engine.play(SoundRequest(url: urls[i % 3], volume: 0.05))
            default: engine.play(SoundRequest(url: urls[(i + 2) % 3], volume: 0.05), after: 0.01, channel: .announcer)
            }
            _ = engine.cachedBytes
        }
        engine.flush()
        _ = try engine.render(frames: 4_800)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
        #expect(engine.pendingDelayed.isEmpty)
    }
}
