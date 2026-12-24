// slapper-hwcheck — accelerometer diagnostics for Slapper, built on SlapHardware.
//
//   slapper-hwcheck status                       accel driver state, measured rate, is anything else streaming
//   slapper-hwcheck stream <seconds> [--interval US] [--sentinel]
//                                                run AccelerometerService; print state changes and, every
//                                                second, rate / mean |a| / seq gaps; then stop()
//       test options: --set-interval US   setInterval(US) at half time
//                     --simulate-silence S  drop all reports for S s from t=2 s (watchdog path)
//                     --fake-wake           post NSWorkspace.didWakeNotification at t=1.5 s
//                     --stop-on-queue       call stop() from the service queue
//   slapper-hwcheck stop                         emergency off switch: 0/0/0 on the accel driver
//   slapper-hwcheck sentinel-test                SIGKILL a streaming child; its sentinel must stop the sensor
//   slapper-hwcheck restore-test                 two clients: X streams, S starts (restore = X's rate), X stops;
//                                                S's stop() and S's sentinel must then leave the sensor off
//   slapper-hwcheck hid-idle                     seconds since the last keyboard/trackpad input, 5 times
//   slapper-hwcheck cycle <n>                    start/stop stress (on-queue, concurrent and deinit stops)
//   slapper-hwcheck selftest                     offline checks (report decoding, interval mapping)
//   slapper-hwcheck lid [seconds] [--hz N]       READ-ONLY lid angle (las): presence, one reading, then every
//                                                distinct value, refresh rate and GetReport latency (LidCommand.swift)
//   slapper-hwcheck usb [seconds]                attached USB devices, then attach/detach events (USBCommand.swift)
//   slapper-hwcheck power [seconds]              power source, clamshell and sleep/wake messages (PowerCommand.swift)
//
// Writes only ReportInterval / SensorPropertyReportingState / SensorPropertyPowerState on the accel
// AppleSPUHIDDriver (0xFF00/3), through SlapHardware's guarded writer; lid, usb and power only read.
// Every command has a hard timeout.
import AppKit
import Foundation
import SlapCore
@_spi(Testing) import SlapHardware

SensorSentinel.runIfRequested()          // must stay first: the sentinel is this executable too
setvbuf(stdout, nil, _IOLBF, 0)

var args = Array(CommandLine.arguments.dropFirst())
func die(_ s: String, _ code: Int32 = 64) -> Never { fputs("slapper-hwcheck: \(s)\n", stderr); exit(code) }
func opt(_ n: String) -> String? {
    guard let i = args.firstIndex(of: n), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func flag(_ n: String) -> Bool { guard let i = args.firstIndex(of: n) else { return false }; args.remove(at: i); return true }
func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }

func describe(_ s: AccelState) -> String {
    switch s {
    case .stopped: return "stopped"
    case .starting: return "starting"
    case .streaming(let r): return String(format: "streaming(%.1f Hz)", r)
    case .stalled: return "stalled"
    case .failed(let m): return "failed(\(m))"
    }
}

let sentinelLogPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/Slapper/sentinel.log").path

func lastSentinelLogLine() -> String? {
    guard let s = try? String(contentsOfFile: sentinelLogPath, encoding: .utf8) else { return nil }
    return s.split(separator: "\n").last.map(String.init)
}

// Kept global so ARC never releases them while dispatchMain() runs.
var keepAlive: [AnyObject] = []

// MARK: - status

func cmdStatus() -> Never {
    guard let st = AccelDriver.readState() else {
        print("accel driver (AppleSPUHIDDriver 0xFF00/3): NOT FOUND")
        exit(1)
    }
    print("accel \(st)")
    print("  (ioreg ReportInterval never reflects writes; the _num_events delta is the liveness signal)")
    let rate = AccelDriver.measuredStreamingRate()
    let near = AccelDriver.nearestStandardInterval(rateHz: rate)
    print(String(format: "streaming now: %.1f events/s", rate) + (near > 0 ? " (≈ ReportInterval \(near) µs)" : ""))
    print("something else streaming: " + (rate >= 5 ? "YES (another client, or an orphaned wake, keeps the accel awake)" : "no (sensor off)"))
    print("hid idle: " + (HIDActivity.secondsSinceLastInput().map { String(format: "%.3f s", $0) } ?? "unreadable"))
    print("sentinel log: " + (lastSentinelLogLine() ?? "(none)"))
    exit(0)
}

