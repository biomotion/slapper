// CacheLimitTests.swift — cacheLimitBytes (LRU release of decoded clips) and clipDuration on the offline engine.
// Nothing reaches an audio device (manual rendering).
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr = 48_000.0

@Suite struct CacheLimitTests {
    let dir: FixtureDir
    /// Four 0.5 s stereo clips (≈ 192 KB decoded each).
    let clips: [URL]

    init() throws {
        let dir = try FixtureDir()
        self.dir = dir
        clips = try (0..<4).map { i in
            try dir.sine("c\(i).wav", sampleRate: sr, seconds: 0.5, freqs: [300 + Double(i) * 50, 300], amps: [0.4, 0.4])
        }
    }

    /// The offline engine's clock only moves in render(): 10 ms between uses, so LRU order is defined.
    private func tick(_ engine: SoundEngine) throws { _ = try engine.render(frames: 480) }

    private func clipBytes(_ engine: SoundEngine) throws -> Int {
        AudioDecoder.byteCount(try #require(engine.cachedBuffer(for: clips[0])))
    }

    @Test func noLimitByDefault() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        #expect(engine.cacheLimitBytes == Int.max)
        try engine.preload(clips)
        #expect(engine.cachedCount == 4 && engine.statistics.limitEvictions == 0)
    }

    @Test func clipDurationIsKnownOnceDecoded() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        #expect(engine.clipDuration(clips[0]) == nil)
        try engine.preload([clips[0]])
        let d = try #require(engine.clipDuration(clips[0]))
        #expect(abs(d - 0.5) < 0.001)
        engine.evictCache(keeping: [])
        #expect(engine.clipDuration(clips[0]) == nil)
    }

    @Test func preloadBeyondTheLimitReleasesTheOldestClips() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        try engine.preload([clips[0]])
        let one = try clipBytes(engine)
        engine.cacheLimitBytes = 2 * one + one / 2           // room for two clips
        for url in clips[1...3] {
            try tick(engine)
            try engine.preload([url])
        }
        #expect(engine.cachedBytes <= engine.cacheLimitBytes)
        #expect(engine.cachedCount == 2)
        #expect(engine.cachedBuffer(for: clips[2]) != nil && engine.cachedBuffer(for: clips[3]) != nil)
        #expect(engine.statistics.limitEvictions == 2)
        #expect(engine.cachedBytes == engine.cachedBytesOnQueue)
    }

    @Test func playingAClipKeepsItRecent() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        try engine.preload([clips[0]])
        try tick(engine)
        try engine.preload([clips[1]])
        let one = try clipBytes(engine)
        engine.cacheLimitBytes = 2 * one + one / 2
        try tick(engine)
        engine.play(SoundRequest(url: clips[0], volume: 0))   // silent; marks clip 0 as just used
        engine.flush()
        try tick(engine)
        try engine.preload([clips[2]])                        // over the limit: clip 1 (least recent) goes
        #expect(engine.cachedBuffer(for: clips[0]) != nil)
        #expect(engine.cachedBuffer(for: clips[1]) == nil)
        #expect(engine.cachedBuffer(for: clips[2]) != nil)
        // A play of a released clip decodes it again (and releases the least recent one).
        try tick(engine)
        engine.play(SoundRequest(url: clips[1], volume: 0))
        engine.flush()
        #expect(engine.cachedBuffer(for: clips[1]) != nil && engine.cachedCount == 2)
        #expect(engine.cachedBytes <= engine.cacheLimitBytes)
    }

    @Test func aPendingDelayedPlayKeepsItsClip() throws {
        let engine = try SoundEngine(offlineSampleRate: sr)
        try engine.preload([clips[0]])
        let one = try clipBytes(engine)
        engine.cacheLimitBytes = one + one / 2                 // room for one clip
        engine.play(SoundRequest(url: clips[0], volume: 0.5), after: 0.2, channel: .announcer)
        engine.flush()
        try engine.preload([clips[1]])                         // clip 0 is needed by the pending play: kept
        #expect(engine.cachedBuffer(for: clips[0]) != nil)
        // The delayed play still starts on time from the cached buffer.
        let out = try engine.render(frames: AVAudioFrameCount(sr * 0.4))
        let onset = try #require(Measure.onsetSeconds(out, threshold: 1e-3))
        #expect(abs(onset - 0.2) < 0.01, "onset \(onset)")
    }
}
