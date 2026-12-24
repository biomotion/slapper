// audio_probe.swift — SILENT measurement of the SlapMac-style audio path.
//
// Build:  swiftc -O -swift-version 5 -target arm64-apple-macos14.6 audio_probe.swift -o audio_probe
//         (with the default macOS 27 target the classic connect/play/installTap calls warn: macOS 27 adds
//          throwing replacements connectNode(_:to:format:), playAudio(at:), installAudioTap(...).)
// Run:    ./audio_probe <clips-dir> [--offline-only] [--io-buffer <frames>] [--autoshutdown]
//           --offline-only   sections A-D only (no audio device is opened)
//           --io-buffer N    also re-measure latency with a per-process IO buffer request of N frames
//           --autoshutdown   enable AVAudioEngine.isAutoShutdownEnabled and watch the device stop when idle
//
// Safety: never touches engine.inputNode (no mic). Section D2 first proves OFFLINE that
// mainMixerNode.outputVolume = 0 renders bit-exact silence (else it exits before opening a device);
// the realtime engine then gets outputVolume = 0 BEFORE start and a post-volume mixer tap re-checks
// that every rendered sample is 0. Device volume, mute, default device and sample rate are only READ.
// --io-buffer N is a transient per-process HAL request (released when the engine/process stops).
// A watchdog exits the process after 58 s no matter what.

import AVFAudio
import CoreAudio
import Darwin
import Foundation

// MARK: - Watchdog & utilities

let watchdog = DispatchSource.makeTimerSource(queue: .global())
watchdog.schedule(deadline: .now() + 58)
watchdog.setEventHandler { print("WATCHDOG: hard timeout (58 s) -> exit(3)"); exit(3) }
watchdog.resume()

setvbuf(stdout, nil, _IOLBF, 0)

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func ticksToMs(_ t: Int64) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }
func msToTicks(_ ms: Double) -> UInt64 { UInt64(ms * 1e6 * Double(timebase.denom) / Double(timebase.numer)) }
func now() -> UInt64 { mach_absolute_time() }
func elapsedMs(since t0: UInt64) -> Double { ticksToMs(Int64(now()) - Int64(t0)) }

func hex(_ s: OSStatus) -> String { String(format: "0x%08X", UInt32(bitPattern: s)) }
func fourCC(_ v: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
    return bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? "'" + String(bytes: bytes, encoding: .ascii)! + "'" : String(format: "0x%08X", v)
}
func describe(_ error: Error) -> String {
    let ns = error as NSError
    return "\(ns.domain) code=\(ns.code) (\(hex(OSStatus(truncatingIfNeeded: ns.code))) \(fourCC(UInt32(truncatingIfNeeded: ns.code))))"
}

func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    if kr != KERN_SUCCESS { print("task_info kr=\(String(format: "0x%08X", kr))"); return -1 }
    return Double(info.phys_footprint) / 1_048_576
}

func cpuSeconds() -> Double {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
}

struct Stats { var peak: [Float]; var rms: [Float]; var nonZeroFrames: Int; var firstNonZero: Int? }
func stats(_ b: AVAudioPCMBuffer, threshold: Float = 1e-6) -> Stats {
    let ch = Int(b.format.channelCount), n = Int(b.frameLength)
    var peak = [Float](repeating: 0, count: ch), sumsq = [Double](repeating: 0, count: ch)
    var nz = 0, first: Int? = nil
    guard let data = b.floatChannelData else { return Stats(peak: [], rms: [], nonZeroFrames: 0, firstNonZero: nil) }
    for i in 0..<n {
        var any = false
        for c in 0..<ch {
            let v = data[c][i]
            peak[c] = max(peak[c], abs(v)); sumsq[c] += Double(v * v)
            if abs(v) > threshold { any = true }
        }
        if any { nz += 1; if first == nil { first = i } }
    }
    return Stats(peak: peak, rms: sumsq.map { n > 0 ? Float(sqrt($0 / Double(n))) : 0 }, nonZeroFrames: nz, firstNonZero: first)
}
func fmt(_ a: [Float]) -> String { "[" + a.map { String(format: "%.4f", $0) }.joined(separator: ", ") + "]" }

// MARK: - CoreAudio (read-only)

func caAddr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
            _ elem: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: elem)
}
func caGet<T>(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress, _ initial: T) -> (OSStatus, T) {
    var addr = a, v = initial, size = UInt32(MemoryLayout<T>.size)
    let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return (st, v)
}
func caString(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress) -> (OSStatus, String) {
    var addr = a
    var ref: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let st = withUnsafeMutablePointer(to: &ref) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return (st, ref.map { $0.takeRetainedValue() as String } ?? "nil")
}
func caOutputChannels(_ dev: AudioObjectID) -> (OSStatus, Int) {
    var addr = caAddr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
    var size: UInt32 = 0
    var st = AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size)
    guard st == noErr, size > 0 else { return (st, 0) }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    st = AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw)
    guard st == noErr else { return (st, 0) }
    let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return (st, abl.reduce(0) { $0 + Int($1.mNumberChannels) })
}
func isRunningSomewhere(_ dev: AudioObjectID) -> String {
    let (st, v) = caGet(dev, caAddr(kAudioDevicePropertyDeviceIsRunningSomewhere), UInt32(0))
    return st == noErr ? "\(v)" : "err \(hex(st))"
}