// MARK: - stream

final class StreamAcc {               // touched only on the service queue
    var n = 0, sum = 0.0, minM = Double.infinity, maxM = 0.0
    var winN = 0, winSum = 0.0
}

func cmdStream() -> Never {
    let intervalArg = opt("--interval")
    let interval = intervalArg.map { Int32($0) ?? -1 } ?? 1250
    guard interval > 0 else { die("bad --interval \(intervalArg ?? "")") }
    let withSentinel = flag("--sentinel")
    let setIntervalArg = opt("--set-interval").map { Int32($0) ?? -1 }
    let silence = opt("--simulate-silence").flatMap(Double.init)
    let fakeWake = flag("--fake-wake")
    let stopOnQueue = flag("--stop-on-queue")
    guard let first = args.first, let secs = Double(first), secs > 0 else {
        die("usage: slapper-hwcheck stream <seconds> [--interval US] [--sentinel] [--set-interval US] [--simulate-silence S] [--fake-wake] [--stop-on-queue]")
    }
    let duration = min(secs, 600)
    let t0 = MonotonicClock.now()
    func stamp() -> String { String(format: "%7.3fs", MonotonicClock.now() - t0) }
    HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }
    print("stream \(duration) s, interval \(interval) µs, sentinel \(withSentinel ? "on" : "off") (pid \(getpid()))")

    let svc = AccelerometerService(intervalUS: interval)
    let acc = StreamAcc()
    svc.onSample = { s in
        let m = (s.x * s.x + s.y * s.y + s.z * s.z).squareRoot()
        acc.n += 1; acc.sum += m; acc.minM = min(acc.minM, m); acc.maxM = max(acc.maxM, m)
        acc.winN += 1; acc.winSum += m
    }
    svc.onStateChange = { st in print("\(stamp()) state -> \(describe(st))") }
    if withSentinel {
        // As in the app: a sentinel must be live (with the measured restore value) before every wake write.
        svc.onBeforeWake = { r in
            let ok = SensorSentinel.ensure(restoreIntervalUS: r)
            print("\(stamp()) sentinel ensure(restoreIntervalUS: \(r)) -> \(ok)")
            print("sentinel restore \(r)")
            print("sentinel pid \(SensorSentinel.pid.map { String($0) } ?? "none")")
            return ok
        }
    }
    svc.start()

    let ticker = DispatchSource.makeTimerSource(queue: .main)
    ticker.schedule(deadline: .now() + 1, repeating: 1)
    ticker.setEventHandler {
        let (wn, wsum) = svc.queue.sync { () -> (Int, Double) in
            defer { acc.winN = 0; acc.winSum = 0 }
            return (acc.winN, acc.winSum)
        }
        let st = svc.stats
        let rate = st.rateHz > 0 || wn == 0 ? String(format: "%6.1f", st.rateHz) : "     -"   // before the first watchdog tick
        print(String(format: "%@ rate %@ Hz  samples %4d  mean|a| %.4f g  seqGaps %d  drops %d  temp %@  hidIdle %@",
                     stamp(), rate, wn, wn > 0 ? wsum / Double(wn) : 0, st.seqGaps, st.drops,
                     st.temperatureC.map { String(format: "%.1f°C", $0) } ?? "-",
                     HIDActivity.secondsSinceLastInput().map { String(format: "%.2fs", $0) } ?? "n/a"))
    }
    ticker.resume()
    keepAlive.append(ticker)

    if let us = setIntervalArg {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration / 2) {
            print("\(stamp()) setInterval(\(us))")
            svc.setInterval(us)
        }
    }
    if let s = silence {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            print(String(format: "%@ simulateDeviceSilence(%.1f s)", stamp(), s))
            svc.simulateDeviceSilence(seconds: s)
        }
    }
    if fakeWake {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            print("\(stamp()) posting NSWorkspace.didWakeNotification")
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
    }

    func finish(_ why: String, _ code: Int32) -> Never {
        ticker.cancel()
        print("\(stamp()) stopping (\(why))\(stopOnQueue ? " on the service queue" : "")")
        let ts = MonotonicClock.now()
        if stopOnQueue { svc.queue.sync { svc.stop() } } else { svc.stop() }
        print(String(format: "%@ stop() returned after %.0f ms, state=%@", stamp(), (MonotonicClock.now() - ts) * 1000,
                     describe(svc.state)))
        if withSentinel { SensorSentinel.dismiss() }
        let st = svc.stats
        let (n, sum, mn, mx) = svc.queue.sync { (acc.n, acc.sum, acc.minM, acc.maxM) }
        print(String(format: "summary: samples=%d reports=%d mean|a|=%.4f g (min %.4f, max %.4f) seqGaps=%d missing=%d drops=%d badLength=%d badResults=%d rewakes=%d reopens=%d",
                     n, st.reports, n > 0 ? sum / Double(n) : 0, n > 0 ? mn : 0, mx, st.seqGaps, st.missingSamples,
                     st.drops, st.badLength, st.badResults, st.rewakes, st.reopens))
        let restore = svc.restoreIntervalUS
        print(String(format: "pre-existing rate %.1f events/s -> restored ReportInterval=%d", st.preexistingRateHz, restore))
        let after = AccelDriver.measuredStreamingRate()
        print(String(format: "streaming after stop: %.1f events/s (expected %@)", after,
                     restore == 0 ? "0" : String(format: "≈%.0f, the pre-existing rate", SPU.nominalRate(intervalUS: restore))))
        exit(code)
    }

    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { finish("signal \(sig)", 130) }
        s.resume()
        keepAlive.append(s)
    }
    // Hard timeout independent of the service queue and the main queue.
    DispatchQueue.global().asyncAfter(deadline: .now() + duration + 10) {
        let restore = AccelDriver.nearestStandardInterval(rateHz: svc.stats.preexistingRateHz)
        print("HARD TIMEOUT: restore ReportInterval=\(restore): \(AccelDriver.restore(intervalUS: restore))")
        exit(4)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { finish("done", 0) }
    dispatchMain()
}

