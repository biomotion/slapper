// spuprobe — probe for the SPU accelerometer / gyroscope (no root).
//
// build: swiftc -O -swift-version 5 SPUKit.swift spuprobe/main.swift -o spuprobe
//
//   spuprobe state                                   read accel+gyro driver state (read-only)
//   spuprobe wake  <usage> <intervalUS>              write ReportingState=1 PowerState=1 ReportInterval=us
//   spuprobe set   <usage> <rs> <ps> <intervalUS>    write arbitrary values (restore experiments)
//   spuprobe setkey <usage> <key> <value>            write ONE of the three keys
//   spuprobe sleep <usage>                           write 0/0/0
//   spuprobe stream <usage> <secs> [opts]            open device, count + analyse reports
//        --wake <us>     wake the driver first        --restore    write 0/0/0 at the end
//        --dump <n>      hex-dump first n reports      --quiet      summary only (CPU runs)
//        --log <file>    write all output to file      --csv <file> write t,x,y,z
//        --no-access-check  do not call IOHIDCheckAccess (clean TCC log attribution)
//   spuprobe sweep <usage> <secsEach> <us> [us ...]  wake at each interval, measure reports/s, restore 0/0/0
//
// usage: 3 = accel, 9 = gyro.  Only these two drivers can be written (enforced in SPUKit).
// Every run exits on its own (hard timeout = run time + 10 s, max 70 s).
import Foundation
import IOKit
import IOKit.hid

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())

func fail(_ s: String) -> Never { print("ERROR: \(s)"); exit(64) }
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i); return true
}

if let logPath = opt("--log") {
    guard freopen(logPath, "a", stdout) != nil else { fail("cannot open log \(logPath)") }
    setvbuf(stdout, nil, _IOLBF, 0)
    dup2(fileno(stdout), fileno(stderr))
}
print("=== spuprobe pid=\(getpid()) uid=\(getuid()) euid=\(geteuid()) \(Date()) args=\(CommandLine.arguments.dropFirst().joined(separator: " "))")
print("bundle=\(Bundle.main.bundleIdentifier ?? "-") exe=\(CommandLine.arguments[0])")

// ---------------------------------------------------------------- safety: hard timeout
var restoreOnTimeout: Int? = nil   // usage to put back to sleep if we time out
func armHardTimeout(_ seconds: Double) {
    let s = min(seconds, 70)
    DispatchQueue.global().asyncAfter(deadline: .now() + s) {
        print("HARD TIMEOUT after \(s) s")
        if let u = restoreOnTimeout { print("timeout restore usage \(u): \(sleepSensor(usage: u))") }
        exit(4)
    }
}

func printState(_ tag: String) {
    for u in [SPU.accel, SPU.gyro] {
        let name = u == SPU.accel ? "accel" : "gyro "
        print("[\(tag)] \(name): \(readDriverState(usage: u).map { "\($0)" } ?? "driver not found")")
    }
}

func parseUsage(_ s: String?) -> Int {
    guard let s, let u = Int(s), SPU.writableUsages.contains(u) else { fail("usage must be 3 (accel) or 9 (gyro)") }
    return u
}

// ---------------------------------------------------------------- recording
struct Raw { var bytes: [UInt8]; var ts: UInt64; var arrival: UInt64 }

final class Recorder {
    let lock = NSLock()
    var count = 0
    var lengths: [Int: Int] = [:]
    var store: [Raw] = []
    let maxStore: Int
    var keep = true
    var lastArrival: UInt64 = 0
    var tightGaps = 0          // callbacks arriving <200 µs after the previous one (= batched delivery)
    init(maxStore: Int) { self.maxStore = maxStore; store.reserveCapacity(min(maxStore, 60000)) }
    func add(_ p: UnsafePointer<UInt8>, _ n: Int, _ ts: UInt64) {
        let arrival = mach_absolute_time()
        lock.lock()
        count += 1
        lengths[n, default: 0] += 1
        if lastArrival != 0, Double(arrival &- lastArrival) * machTickNs < 200_000 { tightGaps += 1 }
        lastArrival = arrival
        if keep && store.count < maxStore { store.append(Raw(bytes: Array(UnsafeBufferPointer(start: p, count: n)), ts: ts, arrival: arrival)) }
        lock.unlock()
    }
    func snapshot() -> (Int, [Int: Int], [Raw]) { lock.lock(); defer { lock.unlock() }; return (count, lengths, store) }
    func tight() -> Int { lock.lock(); defer { lock.unlock() }; return tightGaps }
    func reset() { lock.lock(); count = 0; lengths = [:]; store.removeAll(keepingCapacity: true); lock.unlock() }
}