func describeDevice(_ dev: AudioObjectID, label: String) {
    let (s1, name) = caString(dev, caAddr(kAudioObjectPropertyName))
    let (s2, uid) = caString(dev, caAddr(kAudioDevicePropertyDeviceUID))
    let (s3, transport) = caGet(dev, caAddr(kAudioDevicePropertyTransportType), UInt32(0))
    let (s4, sr) = caGet(dev, caAddr(kAudioDevicePropertyNominalSampleRate), Float64(0))
    let (s5, chans) = caOutputChannels(dev)
    let (s6, bufFrames) = caGet(dev, caAddr(kAudioDevicePropertyBufferFrameSize), UInt32(0))
    let (s7, lat) = caGet(dev, caAddr(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput), UInt32(0))
    let (s8, safety) = caGet(dev, caAddr(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput), UInt32(0))
    let (s9, mute) = caGet(dev, caAddr(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput), UInt32(0))
    var vols: [String] = []
    for el: UInt32 in [0, 1, 2] {
        let (sv, v) = caGet(dev, caAddr(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el), Float32(-1))
        vols.append(sv == noErr ? String(format: "el%u=%.3f", el, v) : "el\(el)=err \(hex(sv))")
    }
    print("\(label): id=\(dev) name=\"\(name)\" [\(hex(s1))] uid=\"\(uid)\" [\(hex(s2))]")
    print("  transport=\(fourCC(transport)) [\(hex(s3))] nominalSampleRate=\(sr) [\(hex(s4))] outputChannels=\(chans) [\(hex(s5))]")
    print("  bufferFrameSize=\(bufFrames) [\(hex(s6))] deviceLatency=\(lat) frames [\(hex(s7))] safetyOffset=\(safety) frames [\(hex(s8))]")
    print("  mute=\(s9 == noErr ? "\(mute)" : "n/a") [\(hex(s9))] volumeScalar(read-only)=\(vols.joined(separator: " ")) runningSomewhere=\(isRunningSomewhere(dev))")
}

print("=== A. CoreAudio output devices (read-only) ===")
let (sDef, defaultOut) = caGet(AudioObjectID(kAudioObjectSystemObject), caAddr(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0))
print("kAudioHardwarePropertyDefaultOutputDevice status=\(hex(sDef)) id=\(defaultOut)")
describeDevice(defaultOut, label: "DEFAULT OUTPUT")
let (sSys, systemOut) = caGet(AudioObjectID(kAudioObjectSystemObject), caAddr(kAudioHardwarePropertyDefaultSystemOutputDevice), AudioObjectID(0))
print("kAudioHardwarePropertyDefaultSystemOutputDevice status=\(hex(sSys)) id=\(systemOut) \(systemOut == defaultOut ? "(same as default output)" : "")")
do {
    var addr = caAddr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    var st = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    print("all devices status=\(hex(st)) count=\(ids.count)")
    for id in ids {
        let (_, n) = caString(id, caAddr(kAudioObjectPropertyName))
        let (_, ch) = caOutputChannels(id)
        let (_, tt) = caGet(id, caAddr(kAudioDevicePropertyTransportType), UInt32(0))
        let (_, sr) = caGet(id, caAddr(kAudioDevicePropertyNominalSampleRate), Float64(0))
        print("  id=\(id) \"\(n)\" outCh=\(ch) transport=\(fourCC(tt)) sr=\(sr)")
    }
}

// MARK: - Decoding helpers

let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: audio_probe <clips-dir> [--offline-only] [--io-buffer <frames>] [--autoshutdown]"); exit(2) }
let clipsDir = URL(fileURLWithPath: args[1], isDirectory: true)
let offlineOnly = args.contains("--offline-only")
let autoShutdownTest = args.contains("--autoshutdown")
let ioBufferFrames: Int = args.firstIndex(of: "--io-buffer").flatMap { args.count > $0 + 1 ? Int(args[$0 + 1]) : nil } ?? 0

/// Reads a whole file in its processing format (deinterleaved Float32, file rate/channels) in chunks,
/// so that files whose length is only an estimate (compressed formats) are still read completely.
func readWhole(_ url: URL) throws -> (AVAudioFile, AVAudioPCMBuffer) {
    let file = try AVAudioFile(forReading: url)
    let pf = file.processingFormat
    let capacity = AVAudioFrameCount(max(file.length, 1)) + 48_000
    let out = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: capacity)!
    let chunk = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: 8192)!
    while true {
        chunk.frameLength = 0
        do { try file.read(into: chunk) } catch let e as NSError where e.domain == NSOSStatusErrorDomain && e.code == -39 {
            break   // AVAudioFile.read throws eofErr (-39) at end of file instead of returning 0 frames
        }
        if chunk.frameLength == 0 { break }
        let n = min(chunk.frameLength, out.frameCapacity - out.frameLength)
        for c in 0..<Int(pf.channelCount) {
            (out.floatChannelData![c] + Int(out.frameLength)).update(from: chunk.floatChannelData![c], count: Int(n))
        }
        out.frameLength += n
        if out.frameLength >= out.frameCapacity { break }
    }
    return (file, out)
}

