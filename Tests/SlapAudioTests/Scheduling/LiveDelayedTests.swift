// LiveDelayedTests.swift — OPT-IN realtime check of play(_:after:channel:) on the default output device, SILENT.
//
// Run:  SLAPAUDIO_LIVE=1 SLAPPER_MUTE=1 make test HERMETIC=1   (or swift test --filter LiveDelayedTests + plugin path)
// Skipped unless both variables are set. As in LiveSmokeTests: SLAPPER_MUTE=1 forces mainMixerNode.outputVolume = 0
// (bit-exact silence) and masterVolume is 0 too; a tap after the mixer must read only zeros. Onsets are measured
// on a tap before the mixer (the voice's player output).
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

@Suite(.serialized) struct LiveDelayedTests {
    static let enabled = ProcessInfo.processInfo.environment["SLAPAUDIO_LIVE"] == "1" && SoundEngine.isMutedByEnvironment

    /// ms from the call to the first non-zero sample on the voice tap (nil on timeout).
    func measure(_ tap: TapProbe, _ trigger: () -> Void) -> Double? {
        let t0 = MonotonicClock.now()
        tap.arm(at: t0)
        trigger()
        while MonotonicClock.now() - t0 < 2 {
            if let t = tap.result { return (t - t0) * 1000 }
            usleep(500)
        }
        return nil
    }

    func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

    @Test(.enabled(if: LiveDelayedTests.enabled, "set SLAPAUDIO_LIVE=1 and SLAPPER_MUTE=1"), .timeLimit(.minutes(1)))
    func silentRealtimeDelayedOnset() throws {
        let dir = try FixtureDir()
        let engine = SoundEngine(voices: 1)
        engine.masterVolume = 0
        try #require(engine.mixerOutputVolume == 0, "mixer must be silent before anything renders")
        let rate = engine.canonicalFormat.sampleRate
        let burst = try dir.sine("burst.wav", sampleRate: rate, seconds: 0.02, freqs: [1000, 1000], amps: [0.5, 0.5],
                                 onsetClick: true)
        try engine.preload([burst])
        let voiceTap = TapProbe(), mixerTap = TapProbe()
        voiceTap.install(on: engine.voiceNodes[0].player)
        mixerTap.install(on: engine.mixerNode)
        defer {
            engine.voiceNodes[0].player.removeTap(onBus: 0)
            engine.mixerNode.removeTap(onBus: 0)
            engine.shutdown()
        }

        engine.warmUp()
        usleep(300_000)
        var immediate: [Double] = [], delayed: [Double] = []
        for i in 0..<6 {
            if let ms = measure(voiceTap, { engine.play(SoundRequest(url: burst, volume: 1)) }) { immediate.append(ms) }
            usleep(useconds_t(120_000 + (i % 3) * 7_000))
            if let ms = measure(voiceTap, { engine.play(SoundRequest(url: burst, volume: 1), after: 0.2, channel: .announcer) }) {
                delayed.append(ms)
            }
            usleep(useconds_t(120_000 + (i % 3) * 7_000))
        }
        // Cancelled: nothing may reach the voice.
        let cancelled = measure(voiceTap) {
            engine.play(SoundRequest(url: burst, volume: 1), after: 0.2, channel: .announcer)
            engine.cancelDelayed(channel: .announcer)
        }
        let stats = engine.statistics
        print(String(format: "LIVE delayed: immediate median %.2f ms, +200 ms median %.2f ms (difference %.2f ms), " +
                     "worst timer lateness %.3f ms; cancelled onset: %@",
                     immediate.isEmpty ? .nan : median(immediate), delayed.isEmpty ? .nan : median(delayed),
                     immediate.isEmpty || delayed.isEmpty ? .nan : median(delayed) - median(immediate),
                     (stats.maxDelayLateness ?? .nan) * 1000, cancelled.map { String(format: "%.2f ms", $0) } ?? "none"))
        print(String(format: "LIVE delayed silence check: mixer tap peak=%.6f over %d buffers; voice tap peak=%.3f",
                     mixerTap.peak, mixerTap.buffers, voiceTap.peak))

        #expect(immediate.count == 6 && delayed.count == 6)
        if !immediate.isEmpty, !delayed.isEmpty {
            #expect(abs(median(delayed) - median(immediate) - 200) <= 10)
        }
        #expect(cancelled == nil)
        #expect(stats.delayedPlays == 6)
        #expect(mixerTap.buffers > 0)
        #expect(mixerTap.peak == 0, "output must be silent")
        #expect(voiceTap.peak > 0.4)
    }
}