// MARK: - stop

func cmdStop() -> Never {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.biomotion.slapper")
    if !apps.isEmpty {
        print("note: Slapper is running (pid \(apps.map { String($0.processIdentifier) }.joined(separator: ", "))). While it is "
              + "enabled its watchdog re-wakes the sensor about 3 s after this; turn it off in the menu or quit it first.")
    }
    let before = AccelDriver.measuredStreamingRate()
    print(String(format: "before: %.1f events/s", before))
    let r = AccelDriver.turnOff()
    print("turnOff: \(r)")
    pause(0.1)
    let after = AccelDriver.measuredStreamingRate()
    print(String(format: "after: %.1f events/s (expect 0)", after))
    exit(r.allOK && after < 5 ? 0 : 1)
}

// MARK: - sentinel-test

final class LineCollector {
    private let lock = NSLock()
    private var partial = ""
    private(set) var sentinelPid: pid_t?
    private(set) var sentinelRestore: Int32?
    func append(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        partial += String(decoding: d, as: UTF8.self)
        while let r = partial.range(of: "\n") {
            let line = String(partial[..<r.lowerBound])
            partial.removeSubrange(..<r.upperBound)
            print("  child| \(line)")
            if line.hasPrefix("sentinel pid "), let p = pid_t(line.dropFirst("sentinel pid ".count)) { sentinelPid = p }
            if line.hasPrefix("sentinel restore "), let r = Int32(line.dropFirst("sentinel restore ".count)) { sentinelRestore = r }
        }
    }
    var pid: pid_t? { lock.lock(); defer { lock.unlock() }; return sentinelPid }
    var restore: Int32? { lock.lock(); defer { lock.unlock() }; return sentinelRestore }
}