/// Converts any PCM buffer to `target` (rate + channel count) with AVAudioConverter.
func convert(_ src: AVAudioPCMBuffer, to target: AVAudioFormat, channelMap: [NSNumber]? = nil) throws -> AVAudioPCMBuffer {
    if src.format == target { return src }
    guard let conv = AVAudioConverter(from: src.format, to: target) else { throw NSError(domain: "probe", code: -1) }
    if let channelMap { conv.channelMap = channelMap }
    let ratio = target.sampleRate / src.format.sampleRate
    let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(src.frameLength) * ratio) + 4096)!
    var fed = false
    var err: NSError?
    let status = conv.convert(to: out, error: &err) { _, outStatus in
        if fed { outStatus.pointee = .endOfStream; return nil }
        fed = true; outStatus.pointee = .haveData; return src
    }
    if status == .error || err != nil { throw err ?? NSError(domain: "probe", code: -2) }
    return out
}

// MARK: - B. Which formats can AVAudioFile open?

print("\n=== B. AVAudioFile open/decode per format ===")
var files = (try? FileManager.default.contentsOfDirectory(at: clipsDir, includingPropertiesForKeys: nil)) ?? []
files.sort { $0.lastPathComponent < $1.lastPathComponent }
let systemMP3 = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/PersonalAudio.framework/Versions/A/Resources/Enrollment_1.mp3")
if FileManager.default.fileExists(atPath: systemMP3.path) { files.append(systemMP3) }
for url in files {
    let t0 = now()
    do {
        let (file, buf) = try readWhole(url)
        let ms = elapsedMs(since: t0)
        let st = stats(buf)
        let ff = file.fileFormat.streamDescription.pointee
        print(String(format: "OK   %-26@ file=%@ %.0f Hz %u ch | length=%lld read=%u frames (%.3f s) | peak=%@ rms=%@ | decode %.2f ms",
                     url.lastPathComponent as NSString, fourCC(ff.mFormatID) as NSString, ff.mSampleRate, ff.mChannelsPerFrame,
                     file.length, buf.frameLength, Double(buf.frameLength) / buf.format.sampleRate,
                     fmt(st.peak) as NSString, fmt(st.rms) as NSString, ms))
    } catch {
        print(String(format: "FAIL %-26@ %@", url.lastPathComponent as NSString, describe(error) as NSString))
    }
}

// MARK: - C. AVAudioConverter mono -> stereo (and rate conversion)

print("\n=== C. AVAudioConverter mono -> stereo 48 kHz Float32 (deinterleaved) ===")
let canonical48 = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
print("canonical format: \(canonical48)")
for name in ["ow_mono_44k.wav", "ouch.caf"] {
    do {
        let (_, mono) = try readWhole(clipsDir.appendingPathComponent(name))
        let sMono = stats(mono)
        for (label, map) in [("default channelMap", nil), ("channelMap [0,0]", [0, 0] as [NSNumber]?)] {
            let t0 = now()
            let st = try convert(mono, to: canonical48, channelMap: map)
            let ms = elapsedMs(since: t0)
            let s = stats(st)
            var maxDiff: Float = 0
            for i in 0..<Int(st.frameLength) { maxDiff = max(maxDiff, abs(st.floatChannelData![0][i] - st.floatChannelData![1][i])) }
            print(String(format: "%@ (%@): in %u fr @ %.0f Hz %u ch rms=%@ -> out %u fr @ %.0f Hz rms L/R=%@ peak L/R=%@ max|L-R|=%.6f bothNonZero=%@ (%.2f ms)",
                         name as NSString, label as NSString, mono.frameLength, mono.format.sampleRate, mono.format.channelCount,
                         fmt(sMono.rms) as NSString, st.frameLength, st.format.sampleRate, fmt(s.rms) as NSString, fmt(s.peak) as NSString,
                         maxDiff, (s.rms[0] > 0 && s.rms[1] > 0) ? "YES" : "NO", ms))
        }
    } catch { print("convert \(name) FAILED: \(describe(error))") }
}

// Canonical clip used for everything below
let (_, owSrc) = try! readWhole(clipsDir.appendingPathComponent("ow_mono_44k.wav"))
let owSourceStats = stats(owSrc)

// MARK: - D. Offline manual rendering: verify sample content, volume law, varispeed

