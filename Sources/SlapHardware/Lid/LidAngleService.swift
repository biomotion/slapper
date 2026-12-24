// LidAngleService.swift — hinge angle from the "las" lid angle sensor.
//
// READ-ONLY by contract (docs/ARCHITECTURE.md §11): this file may only create/open the las IOHIDDevice with
// kIOHIDOptionsTypeNone (never exclusive), read Feature/Input reports with GetReport and register an input-report
// callback. It must never write registry properties on the las driver or device, never send output/feature
// reports, and never touch accel/gyro/als. Tests/SlapHardwareTests/ReadOnlyGuardTests.swift enforces this.
//
// Verified on a MacBook Air M5, macOS 27.0.1 (probe-kit/lid/README.md): no root, no TCC prompt. Match
// {VendorID 0x05AC, ProductID 0x8104, PrimaryUsagePage 0x20, PrimaryUsage 0x8A} (Primary*/DeviceUsage* keys —
// the literal UsagePage/Usage keys filter nothing). Open, then GetReport Feature ID 7 → len 5,
// [07 lo hi 00 00] = centidegrees LE (114.36°); ID 1 → len 3 whole degrees. Buffer ≥ 3 bytes or
// kIOReturnNoSpace. ≈1 ms per GetReport (synchronous IPC: never on the main thread). Report 7 refreshes at
// 10 Hz at rest; the rate while moving is measured on site (lid_logger). A free 1 Hz ID-1 input report
// stream arrives without any activation.
//
// Threading: all mutable state below "Queue-confined state" lives on `q` (serial, .userInteractive): the poll
// timer, GetReport, the input-report and removal callbacks, the re-match timer, and every callback to the owner
// (onReading, onStateChange). Values other threads read (state, stats, callbacks) are mirrored behind `lock`.
//
// Polling: a DispatchSourceTimer with a small explicit leeway calls GetReport(Feature, 7) and falls back to
// ID 1 (after 5 consecutive report-7 failures, report 7 is skipped for 10 s). Every successful poll is delivered,
// repeated values included (LidMotionEstimator only times value changes). The 1 Hz input report is a wake-up
// signal: when it differs from the last reading by ≥ 1.5°, the service polls at once instead of waiting for the
// next tick. Readings that keep failing for 2 s (e.g. right after wake) → `.failed`, the device is closed and
// re-matched at once, then after 2, 4, 8 … 30 s until a reading succeeds again.
//
// stop() is synchronous and no callback runs after it returns: off the queue it tears down on `q` (q.sync),
// then waits (≤ 2 s) outside `q` for the IOHID cancel handler that closes the device; on `q` itself it cannot
// wait, so the cancel handler closes the device right after.
import Foundation
import IOKit
import IOKit.hid
import SlapCore

/// One raw reading (before motion estimation).
public struct LidRawReading: Sendable, Equatable {
    /// MonotonicClock seconds when GetReport returned.
    public var t: Double
    public var angle: Double
    /// 7 = 0.01° report, 1 = whole-degree fallback.
    public var reportID: UInt8

    public init(t: Double, angle: Double, reportID: UInt8) { self.t = t; self.angle = angle; self.reportID = reportID }
}

public enum LidServiceState: Sendable, Equatable {
    case stopped
    /// No las device on this Mac (feature hidden in the UI).
    case unavailable
    case polling(hz: Double)
    /// GetReport kept failing (e.g. right after wake); the service re-matches after 2 s.
    case failed(String)
}

/// Counters since the last start() (published about once a second and on stop).
public struct LidServiceStats: Sendable, Equatable {
    /// Polls that issued GetReport (timer ticks plus wake polls).
    public var polls = 0
    /// Readings from report 7 (0.01°).
    public var fineReadings = 0
    /// Readings from the report-1 fallback (whole degrees).
    public var coarseReadings = 0
    /// Polls where neither report gave a plausible angle.
    public var failedPolls = 0
    /// Last IOReturn of a failed poll (0 = none yet).
    public var lastError: Int32 = 0
    /// Unsolicited ID-1 input reports (≈1 Hz).
    public var inputReports = 0
    /// Immediate polls triggered by an input report that moved.
    public var wakePolls = 0
    /// Times the service entered `.failed`.
    public var failures = 0
    /// Re-match attempts after `.failed`.
    public var rematches = 0
    /// GetReport call time over every call since start (ms).
    public var latencyMeanMS = 0.0
    public var latencyMaxMS = 0.0
    /// Median and 99th percentile over the last 512 calls (ms).
    public var latencyP50MS = 0.0
    public var latencyP99MS = 0.0
    public init() {}
}