/// Starts `<own exe> stream <secs> --sentinel` with its output collected (and echoed as "child| ...").
func startStreamChild(seconds: Int) -> (Process, LineCollector) {
    guard let exe = Bundle.main.executableURL else { die("cannot resolve own executable") }
    let child = Process()
    child.executableURL = exe
    child.arguments = ["stream", String(seconds), "--sentinel"]
    let out = Pipe()
    child.standardOutput = out
    child.standardError = out
    let lines = LineCollector()
    out.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { h.readabilityHandler = nil } else { lines.append(d) }
    }
    do { try child.run() } catch { die("cannot start child: \(error)", 2) }
    return (child, lines)
}

/// Polls until `cond` holds or `timeout` s pass.
func waitFor(_ timeout: Double, _ cond: () -> Bool) -> Bool {
    let t = MonotonicClock.now()
    while MonotonicClock.now() - t < timeout {
        if cond() { return true }
        pause(0.02)
    }
    return cond()
}

func cmdSentinelTest() -> Never {
    let t0 = MonotonicClock.now()
    func el() -> Double { MonotonicClock.now() - t0 }
    DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
        print("HARD TIMEOUT -> FAIL; turnOff: \(AccelDriver.turnOff())")
        exit(4)
    }
    let pre = AccelDriver.measuredStreamingRate()
    guard pre < 5 else {
        print(String(format: "FAIL: the accel is already streaming (%.1f events/s); the test needs it off", pre))
        exit(2)
    }
    let (child, lines) = startStreamChild(seconds: 30)
    print(String(format: "%.2fs child pid %d started: stream 30 --sentinel", el(), child.processIdentifier))

    let childStart = el()
    while el() < childStart + 2.55 { pause(0.05) }       // + 0.4 s rate window -> SIGKILL 3 s after spawn
    let rateBefore = AccelDriver.measuredStreamingRate(window: 0.4)
    let sentinelPid = lines.pid
    let nKill = AccelDriver.numEvents() ?? -1
    kill(child.processIdentifier, SIGKILL)
    let tKill = MonotonicClock.now()

    // Poll right away. Stopped = _num_events unchanged for 300 ms (≥ 15 events at 50 Hz, ≥ 240 at
    // 800 Hz); the stop time reported is when the last increase was observed (an upper bound).
    var last = nKill
    var lastChange = tKill
    var stoppedAfter: Double?
    while MonotonicClock.now() - tKill < 3.3 {
        pause(0.005)
        let n = AccelDriver.numEvents() ?? -1
        let now = MonotonicClock.now()
        if n != last { last = n; lastChange = now }
        if now - lastChange >= 0.3 { stoppedAfter = lastChange - tKill; break }
    }
    print(String(format: "%.2fs SIGKILLed child at %.2fs (rate before kill %.1f events/s, _num_events %d, sentinel pid %@)",
                 el(), tKill - t0, rateBefore, nKill, sentinelPid.map { String($0) } ?? "unknown"))
    child.waitUntilExit()
    print(String(format: "%.2fs child exited: %@ %d", el(),
                 child.terminationReason == .uncaughtSignal ? "signal" : "status", child.terminationStatus))
    let rateAfter = AccelDriver.measuredStreamingRate(window: 1.0)
    let nFinal = AccelDriver.numEvents() ?? -1

    var sentinelExited: Bool?
    if let sp = sentinelPid {
        let tw = MonotonicClock.now()
        sentinelExited = false
        while MonotonicClock.now() - tw < 2 {
            if kill(sp, 0) != 0 && errno == ESRCH { sentinelExited = true; break }
            pause(0.05)
        }
    }
    print(String(format: "_num_events: at kill %d, last increase seen %@ after kill, final %d (%d events after kill ≈ %.0f ms at %.0f/s); rate after (1 s) %.1f events/s",
                 nKill, stoppedAfter.map { String(format: "%.0f ms", $0 * 1000) } ?? "never (within 3 s)", nFinal,
                 nFinal - nKill, rateBefore > 0 ? Double(nFinal - nKill) / rateBefore * 1000 : 0, rateBefore, rateAfter))
    print("sentinel process exited: \(sentinelExited.map { $0 ? "yes" : "NO" } ?? "unknown pid")")
    print("sentinel log: \(lastSentinelLogLine() ?? "(none)")")

    let pass = rateBefore >= 5 && (stoppedAfter.map { $0 <= 3 } ?? false) && rateAfter < 5 && sentinelExited == true
    if pass {
        let when = nFinal == nKill ? "before the next 10 ms batch (no event after SIGKILL)"
            : String(format: "≤ %.0f ms after SIGKILL", stoppedAfter! * 1000)
        print("PASS: sentinel stopped the accelerometer \(when)")
        exit(0)
    }
    print("FAIL (rateBefore>=5: \(rateBefore >= 5), stopped<=3s: \(stoppedAfter.map { $0 <= 3 } ?? false), rateAfter<5: \(rateAfter < 5), sentinel exited: \(sentinelExited == true))")
    print("emergency turnOff: \(AccelDriver.turnOff())")
    exit(1)
}