print("\n=== D. Offline manual rendering (no device) ===")
func offlineRender(_ buf: AVAudioPCMBuffer, volume: Float, rate: Float, seconds: Double,
                   mixerOutputVolume: Float = 1, mixerTapPeak: UnsafeMutablePointer<Float>? = nil) throws -> AVAudioPCMBuffer {
    let e = AVAudioEngine()
    try e.enableManualRenderingMode(.offline, format: buf.format, maximumFrameCount: 4096)
    let p = AVAudioPlayerNode(), v = AVAudioUnitVarispeed()
    e.attach(p); e.attach(v)
    e.connect(p, to: v, format: buf.format)
    e.connect(v, to: e.mainMixerNode, format: buf.format)
    v.rate = rate
    p.volume = volume
    e.mainMixerNode.outputVolume = mixerOutputVolume
    if let mixerTapPeak {
        e.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { b, _ in
            mixerTapPeak.pointee = max(mixerTapPeak.pointee, stats(b).peak.max() ?? 0)
        }
    }
    try e.start()
    p.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
    p.play()
    let total = AVAudioFrameCount(seconds * buf.format.sampleRate)
    let out = AVAudioPCMBuffer(pcmFormat: e.manualRenderingFormat, frameCapacity: total)!
    let chunk = AVAudioPCMBuffer(pcmFormat: e.manualRenderingFormat, frameCapacity: 4096)!
    while out.frameLength < total {
        let n = min(4096, total - out.frameLength)
        let st = try e.renderOffline(n, to: chunk)
        guard st == .success else { print("renderOffline status=\(st.rawValue)"); break }
        for c in 0..<Int(chunk.format.channelCount) {
            (out.floatChannelData![c] + Int(out.frameLength)).update(from: chunk.floatChannelData![c], count: Int(chunk.frameLength))
        }
        out.frameLength += chunk.frameLength
    }
    e.stop()
    return out
}
do {
    let ow48 = try convert(owSrc, to: canonical48)
    let ref = stats(ow48)
    print(String(format: "source (converted) frames=%u nonZero=%d rms=%@", ow48.frameLength, ref.nonZeroFrames, fmt(ref.rms) as NSString))
    func energy(_ b: AVAudioPCMBuffer, _ c: Int) -> Double {
        var e = 0.0; for i in 0..<Int(b.frameLength) { let v = Double(b.floatChannelData![c][i]); e += v * v }; return e
    }
    let refEnergy = energy(ow48, 0)
    for (vol, rate) in [(Float(1.0), Float(1.0)), (Float(0.852), Float(1.0)), (Float(0.5), Float(1.0)), (Float(1.0), Float(2.0)), (Float(1.0), Float(0.5))] {
        let out = try offlineRender(ow48, volume: vol, rate: rate, seconds: 3.2)
        let s = stats(out)
        // amplitude gain from total energy (independent of alignment / duration)
        let gainL = sqrt(energy(out, 0) / refEnergy), gainR = sqrt(energy(out, 1) / refEnergy)
        var extra = ""
        if rate == 1.0 {
            // best integer lag by cross-correlation, then residual vs. vol*src at that lag
            var bestLag = 0, bestCorr = -Double.infinity
            let o = out.floatChannelData![0], r = ow48.floatChannelData![0], n = Int(ow48.frameLength)
            for lag in 0...512 {
                var c = 0.0
                for i in stride(from: 0, to: n - 1, by: 4) where i + lag < Int(out.frameLength) { c += Double(o[i + lag]) * Double(r[i]) }
                if c > bestCorr { bestCorr = c; bestLag = lag }
            }
            var maxErr: Float = 0, errE = 0.0
            for i in 0..<n where i + bestLag < Int(out.frameLength) {
                let d = o[i + bestLag] - vol * r[i]; maxErr = max(maxErr, abs(d)); errE += Double(d * d)
            }
            extra = String(format: " | best lag=%d frames (%.2f ms) max|out-vol*src|=%.6f SNR=%.1f dB", bestLag, Double(bestLag) / 48.0,
                           maxErr, 10 * log10(Double(vol * vol) * refEnergy / max(errE, 1e-30)))
        }
        print(String(format: "vol=%.3f rate=%.2f: nonZeroFrames=%d (%.3f s, x%.3f of source) amplitudeGain L/R=%.4f/%.4f (expected %.4f)%@",
                     vol, rate, s.nonZeroFrames, Double(s.nonZeroFrames) / 48_000, Double(s.nonZeroFrames) / Double(ref.nonZeroFrames),
                     gainL, gainR, rate == 1.0 ? Double(vol) : Double(vol) / sqrt(Double(rate)), extra as NSString))
    }
} catch { print("offline render FAILED: \(describe(error))") }

// D2. SAFETY GATE: prove offline that mainMixerNode.outputVolume = 0 yields an all-zero engine output,
// and find out whether a tap on mainMixerNode sees pre- or post-outputVolume samples.
do {
    let ow48 = try convert(owSrc, to: canonical48)
    let tapPeak = UnsafeMutablePointer<Float>.allocate(capacity: 1); tapPeak.pointee = 0
    let out = try offlineRender(ow48, volume: 1, rate: 1, seconds: 2.0, mixerOutputVolume: 0, mixerTapPeak: tapPeak)
    let s = stats(out, threshold: 0)
    print(String(format: "D2 mixer.outputVolume=0: engine output peak=%@ nonZeroFrames=%d (of %u) | mainMixer tap peak=%.4f",
                 fmt(s.peak) as NSString, s.nonZeroFrames, out.frameLength, tapPeak.pointee))
    if s.nonZeroFrames != 0 { print("SAFETY GATE FAILED: outputVolume=0 is not silent -> not starting a realtime engine"); exit(4) }
    print("D2 SAFETY GATE PASSED: outputVolume=0 output is bit-exact silence" + (tapPeak.pointee == 0
        ? " (mixer tap is post-volume)" : " (mixer tap is PRE-volume: a mixer tap cannot prove silence)"))
    tapPeak.deallocate()
} catch { print("D2 FAILED: \(describe(error)) -> not starting a realtime engine"); exit(4) }

