// LidCommand.swift — `slapper-hwcheck lid [seconds] [--hz N]`:
// READ-ONLY lid-angle check through LidAngleService — prints presence, one reading, then (if seconds > 0) every
// distinct value with its timestamp, the measured refresh rate and GetReport latency; exits within seconds + 2.
//
//   test options: --set-rate HZ          setPollRate(HZ) at half time
//                 --simulate-failure S   every poll fails for S s from t=1 s (2 s → failed → re-match path)
//                 --stop-on-queue        call stop() from the service queue
//                 --quiet                summary only (no line per distinct value)
// Opens las with kIOHIDOptionsTypeNone and only reads (GetReport, input reports); never writes anything.
import Foundation
import SlapCore
@_spi(Testing) import SlapHardware

private func describeLid(_ s: LidServiceState) -> String {
    switch s {
    case .stopped: return "stopped"
    case .unavailable: return "unavailable"
    case .polling(let hz): return String(format: "polling(%.0f Hz)", hz)
    case .failed(let m): return "failed(\(m))"
    }
}

private func median(_ xs: [Double]) -> Double? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

/// Touched only on the service queue (onReading / onStateChange), read after stop() returned.
private final class LidAcc {
    var readings = 0, fine = 0, coarse = 0
    var firstT = 0.0, lastT = 0.0
    var last: Double?
    var lastChangeT: Double?
    var changeIntervals: [Double] = []
    var minA = Double.infinity, maxA = -Double.infinity
    var afterStop = 0                  // callbacks after stop() returned (must stay 0)
    var states: [String] = []
}

/// Set on main right after stop() returns, read in the callbacks on the service queue.
private final class StopFlag {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

func cmdLid() -> Never {
    let hzArg = opt("--hz")
    let hz = hzArg.map { Double($0) ?? -1 } ?? 30
    guard hz > 0 else { die("bad --hz \(hzArg ?? "")") }
    let setRateArg = opt("--set-rate")
    let setRate = setRateArg.map { Double($0) ?? -1 }
    if let r = setRate, r <= 0 { die("bad --set-rate \(setRateArg ?? "")") }
    let simulate = opt("--simulate-failure").flatMap(Double.init)
    let stopOnQueue = flag("--stop-on-queue")
    let quiet = flag("--quiet")
    let secsArg = args.first ?? "0"
    guard let secs = Double(secsArg), secs >= 0 else {
        die("usage: slapper-hwcheck lid [seconds] [--hz N] [--set-rate HZ] [--simulate-failure S] [--stop-on-queue] [--quiet]")
    }
    let duration = min(secs, 900)
    let t0 = MonotonicClock.now()
    func stamp(_ t: Double = MonotonicClock.now()) -> String { String(format: "%7.3fs", t - t0) }
    // Hard timeout: exit within seconds + 2 whatever happens (the service queue or main may be stuck).
    DispatchQueue.global().asyncAfter(deadline: .now() + duration + 2) {
        print("HARD TIMEOUT after \(duration + 2) s -> exit(4)")
        exit(4)
    }
    HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }

    var ts = MonotonicClock.now()
    let present = LidAngleService.isPresent()
    print(String(format: "las present (registry match {VID 0x%04X, PID 0x%04X, PrimaryUsagePage 0x%02X, PrimaryUsage 0x%02X}): %@ (%.2f ms)",
                 LidAngleReport.vendorID, LidAngleReport.productID, LidAngleReport.usagePage, LidAngleReport.usage,
                 present ? "yes" : "NO", (MonotonicClock.now() - ts) * 1000))
    let svc = LidAngleService()
    ts = MonotonicClock.now()
    let once = svc.readOnce()
    let onceMS = (MonotonicClock.now() - ts) * 1000
    if let r = once {
        print(String(format: "readOnce: %.2f° (report %d) in %.2f ms (open + GetReport + close)", r.angle, r.reportID, onceMS))
    } else {
        print(String(format: "readOnce: no reading (%.2f ms)", onceMS))
    }
    guard duration > 0 else {
        print("state after readOnce: \(describeLid(svc.state))")
        exit(present && once != nil ? 0 : 1)
    }

