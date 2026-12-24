// AccelerometerService.swift — owns the SPU accelerometer for the app: wake, read, watchdog, restore.
//
// Threading: all mutable state in the "queue-confined" section lives on `q` (serial, .userInteractive).
// IOHID report callbacks, the watchdog timer and the NSWorkspace wake notifications all run on `q`, and
// so does onSample. onStateChange is bounced to the main queue. The few values other threads read
// (state, stats, interval, callbacks) are mirrored behind `lock`.
//
// stop() is synchronous. From another thread it cancels the device on `q`, waits (≤ 2 s) OUTSIDE `q`
// for the IOHID cancel handler (which runs on `q` and closes the device), then restores the sensor on
// `q`. Called on `q` itself it cannot wait, so the cancel handler closes the device right after.
//
// Restore policy ("put back what you found"): start() measures whether someone else already streams
// and at which rate; stop() re-applies that rate, or writes 0/0/0 if the sensor was off. If the sensor
// is later found off globally (the other client quit and wrote 0), the restore target drops to 0: the
// watchdog checks on a stall, and stop() checks right before writing a nonzero rate back, because
// writing ReportInterval alone re-wakes a sensor nobody wants any more.
//
// start() measures that rate without blocking `q` (an asyncAfter window, phase .measuring), so a stop()
// right after start() returns at once and nothing is written. onBeforeWake runs on `q` right before every
// wake write: the app uses it to have a crash sentinel live before the sensor is ever woken.
import AppKit
import Foundation
import IOKit
import IOKit.hid
import SlapCore

public enum AccelState: Sendable, Equatable {
    case stopped
    case starting
    case streaming(rateHz: Double)
    /// No samples for longer than the watchdog interval; re-waking with backoff.
    case stalled
    case failed(String)
}

/// Counters since the last start(); `rateHz` is the last 1 s measurement from kernel timestamps.
public struct AccelStats: Sendable, Equatable {
    public var reports = 0            // input report callbacks
    public var samples = 0            // decoded samples handed to onSample
    public var badResults = 0         // callbacks with result != kIOReturnSuccess
    public var badLength = 0          // reports whose length != 22
    public var drops = 0              // implausible |a| outside 0.2...25 g
    public var seqGaps = 0            // seq advanced by something other than the expected step
    public var missingSamples = 0     // estimated from the size of the seq gaps
    public var rateHz = 0.0
    public var temperatureC: Double?  // IMU die temperature of the latest report
    public var rewakes = 0            // ReportInterval re-writes (watchdog, system wake)
    public var reopens = 0            // device close + reopen by the watchdog
    public var preexistingRateHz = 0.0
    public init() {}
}

/// One opened IOHIDDevice. The report callback context holds +1 on it until the cancel handler runs,
/// so a callback can never see a freed object; reports from a replaced connection are ignored.
private final class HIDConnection {
    static let bufferSize = 256
    let device: IOHIDDevice
    let buffer: UnsafeMutablePointer<UInt8>
    let cancelled = DispatchSemaphore(value: 0)
    weak var owner: AccelerometerService?
    var closed = false                // touched on the service queue only

    init(device: IOHIDDevice, owner: AccelerometerService) {
        self.device = device
        self.owner = owner
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.bufferSize)
        buffer.initialize(repeating: 0, count: Self.bufferSize)
    }

    /// Runs on the service queue once IOHID has delivered its last callback for this device.
    func didCancel() {
        closeIfNeeded("cancel handler")
        buffer.deallocate()
        cancelled.signal()
    }

    func closeIfNeeded(_ why: String) {
        guard !closed else { return }
        closed = true
        let r = IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        HardwareLog.log("IOHIDDeviceClose (\(why)) -> \(describeIOReturn(r))")
    }
}

private let accelReportCallback: IOHIDReportWithTimeStampCallback = { ctx, result, _, _, _, report, length, timestamp in
    guard let ctx else { return }
    let conn = Unmanaged<HIDConnection>.fromOpaque(ctx).takeUnretainedValue()
    conn.owner?.handleReport(from: conn, result: result, report: report, length: length, timestamp: timestamp)
}

