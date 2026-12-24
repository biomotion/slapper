// slap-recorder — record the SPU accelerometer at 800 Hz to CSV under a label, with a live peak meter.
//
// build: swiftc -O -swift-version 5 SPUKit.swift slap-recorder/main.swift -o slap-recorder/slap-recorder
//
//   slap-recorder <label> <seconds> [--out DIR] [--interval US] [--show G] [--quiet]
//   slap-recorder --sleep-now          put the accelerometer back to sleep (use after a kill -9 / crash)
//   slap-recorder --status             print driver state and whether the sensor is currently streaming
//
// Always restores the driver on exit: normal end, Ctrl-C (SIGINT), SIGTERM, SIGHUP, and an internal hard
// timeout.  SIGKILL cannot be caught -> the sensor keeps streaming; run `slap-recorder --sleep-now`.
//
// Restore policy ("put back what you found"): before waking, the recorder measures whether the accel is
// already streaming (DebugState._num_events rising) and at what rate.  On exit it writes 0/0/0 if it was
// asleep, or re-applies the measured rate if another client had it awake.
//
// CSV columns:
//   t_s        kernel timestamp of the report (s, relative to the first report)
//   seq        16-bit report sequence counter (bytes 0-1); gaps = dropped reports
//   x_g,y_g,z_g  acceleration in g (Int32 LE @6/10/14 / 65536)
//   temp_c     IMU die temperature (Int32 LE @18 / 65536)
//   lin_g      |a - gravity|, gravity = EMA(tau 0.5 s), frozen while lin > 0.05 g
//   jerk_gps   (|dx|+|dy|+|dz|)/dt of the gravity-removed signal (g/s)
//   hid_idle_ms  ms since the last keyboard/trackpad/mouse input (IOHIDSystem HIDIdleTime, sampled at 50 Hz)
//   lag_ms     callback arrival time - kernel timestamp (shows batched delivery)
import Foundation
import IOKit
import IOKit.hid

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
func die(_ s: String, _ code: Int32 = 64) -> Never { fputs("slap-recorder: \(s)\n", stderr); exit(code) }
func opt(_ n: String) -> String? {
    guard let i = args.firstIndex(of: n), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func flag(_ n: String) -> Bool { guard let i = args.firstIndex(of: n) else { return false }; args.remove(at: i); return true }

// ------------------------------------------------------------------ helpers
func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }

/// Events/s currently produced by the accel driver, measured from DebugState._num_events.
func measureStreamingRate(window: Double = 0.4) -> Double {
    guard let a = readDriverState(usage: SPU.accel)?.numEvents else { return 0 }
    let t0 = Date(); pause(window)
    guard let b = readDriverState(usage: SPU.accel)?.numEvents else { return 0 }
    let d = b - a          // the counter resets when the sensor is (re)started -> clamp
    return d > 0 ? Double(d) / Date().timeIntervalSince(t0) : 0
}

func nearestAllowedInterval(rateHz: Double) -> Int32 {
    let allowed: [(Double, Int32)] = [(50, 20000), (100, 10000), (200, 5000), (400, 2500), (800, 1250)]
    return allowed.min { abs($0.0 - rateHz) < abs($1.0 - rateHz) }!.1
}

let hidSystem: io_service_t = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
func hidIdleMs() -> Double {
    guard hidSystem != 0, let n = regProp(hidSystem, "HIDIdleTime") as? NSNumber else { return -1 }
    return n.doubleValue / 1e6
}

// ------------------------------------------------------------------ utility modes
if flag("--sleep-now") {
    print("before: \(readDriverState(usage: SPU.accel).map { "\($0)" } ?? "accel driver not found")")
    let r = sleepSensor(usage: SPU.accel)
    print("sleep accel: \(r)")
    pause(0.5)
    print("streaming now: \(String(format: "%.0f", measureStreamingRate())) events/s (expect 0)")
    exit(r.allOK ? 0 : 1)
}
if flag("--status") {
    print("accel: \(readDriverState(usage: SPU.accel).map { "\($0)" } ?? "not found")")
    print("gyro : \(readDriverState(usage: SPU.gyro).map { "\($0)" } ?? "not found")")
    print(String(format: "accel streaming: %.0f events/s", measureStreamingRate()))
    exit(0)
}

