// las_probe.swift - read-only probe of the MacBook lid angle sensor ("las").
//
// Build:  swiftc -O -swift-version 5 -parse-as-library LASCommon.swift las_probe.swift -o las_probe
// Usage:  ./las_probe read                 step 1: open + GetReport variants (Feature/Input x ID 1/7, sweep 0..8)
//         ./las_probe poll [sec] [hz]      step 2: poll Feature-1 at hz (default 10 s @ 100 Hz) + input-report callback
//         ./las_probe match                step 3: IOHIDManager matching with Primary* vs literal "UsagePage"/"Usage"
//         ./las_probe all                  read + match + poll(10 s)
//         (poll writes logs/poll_<epoch>.csv next to the binary, or into $LAS_LOGDIR)
// Every mode exits on its own (hard watchdog <= 60 s). Writes NO IORegistry properties.

import Foundation
import IOKit
import IOKit.hid

@main
enum LASProbe {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = CommandLine.arguments
        let mode = args.count > 1 ? args[1] : "all"
        installWatchdog(seconds: 58, code: 3, "(las_probe \(mode))")
        print("== las_probe mode=\(mode) pid=\(getpid()) date=\(Date()) ==")
        print("IOHIDCheckAccess(ListenEvent) at process start: \(listenAccessString())")
        print("las \(lasDriverSnapshot())")
        switch mode {
        case "read": readProbe()
        case "poll":
            let sec = args.count > 2 ? Double(args[2]) ?? 10 : 10
            let hz = args.count > 3 ? Double(args[3]) ?? 100 : 100
            pollProbe(seconds: min(sec, 25), hz: hz)
        case "match": matchProbe()
        case "all": readProbe(); matchProbe(); pollProbe(seconds: 10, hz: 100)
        default: print("unknown mode \(mode)"); exit(2)
        }
        print("las \(lasDriverSnapshot())")
        print("IOHIDCheckAccess(ListenEvent) at end: \(listenAccessString())")
        print("== done ==")
        exit(0)
    }

    // MARK: step 1

    static func tryVariants(_ l: LASDevice, label: String, fill: UInt8 = 0) {
        let variants: [(IOHIDReportType, Int)] = [(kIOHIDReportTypeFeature, 1), (kIOHIDReportTypeInput, 1),
                                                  (kIOHIDReportTypeFeature, 7), (kIOHIDReportTypeInput, 7)]
        for (t, id) in variants {
            for attempt in 1...3 {
                let r = l.get(t, id, size: 8, fill: fill)
                var dec = ""
                if r.ret == kIOReturnSuccess {
                    if id == 1, let a = LASReport.angle1(r.bytes, r.len) { dec = " angle1=\(a) deg" }
                    if id == 7, let a = LASReport.angle7(r.bytes, r.len) { dec = " angle7=\(String(format: "%.2f", a)) deg" }
                }
                print(String(format: "  [%@] %@ ID %d try %d: ret=%@ len=%d buf=[%@] t=%.1f us%@",
                             label, reportTypeName(t), id, attempt, rstr(r.ret), r.len,
                             hexBytes(r.bytes), r.ns / 1000, dec))
            }
        }
    }

    static func readProbe() {
        print("\n--- STEP 1a: IOHIDDeviceCreate on the las service ---")
        let svc = findLASService()
        guard svc != 0 else { print("las service NOT found"); return }
        defer { IOObjectRelease(svc) }
        print(String(format: "las service entryID=0x%llx Product=%@ PrimaryUsagePage=0x%X PrimaryUsage=0x%X MaxFeatureReportSize=%@ MaxInputReportSize=%@",
                     regEntryID(svc), (regProp(svc, "Product") as? String) ?? "?",
                     regInt(svc, kIOHIDPrimaryUsagePageKey) ?? -1, regInt(svc, kIOHIDPrimaryUsageKey) ?? -1,
                     "\(regInt(svc, "MaxFeatureReportSize") ?? -1)", "\(regInt(svc, "MaxInputReportSize") ?? -1)"))
        guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else { print("IOHIDDeviceCreate -> NULL"); return }
        print("IOHIDDeviceCreate -> OK")
        let l = LASDevice(device: dev)

        print("ListenEvent access before open: \(listenAccessString())")
        print("GetReport WITHOUT IOHIDDeviceOpen:")
        tryVariants(l, label: "unopened")

        let ro = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        print("IOHIDDeviceOpen(kIOHIDOptionsTypeNone) -> \(rstr(ro))")
        print("ListenEvent access after open: \(listenAccessString())")
        print("GetReport AFTER open (buffer pre-filled 0x00):")
        tryVariants(l, label: "open")
        print("GetReport AFTER open (buffer pre-filled 0xEE, shows which bytes the driver wrote):")
        tryVariants(l, label: "open/EE", fill: 0xEE)

        print("Sweep report IDs 0..8, Feature and Input, 8-byte buffer (0xEE fill):")
        for t in [kIOHIDReportTypeFeature, kIOHIDReportTypeInput] {
            for id in 0...8 {
                let r = l.get(t, id, size: 8, fill: 0xEE)
                print(String(format: "  %@ ID %d: ret=%@ len=%d buf=[%@]", reportTypeName(t), id, rstr(r.ret), r.len, hexBytes(r.bytes)))
            }
        }
        print("Buffer-size sensitivity, Feature ID 1:")
        for size in [1, 2, 3, 4, 8, 16, 64] {
            let r = l.get(kIOHIDReportTypeFeature, 1, size: size, fill: 0xEE)
            print(String(format: "  size %2d: ret=%@ len=%d buf=[%@]", size, rstr(r.ret), r.len, hexBytes(r.bytes)))
        }
        let rc = IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        print("IOHIDDeviceClose -> \(rstr(rc))")

        print("\n--- STEP 1b: IOHIDManager {PrimaryUsagePage 0x20, PrimaryUsage 0x8A, VID 0x05AC, PID 0x8104} ---")
        print("ListenEvent access before manager open: \(listenAccessString())")
        let (mgr, lasOpt) = openLASviaManager()
        print("ListenEvent access after manager open: \(listenAccessString())")
        if let l2 = lasOpt {
            tryVariants(l2, label: "manager")
        } else {
            print("manager path: no device answered Feature-1 GetReport")
        }
        let mc = IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        print("IOHIDManagerClose -> \(rstr(mc))")
    }

    // MARK: step 2

    final class CallbackCounter { var count = 0; var first: [String] = []; var lens: [Int: Int] = [:] }

    static func pollProbe(seconds: Double, hz: Double) {
        print("\n--- STEP 2: poll Feature ID 1 at \(hz) Hz for \(seconds) s + input-report callback ---")
        let svc = findLASService(verbose: false)
        guard svc != 0, let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else { print("las not found"); return }
        IOObjectRelease(svc)
        let ro = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        print("IOHIDDeviceOpen -> \(rstr(ro))")

        // Input-report callback (event-driven path). Buffer must outlive the registration.
        let cbBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
        let counter = CallbackCounter()
        let ctx = Unmanaged.passRetained(counter).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, cbBuf, 64, { ctx, result, _, type, id, report, len in
            let c = Unmanaged<CallbackCounter>.fromOpaque(ctx!).takeUnretainedValue()
            c.count += 1; c.lens[len, default: 0] += 1
            if c.first.count < 5 {
                let bytes = (0..<len).map { report[$0] }
                c.first.append(String(format: "result=%@ type=%@ id=%u len=%d [%@]", rstr(result),
                                      reportTypeName(type), id, len, hexBytes(bytes)))
            }
        }, ctx)
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        print("input-report callback registered + scheduled on main run loop")

        let l = LASDevice(device: dev)
        let q = DispatchQueue(label: "las.poll", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        var samples: [(t: Double, a: Int?, ns: Double, ret: IOReturn, a7: Double?, ns7: Double, ret7: IOReturn)] = []
        samples.reserveCapacity(Int(seconds * hz) + 100)
        var lastRaw = ""; var rawChanges = 0
        let t0 = monoNow()
        let cpu0 = cpuSeconds()
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(1e9 / hz)), leeway: .microseconds(500))
        timer.setEventHandler {
            let r = l.get(kIOHIDReportTypeFeature, 1)
            let a = r.ret == kIOReturnSuccess ? LASReport.angle1(r.bytes, r.len) : nil
            let raw = hexBytes(r.bytes, r.len); if raw != lastRaw { rawChanges += 1; lastRaw = raw }
            let r7 = l.get(kIOHIDReportTypeFeature, 7)          // high-resolution (0.01 deg) report
            let a7 = r7.ret == kIOReturnSuccess ? LASReport.angle7(r7.bytes, r7.len) : nil
            samples.append((monoNow() - t0, a, r.ns, r.ret, a7, r7.ns, r7.ret))
        }
        timer.resume()
        CFRunLoopRunInMode(.defaultMode, seconds, false)
        timer.cancel()
        q.sync {}   // drain
        let cpu1 = cpuSeconds()

        let ok = samples.filter { $0.ret == kIOReturnSuccess }
        let fails = samples.count - ok.count
        let lat = ok.map { $0.ns / 1000 }
        let angles = ok.compactMap { $0.a }
        var hist: [Int: Int] = [:]; angles.forEach { hist[$0, default: 0] += 1 }
        var changes = 0; for i in 1..<max(1, angles.count) where angles[i] != angles[i - 1] { changes += 1 }
        let dur = (samples.last?.t ?? 0) - (samples.first?.t ?? 0)
        var failCodes: [String: Int] = [:]; samples.filter { $0.ret != kIOReturnSuccess }.forEach { failCodes[rstr($0.ret), default: 0] += 1 }
        print(String(format: "poll: %d samples in %.2f s (%.1f Hz effective), ok=%d fail=%d %@",
                     samples.count, dur, Double(samples.count) / max(dur, 1e-9), ok.count, fails, failCodes.description))
        print(String(format: "GetReport latency us: mean=%.1f p50=%.1f p90=%.1f p99=%.1f max=%.1f min=%.1f",
                     mean(lat), percentile(lat, 50), percentile(lat, 90), percentile(lat, 99), lat.max() ?? .nan, lat.min() ?? .nan))
        print("angle: distinct=\(hist.count) changes=\(changes) rawByteChanges=\(rawChanges) histogram=\(hist.sorted { $0.key < $1.key })")
        if let f = angles.first, let la = angles.last { print("angle first=\(f) last=\(la) min=\(angles.min()!) max=\(angles.max()!)") }
        let lat7 = samples.filter { $0.ret7 == kIOReturnSuccess }.map { $0.ns7 / 1000 }
        let a7s = samples.compactMap { $0.a7 }
        var changes7 = 0; for i in 1..<max(1, a7s.count) where a7s[i] != a7s[i - 1] { changes7 += 1 }
        print(String(format: "Feature-7 (0.01 deg): ok=%d latency mean=%.1f p99=%.1f us; distinct=%d changes=%d min=%.2f max=%.2f mean=%.3f",
                     lat7.count, mean(lat7), percentile(lat7, 99), Set(a7s).count, changes7, a7s.min() ?? .nan, a7s.max() ?? .nan, mean(a7s)))
        let pairs = samples.compactMap { s -> Double? in (s.a != nil && s.a7 != nil) ? Double(s.a!) - s.a7! : nil }
        print(String(format: "angle1 - angle7 per tick: min=%.2f max=%.2f mean=%.3f (report 1 = truncated/rounded report 7?)",
                     pairs.min() ?? .nan, pairs.max() ?? .nan, mean(pairs)))
        print(String(format: "process CPU during poll phase: %.3f s user+sys over %.2f s wall = %.1f%% of one core (2 GetReports/tick)",
                     cpu1 - cpu0, dur, 100 * (cpu1 - cpu0) / max(dur, 1e-9)))
        print("callbacks during poll phase: \(counter.count) lens=\(counter.lens) first=\(counter.first)")

        // Phase B: callback only, no GetReport traffic.
        let before = counter.count
        print("phase B: callback only (no GetReport) for 10 s ...")
        CFRunLoopRunInMode(.defaultMode, 10, false)
        print("callbacks during callback-only phase: \(counter.count - before)")

        // CSV of poll samples
        let dir = ProcessInfo.processInfo.environment["LAS_LOGDIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let csv = dir.appendingPathComponent("poll_\(Int(Date().timeIntervalSince1970)).csv")
        var s = "t_s,angle1_deg,getreport1_us,ioreturn1,angle7_deg,getreport7_us,ioreturn7\n"
        for x in samples {
            s += String(format: "%.6f,%@,%.1f,%@,%@,%.1f,%@\n", x.t, x.a.map(String.init) ?? "", x.ns / 1000, hexIOReturn(x.ret),
                        x.a7.map { String(format: "%.2f", $0) } ?? "", x.ns7 / 1000, hexIOReturn(x.ret7))
        }
        do { try s.write(to: csv, atomically: true, encoding: .utf8); print("wrote \(csv.path)") } catch { print("csv write failed: \(error)") }

        IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceRegisterInputReportCallback(dev, cbBuf, 64, nil, nil)
        print("IOHIDDeviceClose -> \(rstr(IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))))")
        Unmanaged<CallbackCounter>.fromOpaque(ctx).release()
        cbBuf.deallocate()
    }

    static func cpuSeconds() -> Double {
        var ru = rusage(); getrusage(RUSAGE_SELF, &ru)
        return Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6 + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
    }

    // MARK: step 3

    static func matchProbe() {
        print("\n--- STEP 3: matching dictionaries (IOHIDManager without Open, plus registry count) ---")
        let vp: [String: Any] = [kIOHIDVendorIDKey: 0x05AC, kIOHIDProductIDKey: 0x8104]
        let dicts: [(String, [String: Any])] = [
            ("A Primary* + VID/PID", vp.merging([kIOHIDPrimaryUsagePageKey: 0x20, kIOHIDPrimaryUsageKey: 0x8A]) { $1 }),
            ("B literal UsagePage/Usage + VID/PID (LidAngleSensor)", vp.merging(["UsagePage": 0x20, "Usage": 0x8A]) { $1 }),
            ("C literal UsagePage/Usage only", ["UsagePage": 0x20, "Usage": 0x8A]),
            ("D DeviceUsagePage/DeviceUsage + VID/PID", vp.merging([kIOHIDDeviceUsagePageKey: 0x20, kIOHIDDeviceUsageKey: 0x8A]) { $1 }),
            ("E VID/PID only", vp),
        ]
        for (name, d) in dicts {
            // Registry-level count (what IOHIDManager matches against: IOHIDDevice services).
            let m = IOServiceMatching(kIOHIDDeviceKey) as NSMutableDictionary
            for (k, v) in d { m[k] = v }
            var it: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, m, &it)
            var regNames: [String] = []
            while case let s = IOIteratorNext(it), s != 0 { regNames.append((regProp(s, "Product") as? String) ?? "?"); IOObjectRelease(s) }
            IOObjectRelease(it)

            let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(mgr, d as CFDictionary)
            let set = (IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>) ?? []
            let names = set.map { (IOHIDDeviceGetProperty($0, kIOHIDProductKey as CFString) as? String) ?? "?" }.sorted()
            print("  \(name): registry kr=\(hexKern(kr)) count=\(regNames.count) \(regNames.sorted()) | IOHIDManagerCopyDevices count=\(set.count) \(names)")
        }
    }
}