/// Owns the SPU accelerometer: wakes the AppleSPUHIDDriver (ReportInterval), opens the
/// AppleSPUHIDDevice, decodes 22-byte reports, runs a stall watchdog, re-wakes after system wake,
/// and restores the sensor on stop.
public final class AccelerometerService {
    // MARK: - Public API

    /// Called on the service's private serial queue for every decoded sample (~800/s). Keep it cheap.
    /// Never call DispatchQueue.main.sync from it (stop() on the main thread waits for this queue).
    public var onSample: ((IMUSample) -> Void)? {
        get { locked { _onSample } }
        set { locked { _onSample = newValue } }
    }
    /// Called on the main queue whenever `state` changes.
    public var onStateChange: ((AccelState) -> Void)? {
        get { locked { _onStateChange } }
        set { locked { _onStateChange = newValue } }
    }
    /// Called on the service queue right before every wake write (start, watchdog re-wake, system wake)
    /// with the ReportInterval to restore if this process dies. Return false to veto the write: start()
    /// then fails without touching the sensor, and a re-wake is skipped (the watchdog retries later).
    /// The app spawns / updates its crash sentinel here. Must not wait for the main queue.
    public var onBeforeWake: ((_ restoreIntervalUS: Int32) -> Bool)? {
        get { locked { _onBeforeWake } }
        set { locked { _onBeforeWake = newValue } }
    }
    /// Thread-safe snapshot; may be ahead of the onStateChange calls still queued on main.
    public private(set) var state: AccelState {
        get { locked { _state } }
        set { locked { _state = newValue } }
    }
    /// The private serial queue on which onSample runs (use it to own detector state).
    public var queue: DispatchQueue { q }