// MARK: - E. Realtime engine (SILENT: mainMixer.outputVolume = 0)

if offlineOnly { print("--offline-only: skipping realtime engine"); exit(0) }
print("\n=== E. Realtime AVAudioEngine, 8 voices, mainMixer.outputVolume = 0 ===")

/// Tap bookkeeping. `arm(at:)` records a host time; the tap then reports the host time of the first
/// non-zero sample that is presented at or after that host time (older audio still in the tap pipeline is ignored).
final class TapState {
    let lock = NSLock()
    var armHost: UInt64 = 0
    var firstNonZeroHost: UInt64 = 0
    var peak: Float = 0
    var buffers = 0
    var frameSizes = Set<AVAudioFrameCount>()
    var hostValid = true
    func arm(at host: UInt64) { lock.lock(); armHost = host; firstNonZeroHost = 0; lock.unlock() }
    func disarm() { lock.lock(); armHost = 0; lock.unlock() }
    func result() -> UInt64 { lock.lock(); defer { lock.unlock() }; return firstNonZeroHost }
}
let voiceTap = TapState(), mixerTap = TapState()

let engine = AVAudioEngine()
if autoShutdownTest { engine.isAutoShutdownEnabled = true }
let fpInitial = physFootprintMB()
let tEngineObj = now()
let mixer = engine.mainMixerNode            // implicitly connects mixer -> outputNode; inputNode is never touched
mixer.outputVolume = 0                      // SILENCE before anything can render (verified offline in D2)
let hwFormat = engine.outputNode.outputFormat(forBus: 0)
print(String(format: "engine+mainMixer creation %.2f ms; outputNode hw format: %@; mixer.outputVolume=%.1f; isAutoShutdownEnabled=%@",
             elapsedMs(since: tEngineObj), hwFormat.description as NSString, mixer.outputVolume, engine.isAutoShutdownEnabled ? "true" : "false"))
let sr = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48_000
let canonical = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!

var configChanges = 0
let cfgObs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
    configChanges += 1
    print("!! AVAudioEngineConfigurationChange #\(configChanges) isRunning=\(engine.isRunning)")
}

let voiceCount = 8
var players: [AVAudioPlayerNode] = [], speeds: [AVAudioUnitVarispeed] = []
for _ in 0..<voiceCount {
    let p = AVAudioPlayerNode(), v = AVAudioUnitVarispeed()
    engine.attach(p); engine.attach(v)
    engine.connect(p, to: v, format: canonical)
    engine.connect(v, to: mixer, format: canonical)
    players.append(p); speeds.append(v)
}

// Preload: decode + convert every clip ONCE into the canonical format.
let tDecode = now()
let ow = try! convert(owSrc, to: canonical)
let (_, ouchSrc) = try! readWhole(clipsDir.appendingPathComponent("ouch.caf"))
let ouch = try! convert(ouchSrc, to: canonical)
print(String(format: "preload 2 clips (read+convert) %.2f ms; ow=%u frames (%.3f s), ouch=%u frames", elapsedMs(since: tDecode),
             ow.frameLength, Double(ow.frameLength) / sr, ouch.frameLength))
// 20 ms burst with a sharp onset: used for latency trials so consecutive trials never overlap.
let burst = AVAudioPCMBuffer(pcmFormat: canonical, frameCapacity: AVAudioFrameCount(sr * 0.02))!
burst.frameLength = burst.frameCapacity
for c in 0..<2 { for i in 0..<Int(burst.frameLength) { burst.floatChannelData![c][i] = 0.5 * Float(sin(Double(i) * 2 * .pi * 1000 / sr)) + (i == 0 ? 0.5 : 0) } }

func installTap(_ node: AVAudioNode, _ state: TapState) {
    node.installTap(onBus: 0, bufferSize: 256, format: nil) { buf, when in
        let s = stats(buf)
        state.lock.lock()
        state.buffers += 1
        state.frameSizes.insert(buf.frameLength)
        state.peak = max(state.peak, s.peak.max() ?? 0)
        if !when.isHostTimeValid { state.hostValid = false }
        if state.armHost != 0, state.firstNonZeroHost == 0, when.isHostTimeValid, let d = buf.floatChannelData {
            // first non-zero sample presented at/after armHost
            let startIdx = state.armHost > when.hostTime
                ? Int(ticksToMs(Int64(state.armHost - when.hostTime)) / 1000 * buf.format.sampleRate) : 0
            var i = max(0, startIdx)
            while i < Int(buf.frameLength) {
                if abs(d[0][i]) > 1e-6 { state.firstNonZeroHost = when.hostTime + msToTicks(Double(i) / buf.format.sampleRate * 1000); break }
                i += 1
            }
        }
        state.lock.unlock()
    }
}
installTap(speeds[0], voiceTap)   // pre-mixer: real sample content of voice 0
installTap(mixer, mixerTap)       // post-outputVolume: must stay all-zero (proves silence)