func cpuSeconds() -> Double {
    var ru = rusage(); getrusage(RUSAGE_SELF, &ru)
    return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
}

func percentile(_ v: [Double], _ p: Double) -> Double {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted(); return s[min(s.count - 1, max(0, Int((p / 100) * Double(s.count - 1))))]
}

func histogram(_ name: String, _ deltasUS: [Double]) {
    let edges: [Double] = [0, 50, 200, 600, 1000, 1150, 1350, 1600, 2600, 5500, 10500, 21000, .infinity]
    var bins = [Int](repeating: 0, count: edges.count - 1)
    for d in deltasUS { for i in 0..<(edges.count - 1) where d >= edges[i] && d < edges[i + 1] { bins[i] += 1; break } }
    print("  \(name) histogram (µs, n=\(deltasUS.count), p1=\(f1(percentile(deltasUS, 1))) p50=\(f1(percentile(deltasUS, 50))) p99=\(f1(percentile(deltasUS, 99))) max=\(f1(deltasUS.max() ?? .nan))):")
    for i in 0..<bins.count where bins[i] > 0 {
        print(String(format: "    [%7.0f, %7.0f) %6d  %5.1f%%", edges[i], edges[i + 1], bins[i], 100 * Double(bins[i]) / Double(max(1, deltasUS.count))))
    }
}
func f1(_ d: Double) -> String { String(format: "%.1f", d) }
func f4(_ d: Double) -> String { String(format: "%.4f", d) }

