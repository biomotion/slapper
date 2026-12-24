// LiveSmokeTests.swift — OPT-IN realtime check on the default output device, always SILENT.
//
// Run:  SLAPAUDIO_LIVE=1 SLAPPER_MUTE=1 swift test --filter LiveSmokeTests
// Skipped unless both variables are set. SLAPPER_MUTE=1 makes SoundEngine force mainMixerNode.outputVolume = 0
// (bit-exact silence, verified offline); masterVolume is 0 as well, and a tap after the mixer volume must read
// only zeros. Latency is measured on a tap before the mixer (the voice's player output), as in
// probe-kit/toolchain/audio/audio_probe.swift: trigger call → host time of the first non-zero sample.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

/// Collects tap buffers: overall peak, and the host time of the first non-zero sample after `arm(at:)`.
final class TapProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var armedAt = 0.0
    private var firstNonZero = 0.0
    private var peakValue: Float = 0
    private var bufferCount = 0

    func install(on node: AVAudioNode) {
        node.installTap(onBus: 0, bufferSize: 256, format: nil) { [self] buffer, when in ingest(buffer, when) }
    }

    func arm(at t: Double) { lock.lock(); armedAt = t; firstNonZero = 0; lock.unlock() }
    var result: Double? { lock.lock(); defer { lock.unlock() }; return firstNonZero > 0 ? firstNonZero : nil }
    var peak: Float { lock.lock(); defer { lock.unlock() }; return peakValue }
    var buffers: Int { lock.lock(); defer { lock.unlock() }; return bufferCount }

    private func ingest(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        guard let d = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength), sr = buffer.format.sampleRate
        var p: Float = 0
        for c in 0..<Int(buffer.format.channelCount) { for i in 0..<n { p = max(p, abs(d[c][i])) } }
        lock.lock(); defer { lock.unlock() }
        bufferCount += 1
        peakValue = max(peakValue, p)
        guard armedAt > 0, firstNonZero == 0, when.isHostTimeValid else { return }
        let start = MonotonicClock.seconds(fromTicks: when.hostTime)
        var i = max(0, Int(((armedAt - start) * sr).rounded(.down)))
        while i < n {
            if abs(d[0][i]) > 1e-6 { firstNonZero = start + Double(i) / sr; return }
            i += 1
        }
    }
}

@Suite(.serialized) struct LiveSmokeTests {
    static let enabled = ProcessInfo.processInfo.environment["SLAPAUDIO_LIVE"] == "1" && SoundEngine.isMutedByEnvironment

    /// Plays and returns ms from the play() call to the first non-zero sample on the voice tap (nil on timeout).
    func trigger(_ engine: SoundEngine, _ url: URL, _ tap: TapProbe) -> Double? {
        let t0 = MonotonicClock.now()
        tap.arm(at: t0)
        engine.play(SoundRequest(url: url, volume: 1))
        while MonotonicClock.now() - t0 < 1.5 {
            if let t = tap.result { return (t - t0) * 1000 }
            usleep(500)
        }
        return nil
    }

    func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let t0 = MonotonicClock.now()
        while MonotonicClock.now() - t0 < seconds {
            if condition() { return true }
            usleep(10_000)
        }
        return condition()
    }

    func summary(_ xs: [Double]) -> String {
        guard !xs.isEmpty else { return "n/a" }
        let s = xs.sorted()
        return String(format: "n=%d min=%.2f median=%.2f max=%.2f ms", s.count, s.first!, s[s.count / 2], s.last!)
    }

    @Test(.enabled(if: LiveSmokeTests.enabled, "set SLAPAUDIO_LIVE=1 and SLAPPER_MUTE=1"), .timeLimit(.minutes(1)))
    func silentRealtimeLatency() throws {
        let dir = try FixtureDir()
        let engine = SoundEngine(voices: 1)
        engine.masterVolume = 0
        try #require(engine.mixerOutputVolume == 0, "mixer must be silent before anything renders")
        let rate = engine.canonicalFormat.sampleRate
        // 20 ms 1 kHz burst with a click onset at the output rate (no conversion, sharp first sample).
        let burst = try dir.sine("burst.wav", sampleRate: rate, seconds: 0.02, freqs: [1000, 1000], amps: [0.5, 0.5],
                                 onsetClick: true)
        try engine.preload([burst])

        let voiceTap = TapProbe(), mixerTap = TapProbe()
        voiceTap.install(on: engine.voiceNodes[0].player)       // before the mixer: real content
        mixerTap.install(on: engine.mixerNode)                  // after outputVolume = 0: must stay all zero
        defer {
            engine.voiceNodes[0].player.removeTap(onBus: 0)
            engine.mixerNode.removeTap(onBus: 0)
            engine.shutdown()
        }

        let cold = trigger(engine, burst, voiceTap)
        let startMs = engine.statistics.lastStartSeconds * 1000
        usleep(200_000)
        var warm: [Double] = []
        for i in 0..<12 {
            if let ms = trigger(engine, burst, voiceTap) { warm.append(ms) }
            usleep(useconds_t(90_000 + (i % 5) * 3_000))         // de-correlate from the IO cycle
        }

        var fromPause: [Double] = []
        engine.idleSuspendSeconds = 0.3
        for _ in 0..<4 {
            #expect(waitUntil(3) { !engine.isEngineRunning }, "idle policy did not pause the engine")
            usleep(300_000)                                      // device IO stops within ~300 ms of pause()
            if let ms = trigger(engine, burst, voiceTap) { fromPause.append(ms) }
        }
        engine.idleSuspendSeconds = 1e12                         // "never": must arm without DispatchTime overflow
        engine.warmUp()
        #expect(waitUntil(1) { engine.isEngineRunning })
        engine.idleSuspendSeconds = 30
        usleep(100_000)

        print(String(format: "LIVE output rate %.0f Hz; cold engine.start() %.2f ms; cold play -> first sample %@ ms",
                     rate, startMs, cold.map { String(format: "%.2f", $0) } ?? "timeout"))
        print("LIVE warm pre-rolled play -> first sample: \(summary(warm))")
        print("LIVE idle-paused play -> first sample: \(summary(fromPause))")
        print(String(format: "LIVE silence check: mixer tap peak=%.6f over %d buffers; voice tap peak=%.3f; stats=%@",
                     mixerTap.peak, mixerTap.buffers, voiceTap.peak, "\(engine.statistics)"))

        #expect(cold != nil)
        #expect(warm.count == 12)
        #expect(fromPause.count == 4)
        #expect(mixerTap.buffers > 0)
        #expect(mixerTap.peak == 0, "output must be silent")
        #expect(voiceTap.peak > 0.4)
    }
}