func outputUnitBufferFrames() -> String {
    guard let au = engine.outputNode.audioUnit else { return "no AU" }
    var v: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
    let st = AudioUnitGetProperty(au, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &v, &size)
    var mf: UInt32 = 0, size2 = UInt32(MemoryLayout<UInt32>.size)
    let st2 = AudioUnitGetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &mf, &size2)
    return "outputAU BufferFrameSize=\(v) [\(hex(st))] MaximumFramesPerSlice=\(mf) [\(hex(st2))]"
}
func deviceBufferFrames() -> String {
    let (st, v) = caGet(defaultOut, caAddr(kAudioDevicePropertyBufferFrameSize), UInt32(0))
    return "device BufferFrameSize=\(v) [\(hex(st))]"
}
/// Observed IO cycle: poll mixer.lastRenderTime and record sample-time steps for 300 ms.
func measureIOCycle() -> String {
    var last: Int64 = -1
    var steps: [Int64] = []
    let t0 = now()
    while elapsedMs(since: t0) < 300 {
        if let t = mixer.lastRenderTime, t.isSampleTimeValid, t.sampleTime != last {
            if last >= 0 { steps.append(t.sampleTime - last) }
            last = t.sampleTime
        }
        usleep(200)
    }
    let s = steps.sorted()
    return s.isEmpty ? "no render cycles observed" : "IO cycle: median step \(s[s.count / 2]) frames (\(String(format: "%.2f", Double(s[s.count / 2]) / sr * 1000)) ms), steps observed=\(s.count), distinct=\(Set(s).sorted())"
}

print("device runningSomewhere before start = \(isRunningSomewhere(defaultOut)); \(deviceBufferFrames())")
var t0 = now()
engine.prepare()
let prepareMs = elapsedMs(since: t0)
t0 = now()
do { try engine.start() } catch { print("engine.start FAILED: \(describe(error))"); exit(1) }
let startMs = elapsedMs(since: t0)
print(String(format: "COLD engine.prepare() %.2f ms, engine.start() %.2f ms, isRunning=%@", prepareMs, startMs, engine.isRunning ? "true" : "false"))
print(String(format: "outputNode.presentationLatency=%.2f ms, mixer.outputPresentationLatency=%.2f ms, player.outputPresentationLatency=%.2f ms",
             engine.outputNode.presentationLatency * 1000, mixer.outputPresentationLatency * 1000, players[0].outputPresentationLatency * 1000))
print("device runningSomewhere after start = \(isRunningSomewhere(defaultOut)); \(deviceBufferFrames()); \(outputUnitBufferFrames())")
print("E0 " + measureIOCycle())

/// One trigger on an idle (stopped) player: returns (ms until playerTime advanced, ms until host time of first non-zero sample).
func trigger(_ p: AVAudioPlayerNode, _ buf: AVAudioPCMBuffer, alreadyPlaying: Bool = false) -> (Double, Double) {
    let t0 = now()
    voiceTap.arm(at: t0)
    p.scheduleBuffer(buf, at: nil, options: [.interrupts], completionHandler: nil)
    if !alreadyPlaying { p.play() }
    var renderMs = -1.0
    if !alreadyPlaying {
        while elapsedMs(since: t0) < 1000 {
            if let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt), pt.sampleTime > 0 { renderMs = elapsedMs(since: t0); break }
            usleep(100)
        }
    }
    var sampleMs = -1.0
    while elapsedMs(since: t0) < 1000 {
        let h = voiceTap.result()
        if h != 0 { sampleMs = ticksToMs(Int64(h) - Int64(t0)); break }
        usleep(500)
    }
    voiceTap.disarm()
    return (renderMs, sampleMs)
}
func summary(_ xs: [Double]) -> String {
    let v = xs.filter { $0 >= 0 }.sorted()
    guard !v.isEmpty else { return "n/a" }
    let mean = v.reduce(0, +) / Double(v.count)
    return String(format: "n=%d min=%.2f median=%.2f mean=%.2f p90=%.2f max=%.2f ms", v.count, v.first!, v[v.count / 2], mean,
                  v[min(v.count - 1, Int(Double(v.count) * 0.9))], v.last!)
}
let presentMs = engine.outputNode.presentationLatency * 1000

