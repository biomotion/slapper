// FakeLidBackend.swift — a scripted las device for LidAngleService tests (no IOKit, no hardware).
// Report bytes come from per-ID closures; every open, GetReport, activation and close is counted. Activated
// devices behave like IOHID's dispatch-queue devices: invalidate() runs the "cancel handler" (close + signal)
// asynchronously on the service queue, and input reports / removal are delivered on that queue.
import Foundation
import IOKit
import SlapCore
@testable import SlapHardware

let lidUnsupported = IOReturn(bitPattern: 0xE000_02C7)       // kIOReturnUnsupported
let lidNotResponding = IOReturn(bitPattern: 0xE000_02ED)     // kIOReturnNotResponding

struct FakeLidReport: Sendable {
    var ret: IOReturn
    var bytes: [UInt8]
    static func ok(_ bytes: [UInt8]) -> FakeLidReport { FakeLidReport(ret: 0, bytes: bytes) }
    static func fail(_ r: IOReturn = lidNotResponding) -> FakeLidReport { FakeLidReport(ret: r, bytes: []) }
    /// Report 7 for an angle in degrees (centidegrees LE, len 5).
    static func fine(_ degrees: Double) -> FakeLidReport {
        let v = UInt32((degrees * 100).rounded())
        return .ok([7, UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)])
    }
    /// Report 1 for whole degrees (len 3).
    static func coarse(_ degrees: Int) -> FakeLidReport { .ok([1, UInt8(degrees & 0xFF), UInt8(degrees >> 8)]) }
}

enum FakeLidOpen: Sendable { case ok, notFound, fail }

final class FakeLidBackend: LidBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _openScript: [FakeLidOpen] = []
    private var _defaultOpen: FakeLidOpen = .ok
    private var _fine: FakeLidReport = .fine(114.36)
    private var _coarse: FakeLidReport = .coarse(114)
    private var _present = true
    private var _reportDelay = 0.0
    private var _deliverAfterInvalidate = false
    private var _devices: [FakeLidDevice] = []
    private var _openTimes: [Double] = []
    private var _fineCalls = 0
    private var _coarseCalls = 0

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    // Configuration (any thread).
    var fine: FakeLidReport { get { locked { _fine } } set { locked { _fine = newValue } } }
    var coarse: FakeLidReport { get { locked { _coarse } } set { locked { _coarse = newValue } } }
    var defaultOpen: FakeLidOpen { get { locked { _defaultOpen } } set { locked { _defaultOpen = newValue } } }
    var openScript: [FakeLidOpen] { get { locked { _openScript } } set { locked { _openScript = newValue } } }
    var present: Bool { get { locked { _present } } set { locked { _present = newValue } } }
    /// Seconds each GetReport takes (latency stats).
    var reportDelay: Double { get { locked { _reportDelay } } set { locked { _reportDelay = newValue } } }
    /// Keep delivering input reports after invalidate (exercises the service's own stale-device guard).
    var deliverAfterInvalidate: Bool {
        get { locked { _deliverAfterInvalidate } } set { locked { _deliverAfterInvalidate = newValue } }
    }

    // Records.
    var devices: [FakeLidDevice] { locked { _devices } }
    var opens: Int { locked { _openTimes.count } }
    var openTimes: [Double] { locked { _openTimes } }
    var fineCalls: Int { locked { _fineCalls } }
    var coarseCalls: Int { locked { _coarseCalls } }

    func isPresent() -> Bool { present }

    func openDevice() -> LidOpenResult {
        let outcome: FakeLidOpen = locked {
            _openTimes.append(MonotonicClock.now())
            return _openScript.isEmpty ? _defaultOpen : _openScript.removeFirst()
        }
        switch outcome {
        case .notFound: return .notFound
        case .fail: return .failed("fake open failure")
        case .ok:
            let d = FakeLidDevice(backend: self)
            locked { _devices.append(d) }
            return .opened(d)
        }
    }

    fileprivate func report(_ id: UInt8) -> FakeLidReport {
        let (r, delay) = locked { () -> (FakeLidReport, Double) in
            if id == 7 { _fineCalls += 1; return (_fine, _reportDelay) }
            _coarseCalls += 1
            return (_coarse, _reportDelay)
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        return r
    }
}