// ------------------------------------------------------------------ arguments
let outDir = opt("--out") ?? "recordings"
let intervalUS = opt("--interval").flatMap { Int32($0) } ?? 1250
let showG = opt("--show").flatMap { Double($0) } ?? 0.03
let quiet = flag("--quiet")
guard args.count >= 2, let seconds = Double(args[1]), seconds > 0 else {
    die("usage: slap-recorder <label> <seconds> [--out DIR] [--interval US] [--show G] [--quiet] | --sleep-now | --status")
}
let label = args[0].replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
let duration = min(seconds, 600)
if seconds > 600 { print("note: capped at 600 s") }

// ------------------------------------------------------------------ restore bookkeeping
let preRate = measureStreamingRate()
let preInterval: Int32? = preRate > 5 ? nearestAllowedInterval(rateHz: preRate) : nil
print(String(format: "pre-state: accel streaming %.0f events/s -> on exit will %@", preRate,
             preInterval.map { "re-apply ReportInterval=\($0) (another client was using it)" } ?? "put it to sleep (0/0/0)"))

let restoreLock = NSLock()
var restored = false
func restoreDriver(_ why: String) {
    restoreLock.lock(); defer { restoreLock.unlock() }
    guard !restored else { return }
    restored = true
    let r = preInterval.map { wake(usage: SPU.accel, intervalUS: $0) } ?? sleepSensor(usage: SPU.accel)
    print("restore (\(why)): \(r)")
}

// ------------------------------------------------------------------ output file
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let stamp: String = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
let csvPath = "\(outDir)/\(label)_\(stamp).csv"
guard FileManager.default.createFile(atPath: csvPath, contents: nil), let fh = FileHandle(forWritingAtPath: csvPath) else {
    die("cannot create \(csvPath)")
}
fh.write("t_s,seq,x_g,y_g,z_g,temp_c,lin_g,jerk_gps,hid_idle_ms,lag_ms\n".data(using: .utf8)!)

// ------------------------------------------------------------------ state (touched only on `q`)
// bytes 0-1 count 800 Hz base ticks, so the per-report step is interval/1250 (1 at 800 Hz, 8 at 100 Hz)
let seqStep = max(1, Int((Double(intervalUS) / 1250).rounded()))
let q = DispatchQueue(label: "slap-recorder.spu", qos: .userInteractive)
final class State {
    var n = 0, nWindow = 0, seqGaps = 0, lastSeq = -1
    var t0: UInt64 = 0, lastTs: UInt64 = 0
    var g = SIMD3<Double>(0, 0, 0), prevLin = SIMD3<Double>(0, 0, 0), haveG = false
    var winLin = 0.0, winJerk = 0.0, maxLin = 0.0, maxJerk = 0.0, maxRaw = 0.0
    var tMaxLin = 0.0
    var hidIdle = -1.0
    var tight = 0, lastArrival: UInt64 = 0
    var buf = ""
}
let st = State()
st.buf.reserveCapacity(1 << 20)

func flushCSV() { if !st.buf.isEmpty { fh.write(st.buf.data(using: .utf8)!); st.buf.removeAll(keepingCapacity: true) } }

let reader = SPUReader(usage: SPU.accel, queue: q)
reader.onReport = { p, len, ts in
    guard len == SPU.reportLength else { return }
    let arrival = mach_absolute_time()
    if st.lastArrival != 0, Double(arrival &- st.lastArrival) * machTickNs < 200_000 { st.tight += 1 }
    st.lastArrival = arrival
    let seq = Int(p[0]) | Int(p[1]) << 8
    if st.lastSeq >= 0, seq != (st.lastSeq + seqStep) & 0xFFFF { st.seqGaps += 1 }
    st.lastSeq = seq
    let a = SIMD3(decodeQ16(p, 6), decodeQ16(p, 10), decodeQ16(p, 14))
    let temp = decodeQ16(p, 18)
    if st.t0 == 0 { st.t0 = ts; st.lastTs = ts }
    let dt = max(Double(ts &- st.lastTs) * machTickNs / 1e9, 1e-4)
    st.lastTs = ts
    if !st.haveG { st.g = a; st.haveG = true }
    var lin = a - st.g
    var m = (lin * lin).sum().squareRoot()
    if m < 0.05 {                                     // freeze gravity during impacts
        let k = exp(-dt / 0.5)
        st.g = k * st.g + (1 - k) * a
        lin = a - st.g; m = (lin * lin).sum().squareRoot()
    }
    let d = lin - st.prevLin
    st.prevLin = lin
    let jerk = st.n == 0 ? 0 : (abs(d.x) + abs(d.y) + abs(d.z)) / dt
    let t = Double(ts &- st.t0) * machTickNs / 1e9
    st.n += 1; st.nWindow += 1
    if t > 0.3 {                                      // let the gravity estimate settle first
        st.winLin = max(st.winLin, m); st.winJerk = max(st.winJerk, jerk)
        if m > st.maxLin { st.maxLin = m; st.tMaxLin = t }
        st.maxJerk = max(st.maxJerk, jerk)
    }
    st.maxRaw = max(st.maxRaw, (a * a).sum().squareRoot())
    let lag = Double(Int64(bitPattern: arrival &- ts)) * machTickNs / 1e6
    st.buf += String(format: "%.6f,%d,%.5f,%.5f,%.5f,%.3f,%.5f,%.2f,%.0f,%.3f\n", t, seq, a.x, a.y, a.z, temp, m, jerk, st.hidIdle, lag)
    if st.buf.utf8.count > 512 * 1024 { flushCSV() }
}