    let acc = LidAcc()
    let stopped = StopFlag()
    svc.onReading = { r in
        if stopped.isSet { acc.afterStop += 1; return }
        acc.readings += 1
        if r.reportID == LidAngleReport.fineReportID { acc.fine += 1 } else { acc.coarse += 1 }
        if acc.firstT == 0 { acc.firstT = r.t }
        acc.lastT = r.t
        acc.minA = min(acc.minA, r.angle)
        acc.maxA = max(acc.maxA, r.angle)
        guard r.angle != acc.last else { return }
        let dt = acc.lastChangeT.map { r.t - $0 }
        if let dt { acc.changeIntervals.append(dt) }
        if !quiet {
            let delta = acc.last.map { String(format: "%+7.2f°", r.angle - $0) } ?? "       "
            print(String(format: "%@ angle %7.2f° %@  id %d  %@", stamp(r.t), r.angle, delta, r.reportID,
                         dt.map { String(format: "+%.0f ms since last change", $0 * 1000) } ?? "first"))
        }
        acc.last = r.angle
        acc.lastChangeT = r.t
    }
    svc.onStateChange = { s in
        if stopped.isSet { acc.afterStop += 1 }
        acc.states.append(describeLid(s))
        print("\(stamp()) state -> \(describeLid(s))")
    }
    print("lid \(duration) s, poll \(LidAngleService.clampedPollHz(hz)) Hz (pid \(getpid()))")
    svc.start(pollHz: hz)

    if let r = setRate {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration / 2) {
            print("\(stamp()) setPollRate(\(r))")
            svc.setPollRate(r)
        }
    }
    if let s = simulate {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            print(String(format: "%@ simulateReadFailures(%.1f s)", stamp(), s))
            svc.simulateReadFailures(seconds: s)
        }
    }

    func finish(_ why: String, _ code: Int32) -> Never {
        print("\(stamp()) stopping (\(why))\(stopOnQueue ? " on the service queue" : "")")
        let tStop = MonotonicClock.now()
        if stopOnQueue { svc.queue.sync { svc.stop() } } else { svc.stop() }
        stopped.set()
        let stopMS = (MonotonicClock.now() - tStop) * 1000
        print(String(format: "%@ stop() returned after %.1f ms, state=%@", stamp(), stopMS, describeLid(svc.state)))
        // Nothing may arrive after stop(): give a stray timer / input report 1.2 s (> one 1 Hz input period).
        Thread.sleep(forTimeInterval: min(1.2, max(0.1, duration + 1.8 - (MonotonicClock.now() - t0))))
        let st = svc.stats
        let (n, fine, coarse, first, last, intervals, mn, mx, after) = svc.queue.sync {
            (acc.readings, acc.fine, acc.coarse, acc.firstT, acc.lastT, acc.changeIntervals, acc.minA, acc.maxA, acc.afterStop)
        }
        let span = max(last - first, 1e-9)
        let changeRate = intervals.isEmpty ? 0 : Double(intervals.count) / intervals.reduce(0, +)
        print(String(format: "summary: readings=%d (report7 %d, report1 %d) over %.2f s = %.1f readings/s; polls=%d failedPolls=%d failures=%d rematches=%d",
                     n, fine, coarse, span, n > 1 ? Double(n - 1) / span : 0, st.polls, st.failedPolls, st.failures, st.rematches))
        print(String(format: "refresh: %d value changes, %.1f changes/s, median interval %@; angle min %.2f° max %.2f°",
                     intervals.count, changeRate,
                     median(intervals).map { String(format: "%.0f ms", $0 * 1000) } ?? "-",
                     n > 0 ? mn : 0, n > 0 ? mx : 0))
        print(String(format: "GetReport latency: mean %.3f ms, p50 %.3f ms, p99 %.3f ms, max %.3f ms",
                     st.latencyMeanMS, st.latencyP50MS, st.latencyP99MS, st.latencyMaxMS))
        print("input reports (≈1 Hz): \(st.inputReports), wake polls: \(st.wakePolls)" + (st.lastError != 0 ? ", last error \(String(format: "0x%08x", UInt32(bitPattern: st.lastError)))" : ""))
        print("callbacks after stop(): \(after) (expected 0)")
        let ok = present && n > 0 && after == 0 && svc.state == .stopped
        print(ok ? "PASS" : "FAIL")
        exit(ok ? code : 1)
    }

    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler { finish("signal \(sig)", 130) }
        s.resume()
        keepAlive.append(s)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { finish("done", 0) }
    dispatchMain()
}

extension LidAngleService {
    /// The rate start(pollHz:) will actually use.
    static func clampedPollHz(_ hz: Double) -> Double { min(max(hz, minPollHz), maxPollHz) }
}