/// Report decoding (pure, unit-tested in SlapHardwareTests).
public enum LidAngleReport {
    public static let vendorID = 0x05AC
    public static let productID = 0x8104
    public static let usagePage = 0x20
    public static let usage = 0x8A
    public static let fineReportID: UInt8 = 7
    public static let coarseReportID: UInt8 = 1
    /// GetReport buffer size (≥ 3 required).
    public static let bufferSize = 8
    /// Plausible decoded range (the descriptor's logical range is 0...36000 centidegrees).
    public static let plausibleRange: ClosedRange<Double> = 0...360

    /// Report 7: bytes[0] == 7, length ≥ 3; angle = UInt32 LE of bytes[1..<length] / 100. Nil if implausible
    /// (outside 0...360).
    public static func decodeFine(_ bytes: [UInt8], length: Int) -> Double? {
        guard length >= 3, length <= bytes.count, bytes[0] == fineReportID else { return nil }
        // Every payload byte is part of the value (len 5 on Mac17,3 = a 32-bit payload); a nonzero byte above the
        // 32-bit value makes it implausible instead of being dropped.
        var value: UInt64 = 0
        for i in 1..<min(length, 9) { value |= UInt64(bytes[i]) << (8 * UInt64(i - 1)) }
        let angle = Double(value) / 100
        return plausibleRange.contains(angle) ? angle : nil
    }

    /// Report 1: bytes[0] == 1, length ≥ 3; angle = bytes[1] | bytes[2] << 8 (whole degrees).
    public static func decodeCoarse(_ bytes: [UInt8], length: Int) -> Double? {
        guard length >= 3, length <= bytes.count, bytes[0] == coarseReportID else { return nil }
        let angle = Double(UInt16(bytes[1]) | UInt16(bytes[2]) << 8)
        return plausibleRange.contains(angle) ? angle : nil
    }
}

/// Polls the hinge angle on a private serial queue with a DispatchSourceTimer (explicit small leeway).
/// Thread-safe public API; callbacks run on `queue`.
public final class LidAngleService {
    /// Timing knobs (production defaults; tests shorten them).
    struct Timing {
        /// Readings failing for this long → `.failed` and re-match.
        var failureWindow = 2.0
        /// Re-match delays after the immediate first attempt: rematchDelay × 2ⁿ, at most maxRematchDelay.
        var rematchDelay = 2.0
        var maxRematchDelay = 30.0
        /// Consecutive report-7 failures (with report 1 working) before report 7 is skipped for coarseHold.
        var fineFailuresBeforeCoarse = 5
        var coarseHold = 10.0
        /// An input report this far (°) from the last reading triggers an immediate poll.
        var wakeDelta = 1.5
        /// No wake poll within this long (s) after the previous poll.
        var minWakeGap = 0.02
        /// stop() waits at most this long for the IOHID cancel handler.
        var cancelWait = 2.0
        /// Stats are published at most this often while polling.
        var statsInterval = 1.0
    }

    public static let minPollHz = 1.0
    public static let maxPollHz = 100.0

    /// Clamps a requested poll rate to 1...100 Hz (non-finite → 10 Hz).
    static func clampHz(_ hz: Double) -> Double {
        guard hz.isFinite else { return 10 }
        return min(max(hz, minPollHz), maxPollHz)
    }

    /// Timer leeway for a poll period: 5 % of it, between 0.5 and 5 ms.
    static func leeway(forPeriod period: Double) -> Double { min(max(period * 0.05, 0.0005), 0.005) }

    public init() {
        backend = IOKitLidBackend()
        timing = Timing()
        q = DispatchQueue(label: "com.biomotion.slapper.lid", qos: .userInteractive)
        q.setSpecific(key: queueKey, value: 1)
    }