// ------------------------------------------------------------------ shutdown path (single place)
let startWall = Date()
var idleTimer: DispatchSourceTimer?
var meter: DispatchSourceTimer?
func finish(_ why: String, code: Int32) -> Never {
    print("\nstopping (\(why)) ...")
    reader.stop()                                     // waits for the cancel handler; no more callbacks
    q.sync { idleTimer?.cancel(); meter?.cancel(); flushCSV() }
    fh.closeFile()
    restoreDriver(why)
    let wall = Date().timeIntervalSince(startWall)
    q.sync {
        print(String(format: "summary: %d reports in %.2f s (%.1f/s), seq gaps=%d, max |lin|=%.3f g at t=%.2f s, max jerk=%.0f g/s, max |a|=%.3f g",
                     st.n, wall, Double(st.n) / max(wall, 1e-3), st.seqGaps, st.maxLin, st.tMaxLin, st.maxJerk, st.maxRaw))
        print("delivery: \(st.tight)/\(max(0, st.n - 1)) reports arrived <200 µs after the previous one (~7/8 = 8-sample batches every 10 ms, ~0 = per-sample)")
    }
    print(String(format: "streaming after restore: %.0f events/s", measureStreamingRate()))
    print("csv: \(csvPath)")
    exit(code)
}

// Signals -> orderly shutdown (handled on the main queue, never inside the signal handler itself).
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { finish("signal \(sig)", code: 130) }
    s.resume()
    signalSources.append(s)
}
// Hard timeout independent of everything else (restores, then exits).
DispatchQueue.global().asyncAfter(deadline: .now() + duration + 8) {
    print("HARD TIMEOUT"); restoreDriver("hard timeout"); exit(4)
}

// ------------------------------------------------------------------ go
print("label=\(label) seconds=\(duration) interval=\(intervalUS) us -> \(csvPath)")
let w = wake(usage: SPU.accel, intervalUS: intervalUS)
print("wake: \(w)")
guard w.allOK else { restoreDriver("wake failed"); die("wake failed", 2) }
let openRC = reader.start()
print("IOHIDDeviceOpen -> \(rc(openRC))")
guard openRC == kIOReturnSuccess else { restoreDriver("open failed"); die("open failed: \(rc(openRC))", 3) }

// HIDIdleTime sampler (50 Hz) and live meter (10 Hz), both on the reader queue -> no locks.
let idle = DispatchSource.makeTimerSource(queue: q)
idle.schedule(deadline: .now(), repeating: .milliseconds(20))
idle.setEventHandler { st.hidIdle = hidIdleMs() }
idle.resume()
idleTimer = idle

var tick = 0
let meterSource = DispatchSource.makeTimerSource(queue: q)
meterSource.schedule(deadline: .now() + 0.1, repeating: .milliseconds(100))
meterSource.setEventHandler {
    tick += 1
    let elapsed = Date().timeIntervalSince(startWall)
    let show = st.winLin >= showG
    if (!quiet && show) || tick % 10 == 0 {
        let bars = min(40, Int(st.winLin / 0.05))
        print(String(format: "%6.1fs %4d/s  lin %6.3f g  jerk %7.1f g/s  |%@%@|  max %.3f g / %.0f g/s%@",
                     elapsed, st.nWindow * 10, st.winLin, st.winJerk,
                     String(repeating: "#", count: bars), String(repeating: " ", count: 40 - bars),
                     st.maxLin, st.maxJerk, show ? "  <" : ""))
    }
    st.winLin = 0; st.winJerk = 0; st.nWindow = 0
}
meterSource.resume()
meter = meterSource

DispatchQueue.main.asyncAfter(deadline: .now() + duration) { finish("done", code: 0) }
dispatchMain()