func analyse(_ raws: [Raw], usage: Int, dump: Int) {
    let r22 = raws.filter { $0.bytes.count == SPU.reportLength }
    print("analysis: stored=\(raws.count) len22=\(r22.count)")
    for (i, r) in raws.prefix(dump).enumerated() {
        let x = r.bytes.count >= 18 ? r.bytes.withUnsafeBufferPointer { b in (decodeQ16(b.baseAddress!, 6), decodeQ16(b.baseAddress!, 10), decodeQ16(b.baseAddress!, 14)) } : (0, 0, 0)
        print(String(format: "  #%02d ts=%llu len=%d  %@   xyz=(%+.4f %+.4f %+.4f)", i, r.ts, r.bytes.count,
                     r.bytes.map { String(format: "%02x", $0) }.joined(separator: " "), x.0, x.1, x.2))
    }
    guard r22.count >= 2 else { print("  (not enough 22-byte reports for analysis)"); return }

    // --- physical values
    var sx = 0.0, sy = 0.0, sz = 0.0, sm = 0.0, sm2 = 0.0
    var xs: [Double] = [], ys: [Double] = [], zs: [Double] = []
    for r in r22 {
        r.bytes.withUnsafeBufferPointer { b in
            let p = b.baseAddress!
            let x = decodeQ16(p, 6), y = decodeQ16(p, 10), z = decodeQ16(p, 14)
            xs.append(x); ys.append(y); zs.append(z)
            sx += x; sy += y; sz += z
            let m = (x * x + y * y + z * z).squareRoot(); sm += m; sm2 += m * m
        }
    }
    let n = Double(r22.count)
    func sd(_ v: [Double]) -> Double { let m = v.reduce(0, +) / Double(v.count); return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot() }
    let unit = usage == SPU.accel ? "g" : "deg/s"
    print("  mean x=\(f4(sx / n)) y=\(f4(sy / n)) z=\(f4(sz / n)) \(unit);  sd x=\(f4(sd(xs))) y=\(f4(sd(ys))) z=\(f4(sd(zs)))")
    print("  mean |v|=\(f4(sm / n)) \(unit)  sd|v|=\(f4((sm2 / n - (sm / n) * (sm / n)).squareRoot()))  min/max x=[\(f4(xs.min()!)), \(f4(xs.max()!))] y=[\(f4(ys.min()!)), \(f4(ys.max()!))] z=[\(f4(zs.min()!)), \(f4(zs.max()!))]")
    if usage == SPU.accel {
        let axes = [("x", sx / n), ("y", sy / n), ("z", sz / n)]
        let dom = axes.max { abs($0.1) < abs($1.1) }!
        print("  gravity axis: \(dom.0) (\(f4(dom.1)) g)")
    }

    // --- header / trailer bytes
    print("  header/trailer byte analysis over \(r22.count) reports:")
    for off in [0, 1, 2, 3, 4, 5, 18, 19, 20, 21] {
        let v = r22.map { Int($0.bytes[off]) }
        let distinct = Set(v)
        let sample = Array(distinct.sorted().prefix(8))
        print("    u8 @\(off): distinct=\(distinct.count) min=\(v.min()!) max=\(v.max()!) first8=\(v.prefix(8).map(String.init).joined(separator: ",")) values\(distinct.count > 8 ? "(first8 sorted)" : "")=\(sample)")
    }
    func fieldAnalysis(_ name: String, _ get: (Raw) -> UInt64, bits: Int) {
        let v = r22.map(get)
        let distinct = Set(v).count
        var inc = 0, dec = 0, eq = 0
        var deltas: [Double] = []
        var perTick: [Double] = []
        let mod = bits == 64 ? 0 : (UInt64(1) << UInt64(bits))
        for i in 1..<v.count {
            let a = v[i - 1], b = v[i]
            if b > a { inc += 1 } else if b < a { dec += 1 } else { eq += 1 }
            let d: UInt64 = mod == 0 ? b &- a : (b &+ mod &- a) % mod
            deltas.append(Double(d))
            let dts = Double(r22[i].ts &- r22[i - 1].ts) * machTickNs / 1000
            if dts > 0 { perTick.append(Double(d) / dts) }
        }
        print("    \(name): distinct=\(distinct) first=\(v.prefix(4).map { String($0) }.joined(separator: ",")) inc=\(inc) dec=\(dec) eq=\(eq) modDelta p50=\(f1(percentile(deltas, 50))) p1=\(f1(percentile(deltas, 1))) p99=\(f1(percentile(deltas, 99))) delta/µs(kernel ts) p50=\(f4(percentile(perTick, 50)))")
    }
    func u16(_ r: Raw, _ o: Int) -> UInt64 { UInt64(r.bytes[o]) | UInt64(r.bytes[o + 1]) << 8 }
    func u32(_ r: Raw, _ o: Int) -> UInt64 { u16(r, o) | u16(r, o + 2) << 16 }
    fieldAnalysis("u16 @0", { u16($0, 0) }, bits: 16)
    fieldAnalysis("u16 @2", { u16($0, 2) }, bits: 16)
    fieldAnalysis("u16 @4", { u16($0, 4) }, bits: 16)
    fieldAnalysis("u32 @0", { u32($0, 0) }, bits: 32)
    fieldAnalysis("u32 @2", { u32($0, 2) }, bits: 32)
    fieldAnalysis("u16 @18", { u16($0, 18) }, bits: 16)
    fieldAnalysis("u16 @20", { u16($0, 20) }, bits: 16)
    fieldAnalysis("u32 @18", { u32($0, 18) }, bits: 32)

    // --- timing
    var dKernel: [Double] = [], dArrival: [Double] = [], latency: [Double] = []
    for i in 1..<r22.count {
        dKernel.append(Double(r22[i].ts &- r22[i - 1].ts) * machTickNs / 1000)
        dArrival.append(Double(r22[i].arrival &- r22[i - 1].arrival) * machTickNs / 1000)
    }
    for r in r22 { latency.append(Double(Int64(bitPattern: r.arrival &- r.ts)) * machTickNs / 1000) }
    let spanS = Double(r22.last!.ts - r22.first!.ts) * machTickNs / 1e9
    print("  kernel-ts span=\(f4(spanS)) s -> \(f1(Double(r22.count - 1) / spanS)) reports/s")
    histogram("kernel timestamp delta", dKernel)
    histogram("callback arrival delta", dArrival)
    print("  callback latency (arrival - kernel ts) µs: p50=\(f1(percentile(latency, 50))) p99=\(f1(percentile(latency, 99))) max=\(f1(latency.max()!))")
    let burstK = dKernel.filter { $0 < 200 }.count, burstA = dArrival.filter { $0 < 200 }.count
    print("  bursts: kernel-ts deltas <200µs: \(burstK)/\(dKernel.count); arrival deltas <200µs: \(burstA)/\(dArrival.count)")
}