// MARK: - restore-test

/// Regression for "a stale nonzero restore value re-wakes a sensor nobody wants": client X streams, S starts
/// (and measures X: restore 1250), X stops (writes 0/0/0) inside S's watchdog window, then S ends. Part A
/// ends S with stop(); part B SIGKILLs S (a child `stream --sentinel`) so its sentinel restores. Either way
/// the sensor must stay off, instead of being woken again at X's old rate with no owner.
func cmdRestoreTest() -> Never {
    let t0 = MonotonicClock.now()
    func stamp() -> String { String(format: "%7.3fs", MonotonicClock.now() - t0) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 40) {
        print("HARD TIMEOUT -> FAIL; turnOff: \(AccelDriver.turnOff())")
        exit(4)
    }
    let pre = AccelDriver.measuredStreamingRate()
    guard pre < 5 else {
        print(String(format: "FAIL: the accel is already streaming (%.1f events/s); the test needs it off", pre))
        exit(2)
    }
    func streaming(_ s: AccelerometerService) -> Bool { if case .streaming = s.state { return true }; return false }
    func fail(_ why: String) -> Never {
        print("FAIL: \(why); emergency turnOff: \(AccelDriver.turnOff())")
        exit(1)
    }
    DispatchQueue.global().async {
        HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }
        // Part A: S stops through stop().
        print("\(stamp()) A: client X starts (finds the sensor off: restore 0)")
        let x = AccelerometerService()
        x.start()
        guard waitFor(3, { streaming(x) }) else { fail("X did not stream") }
        print("\(stamp()) A: client S starts while X streams")
        let s = AccelerometerService()
        s.start()
        guard waitFor(3, { streaming(s) }) else { fail("S did not stream") }
        print("\(stamp()) A: S restore target = \(s.restoreIntervalUS)")
        guard s.restoreIntervalUS == 1250 else { fail("S should have measured X (restore 1250)") }
        print("\(stamp()) A: X stops (writes 0/0/0)")
        x.stop()
        pause(0.5)                                   // well inside S's 3 s watchdog window
        print("\(stamp()) A: S stops")
        s.stop()
        let rateA = AccelDriver.measuredStreamingRate(window: 1.0)
        print(String(format: "%@ A: after both stopped: %.1f events/s (expect 0), S restore target now %d", stamp(), rateA, s.restoreIntervalUS))
        guard rateA < 5 else { fail("part A: S re-woke the sensor after X turned it off") }
        print("\(stamp()) A: PASS")

        // Part B: S is a child with a sentinel and gets SIGKILLed.
        HardwareLog.handler = nil
        print("\(stamp()) B: client X starts")
        let x2 = AccelerometerService()
        x2.start()
        guard waitFor(3, { streaming(x2) }) else { fail("X did not stream") }
        let (child, lines) = startStreamChild(seconds: 30)
        print("\(stamp()) B: child S pid \(child.processIdentifier) started (stream 30 --sentinel)")
        guard waitFor(5, { lines.pid != nil && lines.restore != nil }) else {
            kill(child.processIdentifier, SIGKILL)
            fail("child did not report its sentinel")
        }
        print("\(stamp()) B: child sentinel pid \(lines.pid!) restore \(lines.restore!)")
        guard lines.restore == 1250 else { kill(child.processIdentifier, SIGKILL); fail("child should have measured X (restore 1250)") }
        pause(1.0)                                   // child streams
        print("\(stamp()) B: X stops (writes 0/0/0)")
        x2.stop()
        pause(0.5)
        print("\(stamp()) B: SIGKILL child")
        kill(child.processIdentifier, SIGKILL)
        child.waitUntilExit()
        let sp = lines.pid!
        let gone = waitFor(3) { kill(sp, 0) != 0 && errno == ESRCH }
        let rateB = AccelDriver.measuredStreamingRate(window: 1.0)
        print(String(format: "%@ B: sentinel exited: %@; after: %.1f events/s (expect 0)", stamp(), gone ? "yes" : "NO", rateB))
        print("\(stamp()) B: sentinel log: \(lastSentinelLogLine() ?? "(none)")")
        guard gone else { fail("part B: sentinel did not exit") }
        guard rateB < 5 else { fail("part B: the sentinel re-woke the sensor after X turned it off") }
        print("\(stamp()) B: PASS")
        print("PASS: neither stop() nor the sentinel re-woke a sensor its pre-existing client had turned off")
        exit(0)
    }
    dispatchMain()
}