    public init(intervalUS: Int32 = 1250) {
        let us = intervalUS > 0 ? intervalUS : 1250
        q = DispatchQueue(label: "com.biomotion.slapper.accel", qos: .userInteractive)
        qInterval = us
        _interval = us
        seqStep = SPU.seqStep(intervalUS: us)
        q.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// Measures the pre-existing rate (0.4 s, without blocking the queue), then wakes the sensor, opens the
    /// device and starts the watchdog. Non-blocking; progress via onStateChange.
    public func start() {
        q.async { [weak self] in self?.startOnQueue() }
    }

    /// Stops delivery, closes the device and restores the sensor (pre-existing rate if that client still
    /// streams, else ReportInterval=0). Synchronous and idempotent; safe from any thread
    /// (applicationWillTerminate included) and from the service queue itself. During start()'s measurement
    /// window nothing has been written yet, so it returns at once.
    public func stop() {
        if isOnQueue { stopOnQueue(); return }
        stopLock.lock()
        defer { stopLock.unlock() }
        let (wasRunning, conn) = q.sync { beginStop() }
        guard wasRunning else { return }
        if let conn, conn.cancelled.wait(timeout: .now() + 2) == .timedOut {
            HardwareLog.log("IOHIDDevice cancel handler did not run within 2 s; closing anyway")
        }
        q.sync { finishStop(conn) }
    }

    /// Changes the sampling interval live (µs; 1250 = 800 Hz, 2500 = 400 Hz, 10000 = 100 Hz).
    public func setInterval(_ us: Int32) {
        guard us > 0 else {
            HardwareLog.log("setInterval(\(us)) ignored: use stop() to turn the sensor off")
            return
        }
        q.async { [weak self] in
            guard let self else { return }
            self.qInterval = us
            self.locked { self._interval = us }
            self.seqStep = SPU.seqStep(intervalUS: us)
            self.resetSequenceTracking()
            guard self.phase == .running else { return }
            HardwareLog.log("setInterval: \(AccelDriver.setInterval(us))")
        }
    }

    /// ReportInterval value to restore on stop/crash: whatever was running before we started (0 if off).
    /// Never blocks: while start() is still measuring this is the previous value (0 before the first start).
    public var restoreIntervalUS: Int32 { locked { _restoreInterval } }

    /// The configured ReportInterval (µs).
    public var intervalUS: Int32 { locked { _interval } }

    /// Counters since the last start(), refreshed every second and on stop.
    public var stats: AccelStats { locked { _stats } }

    /// Testing hook: discards every report for `seconds`, as if the device went silent, so the
    /// watchdog's stall -> re-wake -> reopen path can be exercised on real hardware.
    @_spi(Testing) public func simulateDeviceSilence(seconds: Double) {
        q.async { [weak self] in
            guard let self else { return }
            self.silenceUntil = MonotonicClock.now() + seconds
            HardwareLog.log(String(format: "testing: discarding all reports for %.1f s", seconds))
        }
    }

    // MARK: - Lock-protected mirrors

    private let lock = NSLock()
    private var _onSample: ((IMUSample) -> Void)?
    private var _onStateChange: ((AccelState) -> Void)?
    private var _onBeforeWake: ((Int32) -> Bool)?
    private var _state: AccelState = .stopped
    private var _interval: Int32
    private var _restoreInterval: Int32 = 0
    private var _stats = AccelStats()

    @inline(__always)
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - Queue-confined state

    /// idle → measuring (pre-existing rate, nothing written yet) → running (woken) → stopping → idle.
    private enum Phase { case idle, measuring, running, stopping }
    private enum Recovery: Equatable {
        case none
        case rewoken(at: Double)
        case backoff(next: Double, delay: Double)
    }

    private let q: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let stopLock = NSLock()            // serialises off-queue stop() callers
    private var isOnQueue: Bool { DispatchQueue.getSpecific(key: queueKey) != nil }

    private var phase: Phase = .idle
    private var pendingStart = false
    private var startGeneration = 0            // invalidates a measurement window left over from a stopped start
    private var qState: AccelState = .stopped
    private var qInterval: Int32
    private var qRestoreInterval: Int32 = 0 {
        didSet { let v = qRestoreInterval; locked { _restoreInterval = v } }
    }
    private var conn: HIDConnection?
    private var watchdog: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var counters = AccelStats()
    private var announced = false              // .streaming published since start / stall
    // seq tracking
    private var seqStep: Int
    private var lastSeq = -1
    private var pendingDelta: Int?             // unexpected seq advance not yet classified
    // rate: decoded reports between two kernel timestamps
    private var decoded = 0
    private var lastT = 0.0
    private var rateAnchorT = 0.0
    private var rateAnchorCount = 0
    // watchdog
    private var reportsAtTick = 0
    private var lastReportTicks: UInt64 = 0    // kernel timestamp of the newest report (any length)
    private var lastActivity = 0.0
    private var recovery: Recovery = .none
    private var silenceUntil = 0.0             // testing hook (simulateDeviceSilence)

    private func setState(_ s: AccelState) {
        guard s != qState else { return }
        qState = s
        let cb: ((AccelState) -> Void)? = locked { _state = s; return _onStateChange }
        if case .streaming(let hz) = s {
            HardwareLog.log(String(format: "state -> streaming(%.1f Hz)", hz))
        } else {
            HardwareLog.log("state -> \(s)")
        }
        if let cb { DispatchQueue.main.async { cb(s) } }
    }

    private func publishStats() { locked { _stats = counters } }

    private func resetSequenceTracking() {
        lastSeq = -1
        pendingDelta = nil
        rateAnchorT = 0
    }

    // MARK: - Start

    /// Window over which start() measures whether another client already streams (DebugState._num_events).
    private static let preexistingWindow = 0.4

    private func startOnQueue() {
        switch phase {
        case .running, .measuring: return
        case .stopping: pendingStart = true; return
        case .idle: break
        }
        phase = .measuring
        startGeneration &+= 1
        setState(.starting)
        counters = AccelStats()
        announced = false
        recovery = .none
        decoded = 0
        reportsAtTick = 0
        lastReportTicks = 0
        seqStep = SPU.seqStep(intervalUS: qInterval)
        resetSequenceTracking()
        // Put back what we find: measure whether another client already streams, and at which rate.
        measurePreexisting(generation: startGeneration, attempt: 0)
    }

    /// Reads _num_events now and again after the window, on `q` but without sleeping on it.
    private func measurePreexisting(generation: Int, attempt: Int) {
        let n0 = AccelDriver.numEvents()
        let t0 = MonotonicClock.now()
        q.asyncAfter(deadline: .now() + Self.preexistingWindow) { [weak self] in
            self?.finishStart(generation: generation, attempt: attempt, n0: n0, t0: t0)
        }
    }

    private func finishStart(generation: Int, attempt: Int, n0: Int?, t0: Double) {
        guard phase == .measuring, generation == startGeneration else { return }   // stopped meanwhile
        var pre = 0.0
        if let n0, let n1 = AccelDriver.numEvents() {
            let dt = max(MonotonicClock.now() - t0, 1e-3)
            if n1 >= n0 {
                pre = Double(n1 - n0) / dt
            } else if attempt == 0 {
                // The counter reset inside the window (someone restarted the sensor): measure again.
                measurePreexisting(generation: generation, attempt: 1)
                return
            } else {
                pre = Double(n1) / dt                       // reset twice: events since the reset, a lower bound
            }
        }
        counters.preexistingRateHz = pre
        qRestoreInterval = AccelDriver.nearestStandardInterval(rateHz: pre)
        HardwareLog.log(String(format: "pre-existing accel rate %.1f events/s -> restore ReportInterval=%d on stop",
                               pre, qRestoreInterval))

        guard approveWake("start") else {
            phase = .idle
            setState(.failed("無法啟動守護行程，未喚醒加速度計"))
            publishStats()
            return
        }
        phase = .running
        let w = AccelDriver.wake(intervalUS: qInterval)
        HardwareLog.log("wake: \(w)")
        guard w.allOK else {
            restoreSensor("wake failed")
            phase = .idle
            setState(.failed("無法喚醒加速度計（\(w)）"))
            publishStats()
            return
        }
        if let err = openDevice() {
            restoreSensor("open failed")
            phase = .idle
            setState(.failed("無法開啟加速度計裝置（\(err)）"))
            publishStats()
            return
        }
        lastActivity = MonotonicClock.now()
        startWatchdog()
        addWakeObservers()
        publishStats()
    }

    /// Asks onBeforeWake (if set) whether the sensor may be woken now.
    private func approveWake(_ why: String) -> Bool {
        guard let hook = locked({ _onBeforeWake }) else { return true }
        if hook(qRestoreInterval) { return true }
        HardwareLog.log("wake (\(why)) vetoed by onBeforeWake: no crash sentinel, sensor not woken")
        return false
    }

    /// Opens the accel AppleSPUHIDDevice (never seized) and starts delivery on `q`. Returns an error text.
    private func openDevice() -> String? {
        guard let svc = Registry.findSPU(SPU.deviceClass, usage: SPU.accelUsage) else {
            HardwareLog.log("AppleSPUHIDDevice 0xFF00/3 not found")
            return "AppleSPUHIDDevice not found"
        }
        defer { IOObjectRelease(svc) }
        guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else {
            HardwareLog.log("IOHIDDeviceCreate failed")
            return "IOHIDDeviceCreate failed"
        }
        let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))   // never kIOHIDOptionsTypeSeizeDevice
        HardwareLog.log("IOHIDDeviceOpen -> \(describeIOReturn(r))")
        guard r == kIOReturnSuccess else { return "IOHIDDeviceOpen -> \(describeIOReturn(r))" }
        let c = HIDConnection(device: dev, owner: self)
        let ctx = Unmanaged.passRetained(c)                 // released by the cancel handler
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, c.buffer, HIDConnection.bufferSize,
                                                            accelReportCallback, ctx.toOpaque())
        IOHIDDeviceSetDispatchQueue(dev, q)
        IOHIDDeviceSetCancelHandler(dev) { ctx.takeRetainedValue().didCancel() }
        IOHIDDeviceActivate(dev)
        conn = c
        resetSequenceTracking()
        return nil
    }

    // MARK: - Reports (on q)

    fileprivate func handleReport(from c: HIDConnection, result: IOReturn, report: UnsafeMutablePointer<UInt8>,
                                  length: Int, timestamp: UInt64) {
        guard c === conn else { return }                    // replaced or cancelled connection
        if silenceUntil > 0 {
            if MonotonicClock.seconds(fromTicks: timestamp) < silenceUntil { return }
            silenceUntil = 0
        }
        counters.reports += 1
        lastReportTicks = timestamp
        guard result == kIOReturnSuccess else { counters.badResults += 1; return }
        guard let r = SPUReport.decode(report, length: length, timestamp: timestamp) else {
            counters.badLength += 1
            return
        }
        decoded += 1
        if lastSeq >= 0 { trackSeq((Int(r.seq) - lastSeq) & 0xFFFF) }
        lastSeq = Int(r.seq)
        lastT = r.t
        if rateAnchorT == 0 { rateAnchorT = r.t; rateAnchorCount = decoded }
        counters.temperatureC = r.temperatureC

        let m = r.magnitude
        guard m >= 0.2, m <= 25 else { counters.drops += 1; return }
        counters.samples += 1
        if !announced {
            announced = true
            setState(.streaming(rateHz: SPU.nominalRate(intervalUS: qInterval)))
        }
        if let cb = locked({ _onSample }) {
            cb(IMUSample(t: r.t, x: r.x, y: r.y, z: r.z, seq: r.seq))
        }
    }

    /// Seq advances by interval/1250 per report. A lone unexpected advance is a gap (lost reports);
    /// the same unexpected advance twice in a row means the rate changed (e.g. another client wrote
    /// ReportInterval), so it becomes the new expected step instead of counting every report.
    private func trackSeq(_ d: Int) {
        if d == seqStep {
            if let p = pendingDelta { countGap(p) }
            pendingDelta = nil
        } else if d > 0, d == pendingDelta {
            HardwareLog.log("seq step \(seqStep) -> \(d) (report rate changed)")
            seqStep = d
            pendingDelta = nil
        } else {
            if let p = pendingDelta { countGap(p) }
            pendingDelta = d
        }
    }

    private func countGap(_ d: Int) {
        counters.seqGaps += 1
        if d > seqStep { counters.missingSamples += d / seqStep - 1 }
    }

    // MARK: - Watchdog (on q)

    private func startWatchdog() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        watchdog = t
    }

    private func tick() {
        guard phase == .running else { return }
        let now = MonotonicClock.now()
        let fresh = counters.reports - reportsAtTick
        reportsAtTick = counters.reports

        if fresh > 0 {
            // Silence is measured from the newest report's kernel timestamp, not from this tick.
            lastActivity = max(lastActivity, min(now, MonotonicClock.seconds(fromTicks: lastReportTicks)))
            if recovery != .none {
                HardwareLog.log("watchdog: reports resumed")
                recovery = .none
            }
            let n = decoded - rateAnchorCount
            if n > 0, lastT > rateAnchorT {
                let rate = Double(n) / (lastT - rateAnchorT)
                rateAnchorT = lastT
                rateAnchorCount = decoded
                counters.rateHz = rate
                if announced {
                    if case .streaming(let prev) = qState, prev > 0, abs(rate - prev) / prev <= 0.05 {
                        // within 5 %: keep the published rate
                    } else {
                        setState(.streaming(rateHz: rate))
                    }
                }
            }
        } else {
            counters.rateHz = 0
            let silent = now - lastActivity
            let slack = 0.1                                 // timer jitter must not cost a whole tick
            switch recovery {
            case .none:
                if silent >= 3 {
                    HardwareLog.log(String(format: "watchdog: no reports for %.1f s", silent))
                    setState(.stalled)
                    announced = false
                    resetSequenceTracking()
                    checkPreexistingOwnerLeft()
                    rewake("watchdog")
                    recovery = .rewoken(at: now)
                }
            case .rewoken(let at):
                if now - at >= 3 - slack {
                    rewake("watchdog, before reopen")
                    reopen("watchdog: still no reports 3 s after re-wake")
                    recovery = .backoff(next: now + 6, delay: 6)
                }
            case .backoff(let next, let delay):
                if now >= next - slack {
                    rewake("watchdog backoff")
                    reopen(String(format: "watchdog backoff (%.0f s)", delay))
                    let d = min(delay * 2, 60)
                    recovery = .backoff(next: now + d, delay: d)
                }
            }
        }
        publishStats()
    }

    /// If the sensor is off for everybody, whoever had it on before us has written 0 and left:
    /// restoring their old rate on stop would leave the sensor running with no owner.
    private func checkPreexistingOwnerLeft() {
        guard qRestoreInterval != 0 else { return }
        let global = AccelDriver.measuredStreamingRate(window: 0.3)
        guard global < 5 else { return }
        HardwareLog.log("sensor is off globally (another client wrote ReportInterval=0): restore target \(qRestoreInterval) -> 0")
        qRestoreInterval = 0
        SensorSentinel.updateRestoreInterval(0)
    }

    private func rewake(_ why: String) {
        guard approveWake(why) else { return }
        counters.rewakes += 1
        HardwareLog.log("re-wake (\(why)): \(AccelDriver.wake(intervalUS: qInterval))")
    }

    private func reopen(_ why: String) {
        counters.reopens += 1
        HardwareLog.log("reopen device (\(why))")
        if let old = conn {
            conn = nil
            IOHIDDeviceCancel(old.device)                   // its cancel handler closes it
        }
        if let err = openDevice() { HardwareLog.log("reopen failed: \(err); will retry") }
    }

    // MARK: - System wake (on q)

    private func addWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let opq = OperationQueue()
        opq.underlyingQueue = q
        opq.maxConcurrentOperationCount = 1
        let names = [NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification]
        observers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: opq) { [weak self] n in
                self?.systemDidWake(n.name.rawValue)
            }
        }
    }

    private func removeWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.forEach { nc.removeObserver($0) }
        observers = []
    }

    private func systemDidWake(_ why: String) {
        guard phase == .running else { return }
        rewake(why)
        lastActivity = MonotonicClock.now()                 // give the sensor a fresh watchdog window
    }

    // MARK: - Stop (on q)

    private func teardownWatchers() {
        watchdog?.cancel()
        watchdog = nil
        removeWakeObservers()
    }

    /// A start() still measuring has written nothing: cancel it (its pending window sees the phase change).
    /// Returns true if there was one.
    private func cancelMeasuring() -> Bool {
        guard phase == .measuring else { return false }
        phase = .idle
        HardwareLog.log("start cancelled before the wake write; sensor untouched")
        setState(.stopped)
        publishStats()
        return true
    }

    /// First half of an off-queue stop: cancel the device; the caller waits for the cancel handler.
    private func beginStop() -> (Bool, HIDConnection?) {
        if cancelMeasuring() { return (false, nil) }
        guard phase == .running else {
            if phase == .idle { setState(.stopped) }
            return (false, nil)
        }
        phase = .stopping
        teardownWatchers()
        let c = conn
        conn = nil
        if let c { IOHIDDeviceCancel(c.device) }
        return (true, c)
    }

    private func finishStop(_ c: HIDConnection?) {
        c?.closeIfNeeded("stop, after cancel timeout")      // no-op if the cancel handler closed it
        finishCommon()
        if pendingStart {
            pendingStart = false
            q.async { [weak self] in self?.startOnQueue() }
        }
    }

    /// stop() called on q: cannot wait for the cancel handler (it is queued behind us).
    private func stopOnQueue() {
        if cancelMeasuring() { return }
        guard phase == .running else {
            if phase == .idle { setState(.stopped) }
            return                                          // .stopping: the thread in stop() finishes
        }
        phase = .stopping
        teardownWatchers()
        if let c = conn {
            conn = nil
            IOHIDDeviceCancel(c.device)
        }
        finishCommon()
    }

    /// Puts back what start() found. A nonzero rate is only written back while the sensor still streams:
    /// if the client we found has since written 0 (sensor off globally), writing its old ReportInterval
    /// would wake the sensor again for nobody, so the target becomes 0/0/0.
    private func restoreSensor(_ why: String) {
        if qRestoreInterval > 0 {
            let now = AccelDriver.measuredStreamingRate(window: 0.1)
            if now < 5 {
                HardwareLog.log(String(format: "%@: sensor is off globally (%.1f events/s; the client found at start wrote 0): restore target %d -> 0",
                                       why, now, qRestoreInterval))
                qRestoreInterval = 0
                SensorSentinel.updateRestoreInterval(0)
            }
        }
        HardwareLog.log("restore (\(why), ReportInterval=\(qRestoreInterval)): \(AccelDriver.restore(intervalUS: qRestoreInterval))")
    }

    private func finishCommon() {
        restoreSensor("stop")
        phase = .idle
        announced = false
        recovery = .none
        counters.rateHz = 0
        setState(.stopped)
        publishStats()
    }
}

// Every public member is thread-safe: values other threads read are lock-mirrored, everything else
// is confined to the service queue.
extension AccelerometerService: @unchecked Sendable {}
