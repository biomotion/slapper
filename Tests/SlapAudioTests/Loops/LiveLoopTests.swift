// LiveLoopTests.swift — OPT-IN realtime loop check on the default output device, always SILENT.
//
// Run:  SLAPAUDIO_LIVE=1 SLAPPER_MUTE=1 swift test --filter LiveLoopTests
// Skipped unless both variables are set. SLAPPER_MUTE=1 forces mainMixerNode.outputVolume = 0 (bit-exact silence)
// and masterVolume is 0 as well; a tap after the mixer must read only zeros, a tap on the loop voice (before the
// mixer) must see the loop. Also measures the real tick rate and that the engine is idle-paused after the release.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

@Suite(.serialized) struct LiveLoopTests {
    static let enabled = ProcessInfo.processInfo.environment["SLAPAUDIO_LIVE"] == "1" && SoundEngine.isMutedByEnvironment

    @Test(.enabled(if: LiveLoopTests.enabled, "set SLAPAUDIO_LIVE=1 and SLAPPER_MUTE=1"), .timeLimit(.minutes(1)))
    func silentRealtimeLoop() throws {
        let dir = try FixtureDir()
        let engine = SoundEngine(voices: 1)
        engine.masterVolume = 0
        try #require(engine.mixerOutputVolume == 0, "mixer must be silent before anything renders")
        let rate = engine.canonicalFormat.sampleRate
        let loop = try LoopKit.fingerprint(dir, "live-loop.caf")
        try engine.preload([loop.url])

        let loopTap = TapProbe(), mixerTap = TapProbe()
        loopTap.install(on: engine.loopVoiceNodes[0].player)      // before the mixer: real content
        mixerTap.install(on: engine.mixerNode)                    // after outputVolume = 0: must stay all zero
        defer {
            engine.loopVoiceNodes[0].player.removeTap(onBus: 0)
            engine.mixerNode.removeTap(onBus: 0)
            engine.shutdown()
        }

        engine.idleSuspendSeconds = 0.3
        engine.startLoop(.creak, url: loop.url, gain: 1, rate: 0.9, fadeIn: 0.05)
        let t0 = MonotonicClock.now()
        var calls = 0
        while MonotonicClock.now() - t0 < 1.0 {                   // the las queue's pattern, but at 1 kHz
            let phase = MonotonicClock.now() - t0
            engine.updateLoop(.creak, gain: Float(0.6 + 0.3 * sin(2 * .pi * phase)), rate: Float(0.9 + 0.2 * phase),
                              ramp: 0.033)
            calls += 1
            usleep(1_000)
        }
        let running = engine.statistics
        #expect(engine.isEngineRunning)
        #expect(!engine.suspendIfIdleNow(), "a loop in use must keep the engine running")
        engine.stopLoop(.creak)
        #expect(waitFor(1) { engine.scheduledLoopVoices == 0 })
        #expect(waitFor(3) { !engine.isEngineRunning }, "idle policy did not pause the engine after the loop")
        let elapsed = 1.0
        print(String(format: "LIVE LOOP output %.0f Hz; %d updateLoop calls → %d ticks (min spacing %.2f ms), %d node writes",
                     rate, calls, running.loopTicks, (running.minLoopTickSpacing ?? 0) * 1000, running.loopParamWrites))
        print(String(format: "LIVE LOOP silence: mixer tap peak=%.6f over %d buffers; loop tap peak=%.3f",
                     mixerTap.peak, mixerTap.buffers, loopTap.peak))
        #expect(Double(running.loopTicks) <= elapsed * 100 + 5)
        #expect((running.minLoopTickSpacing ?? 0) >= LoopBank.tickInterval - 5e-4)
        #expect(mixerTap.buffers > 0)
        #expect(mixerTap.peak == 0, "output must be silent")
        #expect(loopTap.peak > 0.3)
        #expect(engine.busyUntil == 0)
    }
}