// MARK: - hid-idle

func cmdHIDIdle() -> Never {
    let t = MonotonicClock.now()
    for _ in 0..<1000 { _ = HIDActivity.secondsSinceLastInput() }
    let cost = (MonotonicClock.now() - t) / 1000 * 1e6
    for i in 1...5 {
        print(String(format: "%d: secondsSinceLastInput = %@", i,
                     HIDActivity.secondsSinceLastInput().map { String(format: "%.3f s", $0) } ?? "nil"))
        if i < 5 { pause(1) }
    }
    print(String(format: "cost: %.1f µs per call (mean of 1000)", cost))
    exit(0)
}

// MARK: - cycle (start/stop stress)

func cmdCycle() -> Never {
    let n = min(max(args.first.flatMap(Int.init) ?? 6, 1), 20)
    let t0 = MonotonicClock.now()
    func stamp() -> String { String(format: "%7.3fs", MonotonicClock.now() - t0) }
    HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }
    DispatchQueue.global().asyncAfter(deadline: .now() + Double(n) * 4 + 15) {
        print("HARD TIMEOUT -> FAIL; turnOff: \(AccelDriver.turnOff())")
        exit(4)
    }
    // The driver runs on a background thread so the main queue stays free for onStateChange.
    DispatchQueue.global().async {
        var failures = 0
        let svc = AccelerometerService()
        svc.onStateChange = { st in print("\(stamp()) main: state -> \(describe(st))") }
        // 0 / 0.2 s: stop while start() still measures (nothing written); 0.45 s: right after the wake write.
        let holds = [0.0, 0.2, 0.45, 0.7, 1.3]
        for i in 0..<n {
            let hold = holds[i % holds.count]
            let mode = ["main-thread", "on-queue", "3 concurrent"][i % 3]
            print(String(format: "%@ cycle %d: start, hold %.1f s, stop (%@)", stamp(), i + 1, hold, mode))
            svc.start()
            if hold > 0 { pause(hold) }
            switch i % 3 {
            case 0: svc.stop()
            case 1: svc.queue.sync { svc.stop() }
            default:
                let g = DispatchGroup()
                for _ in 0..<2 { DispatchQueue.global().async(group: g) { svc.stop() } }
                svc.stop()
                g.wait()
            }
            let st = svc.stats
            print(String(format: "%@ cycle %d: state=%@ samples=%d seqGaps=%d", stamp(), i + 1, describe(svc.state), st.samples, st.seqGaps))
            if svc.state != .stopped { failures += 1; print("FAIL: state after stop is \(describe(svc.state))") }
        }
        svc.stop()                                    // idempotent extra stop
        // deinit while running must also restore.
        do {
            let temp = AccelerometerService()
            temp.start()
            withExtendedLifetime(temp) {
                pause(1.0)
                print("\(stamp()) releasing a running service (deinit path), state=\(describe(temp.state))")
            }
        }
        pause(0.2)
        let rate = AccelDriver.measuredStreamingRate()
        print(String(format: "%@ accel after all cycles: %.1f events/s", stamp(), rate))
        if rate >= 5 { failures += 1; print("FAIL: sensor still streaming; turnOff: \(AccelDriver.turnOff())") }
        print(failures == 0 ? "PASS: \(n) cycles + deinit, sensor off" : "FAIL: \(failures) problem(s)")
        DispatchQueue.main.async { exit(failures == 0 ? 0 : 1) }
    }
    dispatchMain()
}