    /// Tests: a fake backend and shortened timing.
    init(backend: LidBackend, timing: Timing) {
        self.backend = backend
        self.timing = timing
        q = DispatchQueue(label: "com.biomotion.slapper.lid", qos: .userInteractive)
        q.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// The service's serial queue (readings, state changes and the 1 Hz input-report callback run here).
    public var queue: DispatchQueue { q }

    /// Called on `queue` for every successful poll (≈ pollHz per second, repeated values included). Keep it cheap;
    /// never DispatchQueue.main.sync from it (stop() on the main thread waits for this queue).
    public var onReading: ((LidRawReading) -> Void)? {
        get { locked { _onReading } }
        set { locked { _onReading = newValue } }
    }

    /// Called on `queue` whenever `state` changes (stop() included, before it returns). Same rule as onReading:
    /// hand work to main with async, never DispatchQueue.main.sync.
    public var onStateChange: ((LidServiceState) -> Void)? {
        get { locked { _onStateChange } }
        set { locked { _onStateChange = newValue } }
    }

    /// Thread-safe snapshot; start() is asynchronous, so right after it this may still be the previous state.
    public var state: LidServiceState { locked { _state } }

    /// Counters since the last start() (refreshed about once a second while polling, and on stop).
    public var stats: LidServiceStats { locked { _stats } }

    /// Opens the device (if needed) and starts polling at `pollHz` (clamped 1...100). Non-blocking: the open and
    /// the first poll run on `queue`; progress via onStateChange. While running it only changes the rate.
    public func start(pollHz: Double) {
        let hz = Self.clampHz(pollHz)
        q.async { [weak self] in self?.startOnQueue(hz: hz) }
    }

    /// Changes the poll rate live (EnergyPolicy.lid).
    public func setPollRate(_ hz: Double) {
        let hz = Self.clampHz(hz)
        q.async { [weak self] in self?.setRateOnQueue(hz) }
    }

    /// Stops polling and closes the device (synchronous; no callback after it returns).
    public func stop() {
        if isOnQueue { _ = stopOnQueue(); return }
        stopLock.lock()
        defer { stopLock.unlock() }
        guard let device = q.sync(execute: { stopOnQueue() }) else { return }
        if !device.waitClosed(timeout: timing.cancelWait) {
            HardwareLog.log("las cancel handler did not run within \(timing.cancelWait) s; closing anyway")
            q.sync { device.forceClose("stop, after cancel timeout") }
        }
    }

    /// One synchronous read (opens and closes the device if not running). For the hwcheck CLI and wake checks.
    /// Blocks for a few ms (GetReport IPC, plus the open when not running): not on the main thread in the app.
    public func readOnce() -> LidRawReading? {
        if isOnQueue { return readOnceOnQueue() }
        return q.sync { readOnceOnQueue() }
    }

    /// Whether an las device is present (registry match only, no open).
    public static func isPresent() -> Bool {
        IOKitLidBackend().isPresent()
    }

    /// Testing hook: every poll fails (as if GetReport kept returning kIOReturnNotResponding) for `seconds`, so
    /// the 2 s → `.failed` → re-match path can be exercised on real hardware. The device is never written.
    @_spi(Testing) public func simulateReadFailures(seconds: Double) {
        q.async { [weak self] in
            guard let self else { return }
            self.simulatedFailuresUntil = MonotonicClock.now() + seconds
            HardwareLog.log(String(format: "testing: every las poll fails for %.1f s", seconds))
        }
    }

    // MARK: - Lock-protected mirrors

    private let lock = NSLock()
    private var _onReading: ((LidRawReading) -> Void)?
    private var _onStateChange: ((LidServiceState) -> Void)?
    private var _state: LidServiceState = .stopped
    private var _stats = LidServiceStats()

    @inline(__always)
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Queue-confined state

    /// idle (stopped / unavailable) → running (device open, timer polling) ⇄ recovering (closed, re-match pending).
    private enum Phase { case idle, running, recovering }

    private let backend: LidBackend
    private let timing: Timing
    private let q: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let stopLock = NSLock()              // serialises off-queue stop() callers
    private var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) != nil }

    private var phase: Phase = .idle
    private var qState: LidServiceState = .stopped
    private var hz = 10.0
    private var conn: LidDevice?
    private var pollTimer: DispatchSourceTimer?
    private var pollToken = 0                    // invalidates events of a cancelled poll timer
    private var rematchTimer: DispatchSourceTimer?
    private var rematchToken = 0
    private var rematchAttempt = 0               // attempts since the last successful reading
    private var buffer = [UInt8](repeating: 0, count: LidAngleReport.bufferSize)
    private var failingSince: Double?            // first failed poll of the current streak
    private var fineFailStreak = 0
    private var coarseOnlyUntil = 0.0
    private var lastAngle: Double?
    private var lastPollAt = 0.0
    private var simulatedFailuresUntil = 0.0     // testing hook
    // stats
    private var counters = LidServiceStats()
    private var latencySumMS = 0.0
    private var latencyCount = 0
    private var latencyRing = [Double](repeating: 0, count: 512)
    private var latencyRingCount = 0
    private var lastPublish = 0.0

    private func setState(_ s: LidServiceState) {
        guard s != qState else { return }
        qState = s
        let cb: ((LidServiceState) -> Void)? = locked { _state = s; return _onStateChange }
        switch s {
        case .polling(let hz): HardwareLog.log(String(format: "lid state -> polling(%.0f Hz)", hz))
        default: HardwareLog.log("lid state -> \(s)")
        }
        cb?(s)
    }

    // MARK: - Start / rate (on q)

    private func startOnQueue(hz newHz: Double) {
        hz = newHz
        switch phase {
        case .running:
            setRateOnQueue(newHz)
            return
        case .recovering:
            return                                   // the re-match timer starts polling at the new rate
        case .idle:
            break
        }
        counters = LidServiceStats()
        latencySumMS = 0
        latencyCount = 0
        latencyRingCount = 0
        rematchAttempt = 0
        simulatedFailuresUntil = 0
        switch backend.openDevice() {
        case .opened(let device):
            attach(device)
            HardwareLog.log("las opened (IOHIDDeviceOpen, no exclusive access)")
            publishStats()
            setState(.polling(hz: hz))
        case .notFound:
            HardwareLog.log("las not found: no lid angle sensor on this Mac")
            publishStats()
            setState(.unavailable)
        case .failed(let message):
            HardwareLog.log("las open failed: \(message)")
            phase = .recovering
            rematchAttempt = 1                       // the open just failed: wait before trying again
            scheduleRematch()
            publishStats()
            setState(.failed(message))
        }
    }

    private func setRateOnQueue(_ newHz: Double) {
        hz = newHz
        guard phase == .running else { return }
        schedulePollTimer(firstIn: 1 / newHz)
        if case .polling = qState { setState(.polling(hz: newHz)) }
    }

    /// Takes ownership of an opened device: callbacks on q, polling starts with an immediate first poll.
    private func attach(_ device: LidDevice) {
        conn = device
        phase = .running
        failingSince = nil
        fineFailStreak = 0
        coarseOnlyUntil = 0
        lastAngle = nil
        device.activate(queue: q, onInputReport: { [weak self, weak device] result, bytes, length in
            guard let self, let device else { return }
            self.handleInput(from: device, result: result, bytes: bytes, length: length)
        }, onRemoved: { [weak self, weak device] in
            guard let self, let device else { return }
            self.handleRemoval(of: device)
        })
        schedulePollTimer(firstIn: 0)
    }

    private func schedulePollTimer(firstIn delay: Double) {
        pollTimer?.cancel()
        pollToken &+= 1
        let token = pollToken
        let period = 1 / hz
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + delay, repeating: period,
                   leeway: .nanoseconds(Int(Self.leeway(forPeriod: period) * 1e9)))
        t.setEventHandler { [weak self] in
            guard let self, token == self.pollToken else { return }
            self.poll(wake: false)
        }
        t.resume()
        pollTimer = t
    }

    // MARK: - Polling (on q)

    private func poll(wake: Bool) {
        guard phase == .running, let device = conn else { return }
        let now = MonotonicClock.now()
        lastPollAt = now
        counters.polls += 1
        if wake { counters.wakePolls += 1 }
        let (reading, error) = read(device)
        if let reading {
            failingSince = nil
            rematchAttempt = 0
            lastAngle = reading.angle
            if reading.reportID == LidAngleReport.fineReportID { counters.fineReadings += 1 } else { counters.coarseReadings += 1 }
            maybePublishStats(now)
            if qState != .polling(hz: hz) {
                setState(.polling(hz: hz))           // first good reading after a re-match
                guard phase == .running, conn === device else { return }   // the callback stopped us
            }
            locked({ _onReading })?(reading)
            return
        }
        counters.failedPolls += 1
        counters.lastError = error
        maybePublishStats(now)
        guard let since = failingSince else {
            failingSince = now
            HardwareLog.log("las read failed (\(lidIOReturnText(error))); \(timing.failureWindow) s until re-match")
            return
        }
        if now - since >= timing.failureWindow - 0.02 {
            enterFailed(String(format: "開合角度感測器連續 %g 秒讀取失敗（%@）", timing.failureWindow, lidIOReturnText(error)))
        }
    }

    /// GetReport(Feature, 7), falling back to ID 1. Returns the reading, or nil and the IOReturn to report.
    private func read(_ device: LidDevice, countStats: Bool = true) -> (LidRawReading?, IOReturn) {
        if simulatedFailuresUntil > 0 {
            if MonotonicClock.now() < simulatedFailuresUntil { return (nil, lidReturnNotResponding) }
            simulatedFailuresUntil = 0
            HardwareLog.log("testing: simulated las failures over")
        }
        var error = kIOReturnSuccess
        let fineAllowed = MonotonicClock.now() >= coarseOnlyUntil
        if fineAllowed {
            let (r, length, t) = getReport(device, LidAngleReport.fineReportID, countStats)
            if r == kIOReturnSuccess, let angle = LidAngleReport.decodeFine(buffer, length: length) {
                if fineFailStreak >= timing.fineFailuresBeforeCoarse { HardwareLog.log("las report 7 works again") }
                fineFailStreak = 0
                return (LidRawReading(t: t, angle: angle, reportID: LidAngleReport.fineReportID), kIOReturnSuccess)
            }
            error = r == kIOReturnSuccess ? lidReturnUnderrun : r      // success but an implausible report
            fineFailStreak += 1
        }
        let (r, length, t) = getReport(device, LidAngleReport.coarseReportID, countStats)
        guard r == kIOReturnSuccess, let angle = LidAngleReport.decodeCoarse(buffer, length: length) else {
            return (nil, r == kIOReturnSuccess ? (error != kIOReturnSuccess ? error : lidReturnUnderrun) : r)
        }
        if fineAllowed, fineFailStreak >= timing.fineFailuresBeforeCoarse {
            coarseOnlyUntil = t + timing.coarseHold
            HardwareLog.log(String(format: "las report 7 failed %d times (%@): whole degrees (report 1) for %.0f s",
                                   fineFailStreak, lidIOReturnText(error), timing.coarseHold))
        }
        return (LidRawReading(t: t, angle: angle, reportID: LidAngleReport.coarseReportID), kIOReturnSuccess)
    }

    /// One GetReport into `buffer`: (IOReturn, length, MonotonicClock time when it returned).
    private func getReport(_ device: LidDevice, _ id: UInt8, _ countStats: Bool) -> (IOReturn, Int, Double) {
        for i in buffer.indices { buffer[i] = 0 }
        let t0 = mach_absolute_time()
        let (r, length) = buffer.withUnsafeMutableBufferPointer { b in
            device.getFeatureReport(id, b.baseAddress!, b.count)
        }
        let t1 = mach_absolute_time()
        if countStats {
            let ms = MonotonicClock.seconds(fromTicks: t1 &- t0) * 1000
            latencySumMS += ms
            latencyCount += 1
            counters.latencyMaxMS = max(counters.latencyMaxMS, ms)
            latencyRing[latencyRingCount % latencyRing.count] = ms
            latencyRingCount += 1
        }
        return (r, length, MonotonicClock.seconds(fromTicks: t1))
    }

    // MARK: - Input reports and removal (on q)

    private func handleInput(from device: LidDevice, result: IOReturn, bytes: UnsafePointer<UInt8>, length: Int) {
        guard phase == .running, device === conn else { return }   // replaced or cancelled device
        counters.inputReports += 1
        guard result == kIOReturnSuccess, length >= 3 else { return }
        let report = Array(UnsafeBufferPointer(start: bytes, count: min(length, LidAngleReport.bufferSize)))
        guard let angle = LidAngleReport.decodeCoarse(report, length: report.count), let last = lastAngle else { return }
        // Report 1 is whole degrees (floor of report 7 at rest): only a real move clears wakeDelta.
        guard abs(angle - last) >= timing.wakeDelta, MonotonicClock.now() - lastPollAt >= timing.minWakeGap else { return }
        poll(wake: true)
    }

    private func handleRemoval(of device: LidDevice) {
        guard phase == .running, device === conn else { return }
        HardwareLog.log("las device removed")
        enterFailed("開合角度感測器已移除")
    }

    // MARK: - Failure and re-match (on q)

    private func enterFailed(_ message: String) {
        HardwareLog.log("las: \(message); closing and re-matching")
        counters.failures += 1
        teardownDevice()
        phase = .recovering
        scheduleRematch()
        publishStats()
        setState(.failed(message))
    }

    /// First attempt at once, then rematchDelay × 2ⁿ (capped) while no reading succeeds.
    private func scheduleRematch() {
        let n = rematchAttempt
        let delay = n == 0 ? 0 : min(timing.rematchDelay * pow(2, Double(n - 1)), timing.maxRematchDelay)
        rematchAttempt += 1
        rematchTimer?.cancel()
        rematchToken &+= 1
        let token = rematchToken
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + delay, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self, token == self.rematchToken else { return }
            self.rematch()
        }
        t.resume()
        rematchTimer = t
    }

    private func rematch() {
        rematchTimer?.cancel()
        rematchTimer = nil
        guard phase == .recovering else { return }
        counters.rematches += 1
        switch backend.openDevice() {
        case .opened(let device):
            HardwareLog.log("las re-matched and reopened (attempt \(counters.rematches))")
            attach(device)                           // `.polling` again with the first good reading
            publishStats()
        case .notFound:
            HardwareLog.log("las re-match: device not found; retrying")
            scheduleRematch()
            publishStats()
            setState(.failed("找不到開合角度感測器"))
        case .failed(let message):
            HardwareLog.log("las re-match: \(message); retrying")
            scheduleRematch()
            publishStats()
            setState(.failed(message))
        }
    }

    private func teardownDevice() {
        pollTimer?.cancel()
        pollTimer = nil
        pollToken &+= 1
        if let device = conn {
            conn = nil
            device.invalidate()                      // activated: its cancel handler closes it on q
        }
    }

    // MARK: - Stop and readOnce (on q)

    /// Returns the device whose close an off-queue caller should wait for.
    private func stopOnQueue() -> LidDevice? {
        let device = conn
        teardownDevice()
        rematchTimer?.cancel()
        rematchTimer = nil
        rematchToken &+= 1
        let wasActive = phase != .idle
        phase = .idle
        if wasActive { publishStats() }
        setState(.stopped)
        return device
    }

    private func readOnceOnQueue() -> LidRawReading? {
        if phase == .running, let device = conn { return read(device, countStats: false).0 }
        switch backend.openDevice() {
        case .opened(let device):
            defer { device.invalidate() }            // never activated: closed right away
            let saved = (fineFailStreak, coarseOnlyUntil)
            fineFailStreak = 0
            coarseOnlyUntil = 0
            defer { (fineFailStreak, coarseOnlyUntil) = saved }
            return read(device, countStats: false).0
        case .notFound:
            return nil
        case .failed(let message):
            HardwareLog.log("las readOnce: \(message)")
            return nil
        }
    }

    // MARK: - Stats (on q)

    private func maybePublishStats(_ now: Double) {
        if now - lastPublish >= timing.statsInterval { publishStats() }
    }

    private func publishStats() {
        lastPublish = MonotonicClock.now()
        var s = counters
        s.latencyMeanMS = latencyCount > 0 ? latencySumMS / Double(latencyCount) : 0
        let n = min(latencyRingCount, latencyRing.count)
        if n > 0 {
            let sorted = latencyRing[0..<n].sorted()
            s.latencyP50MS = sorted[(n - 1) / 2]
            s.latencyP99MS = sorted[min(n - 1, Int((Double(n - 1) * 0.99).rounded()))]
        }
        locked { _stats = s }
    }
}

// Every public member is thread-safe: values other threads read are lock-mirrored, everything else
// is confined to the service queue.
extension LidAngleService: @unchecked Sendable {}
