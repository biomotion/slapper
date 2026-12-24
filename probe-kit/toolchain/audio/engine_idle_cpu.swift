// engine_idle_cpu.swift — SILENT: what does a running-but-idle AVAudioEngine cost in process CPU?
// Graph variants: bare (mixer only) / 8 players / 8 players+varispeed / same + playing (pre-rolled) players /
// varispeed with bypass = true.
// mainMixerNode.outputVolume = 0 before every start; inputNode is never touched. Hard exit after 50 s.
//
// Build: swiftc -O -swift-version 5 -target arm64-apple-macos14.6 engine_idle_cpu.swift -o engine_idle_cpu
import AVFAudio
import Foundation

let watchdog = DispatchSource.makeTimerSource(queue: .global())
watchdog.schedule(deadline: .now() + 50)
watchdog.setEventHandler { print("WATCHDOG: hard timeout -> exit(3)"); exit(3) }
watchdog.resume()
setvbuf(stdout, nil, _IOLBF, 0)

func cpuSeconds() -> Double {
    var ru = rusage(); getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
}

func measure(_ label: String, voices: Int, varispeed: Bool, prerolled: Bool, bypass: Bool = false, seconds: Double = 3) {
    let e = AVAudioEngine()
    e.mainMixerNode.outputVolume = 0
    let fmt = AVAudioFormat(standardFormatWithSampleRate: e.outputNode.outputFormat(forBus: 0).sampleRate, channels: 2)!
    var players: [AVAudioPlayerNode] = []
    for _ in 0..<voices {
        let p = AVAudioPlayerNode(); e.attach(p); players.append(p)
        if varispeed {
            let v = AVAudioUnitVarispeed(); e.attach(v); v.bypass = bypass
            e.connect(p, to: v, format: fmt); e.connect(v, to: e.mainMixerNode, format: fmt)
        } else {
            e.connect(p, to: e.mainMixerNode, format: fmt)
        }
    }
    do { try e.start() } catch { print("\(label): start FAILED \(error)"); return }
    if prerolled { players.forEach { $0.play() } }
    usleep(300_000)                                   // settle
    let c0 = cpuSeconds(), t0 = Date()
    usleep(useconds_t(seconds * 1e6))
    let pct = (cpuSeconds() - c0) / Date().timeIntervalSince(t0) * 100
    print(String(format: "%-44@ CPU %.2f%% of one core over %.1f s (outputVolume=%.1f)", label as NSString, pct, seconds, e.mainMixerNode.outputVolume))
    players.forEach { $0.stop() }
    e.stop()
}

let c0 = cpuSeconds(); usleep(1_000_000)
print(String(format: "%-44@ CPU %.2f%% of one core", "baseline (no engine)" as NSString, (cpuSeconds() - c0) * 100))
measure("bare engine (mixer -> output)", voices: 0, varispeed: false, prerolled: false)
measure("8 players (stopped) -> mixer", voices: 8, varispeed: false, prerolled: false)
measure("8 players (stopped) -> varispeed -> mixer", voices: 8, varispeed: true, prerolled: false)
measure("8 players (PLAYING, no buffers) -> mixer", voices: 8, varispeed: false, prerolled: true)
measure("8 players (PLAYING) -> varispeed -> mixer", voices: 8, varispeed: true, prerolled: true)
measure("1 player (PLAYING) -> varispeed -> mixer", voices: 1, varispeed: true, prerolled: true)
measure("8 players (PLAYING) -> varispeed(bypass) -> mixer", voices: 8, varispeed: true, prerolled: true, bypass: true)
print("DONE")
exit(0)