// MARK: - selftest (no hardware writes)

func cmdSelftest() -> Never {
    var failures = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        print("\(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : ": \(detail)")")
        if !ok { failures += 1 }
    }
    // A real report from the probe log: seq 0x3231, x=+0.0743 y=+0.0042 z=-1.0068 g, 36.6 °C.
    let bytes: [UInt8] = [0x31, 0x32, 0, 0, 0, 0, 0x03, 0x13, 0, 0, 0x13, 0x01, 0, 0,
                          0x43, 0xfe, 0xfe, 0xff, 0x00, 0x9d, 0x24, 0x00]
    let ts: UInt64 = 24_000_000
    let r = bytes.withUnsafeBufferPointer { SPUReport.decode($0.baseAddress!, length: $0.count, timestamp: ts) }
    check("decode 22 bytes", r != nil)
    if let r {
        check("seq", r.seq == 0x3231, "\(r.seq)")
        check("x/y/z Q16", abs(r.x - 0.0743) < 1e-4 && abs(r.y - 0.0042) < 1e-4 && abs(r.z + 1.0068) < 1e-4,
              String(format: "%.4f %.4f %.4f", r.x, r.y, r.z))
        check("temperature", abs(r.temperatureC - 36.61) < 0.01, String(format: "%.2f", r.temperatureC))
        check("|a|", abs(r.magnitude - 1.0096) < 1e-3, String(format: "%.4f", r.magnitude))
        check("t from kernel ticks", abs(r.t - MonotonicClock.seconds(fromTicks: ts)) < 1e-12, String(format: "%.6f", r.t))
    }
    let short = bytes.withUnsafeBufferPointer { SPUReport.decode($0.baseAddress!, length: 21, timestamp: ts) }
    check("reject length 21", short == nil)
    let mapping: [(Double, Int32)] = [(0, 0), (3, 0), (4.9, 0), (50.3, 20000), (100.6, 10000), (201, 5000),
                                      (401.5, 2500), (803.6, 1250), (812, 1250), (600, 1250), (550, 2500), (75, 10000)]
    for (rate, want) in mapping {
        let got = AccelDriver.nearestStandardInterval(rateHz: rate)
        check("nearestStandardInterval(\(rate))", got == want, "\(got)")
    }
    for (us, want) in [(Int32(1250), 1), (2500, 2), (5000, 4), (10000, 8), (20000, 16), (1000, 1)] {
        check("seqStep(\(us))", SPU.seqStep(intervalUS: us) == want, "\(SPU.seqStep(intervalUS: us))")
    }
    check("nominalRate(1000) clamps to 800", SPU.nominalRate(intervalUS: 1000) == 800)
    check("describeIOReturn", describeIOReturn(0) == "0x00000000 (kIOReturnSuccess)", describeIOReturn(0))
    print(failures == 0 ? "selftest: all passed" : "selftest: \(failures) failed")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - dispatch

let usage = "usage: slapper-hwcheck status | stream <seconds> [--interval US] [--sentinel] | stop | sentinel-test | restore-test | hid-idle | cycle <n> | selftest | lid [seconds] [--hz N] | usb [seconds] | power [seconds]"
guard let cmd = args.first else { die(usage) }
args.removeFirst()
switch cmd {
case "status": cmdStatus()
case "stream": cmdStream()
case "stop": cmdStop()
case "sentinel-test": cmdSentinelTest()
case "restore-test": cmdRestoreTest()
case "hid-idle": cmdHIDIdle()
case "cycle": cmdCycle()
case "selftest": cmdSelftest()
case "lid": cmdLid()
case "usb": cmdUSB()
case "power": cmdPower()
default: die(usage)
}