func latencySuite(label: String) {
    // E1. Warm: engine running, voice stopped -> scheduleBuffer + play()
    var r: [Double] = [], s: [Double] = []
    for i in 0..<20 {
        let (a, b) = trigger(players[0], burst)
        r.append(a); s.append(b)
        usleep(useconds_t(60_000 + (i % 5) * 3_000))   // let the burst finish; de-correlate from the IO cycle
        players[0].stop()
    }
    print("\(label) E1 WARM stopped-player schedule+play -> playerTime advancing: \(summary(r))")
    print("\(label) E1 WARM stopped-player schedule+play -> first non-zero sample host time: \(summary(s)) (+ presentationLatency \(String(format: "%.2f", presentMs)) ms to the speaker)")
    // E1b. Pre-rolled: player already playing (silence), trigger = scheduleBuffer(.interrupts) only
    players[0].play()
    usleep(50_000)
    var s2: [Double] = []
    for i in 0..<20 {
        let (_, b) = trigger(players[0], burst, alreadyPlaying: true)
        s2.append(b)
        usleep(useconds_t(60_000 + (i % 5) * 3_000))
    }
    players[0].stop()
    print("\(label) E1b PRE-ROLLED playing-player scheduleBuffer(.interrupts) -> first non-zero sample host time: \(summary(s2))")
}
latencySuite(label: "[default IO buffer]")

// E2. Cold path: engine.stop() then start()+trigger (what an idle-stop-on-battery policy would cost).
var coldStart: [Double] = [], coldRender: [Double] = [], coldSample: [Double] = [], devStopped: [String] = []
for _ in 0..<5 {
    engine.stop()
    usleep(300_000)
    devStopped.append(isRunningSomewhere(defaultOut))
    let t = now()
    do { try engine.start() } catch { print("restart FAILED: \(describe(error))"); break }
    let s = elapsedMs(since: t)
    let (r, smp) = trigger(players[0], burst)
    coldStart.append(s); coldRender.append(r + s); coldSample.append(smp + s)
    usleep(60_000)
    players[0].stop()
}
print("E2 device runningSomewhere 300 ms after engine.stop(): \(devStopped)")
print("E2 STOPPED->start(): \(summary(coldStart))")
print("E2 STOPPED->start()+schedule+play -> playerTime advancing: \(summary(coldRender))")
print("E2 STOPPED->start()+schedule+play -> first non-zero sample host time: \(summary(coldSample))")

// E2b. pause() keeps the graph; resume with start().
var pauseStart: [Double] = [], devPaused: [String] = []
for _ in 0..<5 {
    engine.pause(); usleep(300_000)
    devPaused.append(isRunningSomewhere(defaultOut))
    let t = now(); try? engine.start(); pauseStart.append(elapsedMs(since: t))
}
print("E2b device runningSomewhere 300 ms after engine.pause(): \(devPaused)")
print("E2b PAUSED->start(): \(summary(pauseStart))")

// E3. 8 overlapping voices with different varispeed rates, sample-synchronous start.
let rates: [Float] = [0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.5, 2.0]
let doneLock = NSLock()
var doneTimes = [Double](repeating: -1, count: voiceCount)
let cpu0 = cpuSeconds()
let startHost = now() + msToTicks(50)
let tOverlap = now()
for (i, p) in players.enumerated() {
    speeds[i].rate = rates[i]
    p.volume = 0.5
    let buf = i % 2 == 0 ? ow : ouch
    p.scheduleBuffer(buf, at: nil, options: [], completionCallbackType: .dataPlayedBack) { _ in
        doneLock.lock(); doneTimes[i] = elapsedMs(since: tOverlap); doneLock.unlock()
    }
    p.play(at: AVAudioTime(hostTime: startHost))
}
usleep(400_000)
var sampleTimes: [Int64] = []
for p in players { if let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt) { sampleTimes.append(pt.sampleTime) } else { sampleTimes.append(-1) } }
print("E3 playerTime.sampleTime of all 8 voices 400 ms after scheduling (start at +50 ms): \(sampleTimes)")
while elapsedMs(since: tOverlap) < 4000 {
    doneLock.lock(); let all = doneTimes.allSatisfy { $0 >= 0 }; doneLock.unlock()
    if all { break }
    usleep(10_000)
}
let cpu1 = cpuSeconds()
let overlapS = elapsedMs(since: tOverlap) / 1000
doneLock.lock()
for i in 0..<voiceCount {
    let dur = Double((i % 2 == 0 ? ow : ouch).frameLength) / sr / Double(rates[i])
    print(String(format: "  voice %d rate %.2f: expected end ~%.0f ms (incl. +50 ms start offset), .dataPlayedBack at %.0f ms", i, rates[i], dur * 1000 + 50, doneTimes[i]))
}
doneLock.unlock()
print(String(format: "E3 process CPU during %.2f s of 8-voice playback (2 taps computing stats included): %.3f s (%.1f%% of one core)",
             overlapS, cpu1 - cpu0, (cpu1 - cpu0) / overlapS * 100))
for p in players { p.stop() }
for v in speeds { v.rate = 1 }
let cpuIdle0 = cpuSeconds(); usleep(1_000_000); let cpuIdle1 = cpuSeconds()
print(String(format: "E3b process CPU with engine running, all voices stopped, 1 s: %.1f%% of one core", (cpuIdle1 - cpuIdle0) * 100))