// ---------------------------------------------------------------- commands
let cmd = args.first ?? "state"
args = Array(args.dropFirst())

switch cmd {
case "state":
    printState("state")

case "wake":
    let u = parseUsage(args.first)
    guard args.count > 1, let us = Int32(args[1]) else { fail("wake <usage> <intervalUS>") }
    printState("before")
    print("wake usage=\(u): \(wake(usage: u, intervalUS: us))")
    printState("after")

case "set":
    let u = parseUsage(args.first)
    guard args.count > 3, let a = Int32(args[1]), let b = Int32(args[2]), let c = Int32(args[3]) else { fail("set <usage> <rs> <ps> <us>") }
    printState("before")
    print("set usage=\(u): \(writeDriver(usage: u, reporting: a, power: b, intervalUS: c))")
    printState("after")

case "setkey":
    let u = parseUsage(args.first)
    let allowed = [SPU.keyReporting, SPU.keyPower, SPU.keyInterval]
    guard args.count > 2, allowed.contains(args[1]), let v = Int32(args[2]) else { fail("setkey <usage> <\(allowed.joined(separator: "|"))> <value>") }
    guard let d = findSPU("AppleSPUHIDDriver", usage: u) else { fail("driver not found") }
    printState("before")
    print("setkey usage=\(u) \(args[1])=\(v) -> \(rc(IORegistryEntrySetCFProperty(d, args[1] as CFString, NSNumber(value: v))))")
    IOObjectRelease(d)
    printState("after")

case "sleep":
    let u = parseUsage(args.first)
    printState("before")
    print("sleep usage=\(u): \(sleepSensor(usage: u))")
    printState("after")

case "stream":
    let wakeUS = opt("--wake").flatMap { Int32($0) }
    let dump = opt("--dump").flatMap { Int($0) } ?? 20
    let csvPath = opt("--csv")
    let restore = flag("--restore")
    let quiet = flag("--quiet")
    let noAccessCheck = flag("--no-access-check")   // skip IOHIDCheckAccess so TCC logs show only what IOHIDDeviceOpen itself does
    let u = parseUsage(args.first)
    let secs = args.count > 1 ? (Double(args[1]) ?? 3) : 3
    armHardTimeout(secs + 10)
    printState("before")
    if let us = wakeUS {
        if restore { restoreOnTimeout = u }
        print("wake usage=\(u) interval=\(us): \(wake(usage: u, intervalUS: us))")
        printState("after-wake")
    }
    if !noAccessCheck { print("IOHIDCheckAccess(ListenEvent) before open: \(listenEventAccess())") }
    let q = DispatchQueue(label: "spu.reader", qos: .userInteractive)
    let rec = Recorder(maxStore: quiet ? 0 : 60000)
    let reader = SPUReader(usage: u, queue: q)
    reader.onReport = { p, n, ts in rec.add(p, n, ts) }
    let cpu0 = cpuSeconds(), wall0 = Date()
    let openRC = reader.start()
    print("IOHIDDeviceOpen(kIOHIDOptionsTypeNone) -> \(rc(openRC))")
    if !noAccessCheck { print("IOHIDCheckAccess(ListenEvent) after open: \(listenEventAccess())") }
    var perSecond: [Int] = []
    if openRC == kIOReturnSuccess {
        var last = 0
        let whole = Int(secs.rounded(.down))
        for _ in 0..<whole { Thread.sleep(forTimeInterval: 1); let c = rec.snapshot().0; perSecond.append(c - last); last = c }
        let rest = secs - Double(whole)
        if rest > 0 { Thread.sleep(forTimeInterval: rest) }
        print("close -> \(rc(reader.stop()))")
    }
    let wall = Date().timeIntervalSince(wall0), cpu = cpuSeconds() - cpu0
    let (count, lengths, raws) = rec.snapshot()
    print("RESULT usage=\(u) reports=\(count) in \(f4(wall)) s = \(f1(Double(count) / wall))/s lengths=\(lengths) perSecond=\(perSecond)")
    print(String(format: "CPU: %.3f s over %.2f s wall = %.2f%% of one core", cpu, wall, 100 * cpu / wall))
    print("delivery: \(rec.tight())/\(max(0, count - 1)) callbacks arrived <200 µs after the previous one (≈ 7/8 means 8-report batches, ≈ 0 means one report per wakeup)")
    printState("after-stream")
    if !quiet { analyse(raws, usage: u, dump: dump) }
    if let csvPath, !raws.isEmpty {
        var s = "t_s,x,y,z\n"
        let t0 = raws.first!.ts
        for r in raws where r.bytes.count == SPU.reportLength {
            r.bytes.withUnsafeBufferPointer { b in
                let p = b.baseAddress!
                s += String(format: "%.6f,%.5f,%.5f,%.5f\n", Double(r.ts - t0) * machTickNs / 1e9, decodeQ16(p, 6), decodeQ16(p, 10), decodeQ16(p, 14))
            }
        }
        do { try s.write(toFile: csvPath, atomically: true, encoding: .utf8); print("csv -> \(csvPath)") } catch { print("csv write failed: \(error)") }
    }
    if restore {
        print("restore usage=\(u): \(sleepSensor(usage: u))")
        printState("after-restore")
    }

case "sweep":
    let u = parseUsage(args.first)
    guard args.count > 2, let each = Double(args[1]) else { fail("sweep <usage> <secsEach> <us> [us...]") }
    let intervals = args.dropFirst(2).compactMap { Int32($0) }
    armHardTimeout(Double(intervals.count) * (each + 0.5) + 10)
    restoreOnTimeout = u
    printState("before")
    print("initial wake: \(wake(usage: u, intervalUS: intervals[0]))")
    let q = DispatchQueue(label: "spu.reader", qos: .userInteractive)
    let rec = Recorder(maxStore: 40000)
    let reader = SPUReader(usage: u, queue: q)
    reader.onReport = { p, n, ts in rec.add(p, n, ts) }
    let openRC = reader.start()
    print("IOHIDDeviceOpen -> \(rc(openRC))")
    if openRC == kIOReturnSuccess {
        for us in intervals {
            let w = wake(usage: u, intervalUS: us)
            Thread.sleep(forTimeInterval: 0.3)           // settle
            rec.reset()
            let t0 = Date()
            Thread.sleep(forTimeInterval: each)
            let dt = Date().timeIntervalSince(t0)
            let (c, _, raws) = rec.snapshot()
            var d: [Double] = []
            if raws.count > 1 { for i in 1..<raws.count { d.append(Double(raws[i].ts &- raws[i - 1].ts) * machTickNs / 1000) } }
            let state = readDriverState(usage: u).map { "\($0)" } ?? "?"
            print(String(format: "SWEEP interval=%6d us  writes ok=%@  reports=%5d in %.3f s = %7.1f/s  kernel-dt p50=%.1f µs p1=%.1f p99=%.1f  | %@",
                         us, w.allOK ? "yes" : "NO(\(w))", c, dt, Double(c) / dt, percentile(d, 50), percentile(d, 1), percentile(d, 99), state))
        }
        print("close -> \(rc(reader.stop()))")
    }
    print("restore: \(sleepSensor(usage: u))")
    printState("after-restore")

default:
    fail("unknown command \(cmd)")
}
print("=== spuprobe done")
exit(0)