final class FakeLidDevice: LidDevice, @unchecked Sendable {
    private weak var backend: FakeLidBackend?
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var onInput: ((IOReturn, UnsafePointer<UInt8>, Int) -> Void)?
    private var onRemoved: (() -> Void)?
    private var _activated = false
    private var _invalidated = false
    private var _closeCount = 0
    private let closedSignal = DispatchSemaphore(value: 0)

    init(backend: FakeLidBackend) { self.backend = backend }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var activated: Bool { locked { _activated } }
    var invalidated: Bool { locked { _invalidated } }
    var closeCount: Int { locked { _closeCount } }
    var closed: Bool { closeCount > 0 }

    func getFeatureReport(_ id: UInt8, _ buffer: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> (IOReturn, Int) {
        guard let r = backend?.report(id) else { return (lidNotResponding, 0) }
        let n = min(r.bytes.count, capacity)
        for i in 0..<n { buffer[i] = r.bytes[i] }
        return (r.ret, r.ret == 0 ? r.bytes.count : 0)
    }

    func activate(queue: DispatchQueue, onInputReport: @escaping (IOReturn, UnsafePointer<UInt8>, Int) -> Void,
                  onRemoved: @escaping () -> Void) {
        locked {
            self.queue = queue
            onInput = onInputReport
            self.onRemoved = onRemoved
            _activated = true
        }
    }

    func invalidate() {
        let q: DispatchQueue? = locked {
            guard !_invalidated else { return nil }
            _invalidated = true
            return _activated ? queue : nil
        }
        if let q {
            q.async { [self] in close() }          // like the IOHID cancel handler
        } else if locked({ _closeCount == 0 }) {
            close()
        }
    }

    private func close() {
        locked { _closeCount += 1 }
        closedSignal.signal()
    }

    func waitClosed(timeout: Double) -> Bool { closedSignal.wait(timeout: .now() + timeout) == .success }

    func forceClose(_ why: String) { if !closed { close() } }

    /// Delivers an input report on the service queue (dropped after invalidate unless deliverAfterInvalidate).
    func sendInput(_ bytes: [UInt8], result: IOReturn = 0) {
        guard let q = locked({ queue }) else { return }
        q.async { [self] in
            let (cb, gone) = locked { (onInput, _invalidated) }
            if gone, backend?.deliverAfterInvalidate != true { return }
            bytes.withUnsafeBufferPointer { cb?(result, $0.baseAddress!, bytes.count) }
        }
    }

    /// Simulates device termination (removal callback on the service queue).
    func remove() {
        guard let q = locked({ queue }) else { return }
        q.async { [self] in
            let (cb, gone) = locked { (onRemoved, _invalidated) }
            if !gone { cb?() }
        }
    }
}

/// Thread-safe log of what a LidAngleService delivered.
final class LidRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _readings: [LidRawReading] = []
    private var _states: [LidServiceState] = []
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private var _marks = 0
    var readings: [LidRawReading] { locked { _readings } }
    var states: [LidServiceState] { locked { _states } }
    var count: Int { locked { _readings.count } }
    var marks: Int { locked { _marks } }

    func append(_ r: LidRawReading) { locked { _readings.append(r) } }
    func mark() { locked { _marks += 1 } }

    func attach(to s: LidAngleService) {
        s.onReading = { [self] r in append(r) }
        s.onStateChange = { [self] st in locked { _states.append(st) } }
    }
}

/// Polls `cond` until it holds or `timeout` passes (generous timeouts: the suite runs in parallel).
@discardableResult
func lidWait(_ timeout: Double = 5, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        Thread.sleep(forTimeInterval: 0.005)
    }
    return cond()
}

extension LidServiceState {
    var isFailed: Bool { if case .failed = self { return true }; return false }
    var isPolling: Bool { if case .polling = self { return true }; return false }
}

/// Production timing scaled down so failure / re-match paths run in well under a second.
func fastLidTiming() -> LidAngleService.Timing {
    var t = LidAngleService.Timing()
    t.failureWindow = 0.2
    t.rematchDelay = 0.1
    t.maxRematchDelay = 0.4
    t.coarseHold = 0.3
    t.cancelWait = 2
    t.statsInterval = 0.05
    return t
}