// E4. Memory of decoded buffers.
let fpBefore = physFootprintMB()
var cache: [AVAudioPCMBuffer] = []
let tLoad = now()
for _ in 0..<64 { cache.append(try! convert(owSrc, to: canonical)) }
let loadMs = elapsedMs(since: tLoad)
let fpAfter = physFootprintMB()
let bytes = cache.reduce(0) { $0 + Int($1.frameLength) * Int($1.format.channelCount) * 4 }
let seconds = cache.reduce(0.0) { $0 + Double($1.frameLength) / sr }
print(String(format: "E4 64 decoded clips: %.1f s audio, theoretical %.2f MB (%.1f KB per second), phys_footprint %.1f -> %.1f MB (delta %.2f MB); convert time %.1f ms total (%.2f ms/clip); footprint before engine %.1f MB",
             seconds, Double(bytes) / 1_048_576, Double(bytes) / seconds / 1024, fpBefore, fpAfter, fpAfter - fpBefore, loadMs, loadMs / 64, fpInitial))
cache.removeAll()

// E6. Optional: request a smaller IO buffer for THIS process's output unit (transient HAL client request,
// released when the engine stops / process exits). Measures how latency scales with the IO size.
if ioBufferFrames > 0, let au = engine.outputNode.audioUnit {
    engine.stop()
    var v = UInt32(ioBufferFrames)
    let st = AudioUnitSetProperty(au, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &v, UInt32(MemoryLayout<UInt32>.size))
    print("E6 AudioUnitSetProperty(outputAU, BufferFrameSize=\(ioBufferFrames)) status=\(hex(st))")
    do { try engine.start() } catch { print("E6 start FAILED: \(describe(error))") }
    print("E6 \(deviceBufferFrames()); \(outputUnitBufferFrames()); " + measureIOCycle())
    latencySuite(label: "[IO buffer \(ioBufferFrames)]")
}

// E5. Optional (--autoshutdown): isAutoShutdownEnabled was set before start; remove taps (they keep pulling),
// then watch whether the device IO stops while idle, and what the first hit costs afterwards.
if autoShutdownTest {
    speeds[0].removeTap(onBus: 0); mixer.removeTap(onBus: 0)
    let c0 = cpuSeconds(); usleep(1_000_000); let c1 = cpuSeconds()
    print(String(format: "E5 process CPU, engine running, no taps, 8 idle voices, 1 s: %.1f%% of one core", (c1 - c0) * 100))
    print("E5 taps removed; isAutoShutdownEnabled=\(engine.isAutoShutdownEnabled); polling device runningSomewhere while idle (max 30 s)…")
    let tIdle = now()
    var lastState = isRunningSomewhere(defaultOut)
    print(String(format: "   t=%.2f s runningSomewhere=%@ engine.isRunning=%@", 0.0, lastState as NSString, engine.isRunning ? "true" : "false"))
    var stoppedAt = -1.0
    while elapsedMs(since: tIdle) < 30_000 {
        usleep(100_000)
        let s = isRunningSomewhere(defaultOut)
        if s != lastState {
            print(String(format: "   t=%.2f s runningSomewhere=%@ engine.isRunning=%@", elapsedMs(since: tIdle) / 1000, s as NSString, engine.isRunning ? "true" : "false"))
            lastState = s
            if s == "0" { stoppedAt = elapsedMs(since: tIdle); break }
        }
    }
    if stoppedAt < 0 { print("   device IO still running after 30 s idle") }
    // first hit after shutdown: no tap any more, so measure playerTime advancing only
    let t = now()
    players[0].scheduleBuffer(burst, at: nil, options: [.interrupts], completionHandler: nil)
    players[0].play()
    var renderMs = -1.0
    while elapsedMs(since: t) < 2000 {
        if let nt = players[0].lastRenderTime, let pt = players[0].playerTime(forNodeTime: nt), pt.sampleTime > 0 { renderMs = elapsedMs(since: t); break }
        usleep(100)
    }
    print(String(format: "E5 first trigger after idle: playerTime advancing after %.2f ms; runningSomewhere now=%@ isRunning=%@",
                 renderMs, isRunningSomewhere(defaultOut) as NSString, engine.isRunning ? "true" : "false"))
    usleep(100_000)
    players[0].stop()
} else {
    // Silence verification (taps still installed)
    voiceTap.lock.lock(); mixerTap.lock.lock()
    print(String(format: "SILENCE CHECK: voice-0 tap (pre-mixer) peak=%.4f over %d buffers sizes=%@ | mainMixer tap (post outputVolume=0) peak=%.6f over %d buffers hostTimeValid=%@",
                 voiceTap.peak, voiceTap.buffers, "\(voiceTap.frameSizes.sorted())" as NSString, mixerTap.peak, mixerTap.buffers,
                 mixerTap.hostValid ? "true" : "false"))
    voiceTap.lock.unlock(); mixerTap.lock.unlock()
    speeds[0].removeTap(onBus: 0); mixer.removeTap(onBus: 0)
}

engine.stop()
NotificationCenter.default.removeObserver(cfgObs)
var after: [String] = []
for _ in 0..<5 { usleep(200_000); after.append(isRunningSomewhere(defaultOut)) }
print("engine stopped; isRunning=\(engine.isRunning); config changes seen=\(configChanges); device runningSomewhere every 200 ms after stop: \(after); \(deviceBufferFrames())")
print("DONE")
exit(0)
