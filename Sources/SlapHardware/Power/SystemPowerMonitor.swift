// SystemPowerMonitor.swift — Clamshell + sleep/wake from IOPMrootDomain.
//
// One IONotificationPort on a dispatch queue serves IORegisterForSystemPower and
// IOServiceAddInterestNotification(IOPMrootDomain, kIOGeneralInterest) (verified unprivileged on this Mac;
// constants checked against the SDK). Rules: ALWAYS ack kIOMessageCanSystemSleep and kIOMessageSystemWillSleep
// with IOAllowPowerChange — WillSleep at most `willSleepHold()` seconds late (capped at 2 s) so a lid sound
// can finish; never ack WillPowerOn/HasPoweredOn/WillNotSleep. Clamshell bits arrive in the message argument
// (bit0 closed, bit1 causesSleep); report only changes of bit0 (bit1-only changes are phantom).
//
// System Capabilities: kIOMessageSystemCapabilityChange normally reaches only kernel clients, so the registry
// value is re-read on WillPowerOn / HasPoweredOn / WillNotSleep / clamshell messages (and on that message if it
// ever arrives) and `.capabilities` is sent when it differs from the last value. On WillPowerOn / HasPoweredOn
// the clamshell bit is also reconciled from the registry, so a lid change during sleep is not lost; the bit0
// de-duplication keeps a late message from reporting it twice.
//
// `onClamshellBits` sees every clamshell message, bit1-only changes included: AppleClamshellCausesSleep can
// change while the lid stays closed (an external display attached or detached), which `.clamshell` (bit0 only,
// by contract) never reports.
//
// Read-only: no assertions, no power settings. All callbacks (and onEvent / willSleepHold) run on `queue`;
// start()/stop() are synchronous from any thread, including `queue`.
import Foundation
import IOKit
import IOKit.pwr_mgt

public enum SystemPowerEvent: Sendable, Equatable {
    case clamshell(closed: Bool, causesSleep: Bool)
    case willSleep
    case willNotSleep
    case hasPoweredOn
    /// "System Capabilities" changed (dark wake lacks Graphics|Audio = 0x06).
    case capabilities(UInt32)
}

public struct ClamshellState: Sendable, Equatable {
    public var closed: Bool
    public var causesSleep: Bool
    public init(closed: Bool, causesSleep: Bool) { self.closed = closed; self.causesSleep = causesSleep }
}

/// Context handed to IOKit: holds the monitor weakly so a late callback can never touch a freed object.
private final class PowerCallbackBox {
    weak var monitor: SystemPowerMonitor?
    init(_ monitor: SystemPowerMonitor) { self.monitor = monitor }
}

private let systemPowerCallback: IOServiceInterestCallback = { ref, _, message, argument in
    guard let ref else { return }
    Unmanaged<PowerCallbackBox>.fromOpaque(ref).takeUnretainedValue().monitor?.handlePower(message, argument)
}

private let rootInterestCallback: IOServiceInterestCallback = { ref, _, message, argument in
    guard let ref else { return }
    Unmanaged<PowerCallbackBox>.fromOpaque(ref).takeUnretainedValue().monitor?.handleInterest(message, argument)
}

public final class SystemPowerMonitor {
    // Verified message constants (Swift does not import the iokit_*_msg macros).
    public static let msgCanSystemSleep: UInt32 = 0xE000_0270
    public static let msgSystemWillSleep: UInt32 = 0xE000_0280
    public static let msgSystemWillNotSleep: UInt32 = 0xE000_0290
    public static let msgSystemHasPoweredOn: UInt32 = 0xE000_0300
    public static let msgSystemWillPowerOn: UInt32 = 0xE000_0320
    public static let msgSystemCapabilityChange: UInt32 = 0xE000_0340
    public static let msgClamshellStateChange: UInt32 = 0xE003_4100
    public static let clamshellClosedBit: UInt = 0x1
    public static let clamshellCausesSleepBit: UInt = 0x2
    /// Upper bound for delaying the WillSleep ack.
    public static let maxSleepHold: Double = 2.0

    private let q: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()

    // lock-protected
    private var _onEvent: ((SystemPowerEvent) -> Void)?
    private var _willSleepHold: (() -> Double)?
    private var _onClamshellBits: ((ClamshellState) -> Void)?

    // queue-confined
    private var port: IONotificationPortRef?
    private var rootConnect: io_connect_t = 0
    private var sleepNotifier: io_object_t = 0
    private var interestNotifier: io_object_t = 0
    private var box: Unmanaged<PowerCallbackBox>?
    private var lastClosed: Bool?
    private var lastCapabilities: UInt32?
    /// A WillSleep not yet acknowledged (timer nil while onEvent / willSleepHold run).
    private var heldAck: (id: Int, timer: DispatchSourceTimer?)?
    private var simulated = false

    // Test seams (internal, set before start): drive the message handling without registering anything.
    /// Replaces IOAllowPowerChange; called on `queue` with the notification ID.
    var ackSink: ((Int) -> Void)?
    var readClamshell: () -> ClamshellState? = { SystemPowerMonitor.clamshellState() }
    var readCapabilities: () -> UInt32? = { SystemPowerMonitor.systemCapabilities() }

    public init(queue: DispatchQueue) {
        q = queue
        q.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// Called on the monitor's queue.
    public var onEvent: ((SystemPowerEvent) -> Void)? {
        get { locked { _onEvent } }
        set { locked { _onEvent = newValue } }
    }

    /// Called on the monitor's queue with the decoded bits of every clamshell message (after `onEvent` for a
    /// bit0 change), so a client can follow causesSleep.
    public var onClamshellBits: ((ClamshellState) -> Void)? {
        get { locked { _onClamshellBits } }
        set { locked { _onClamshellBits = newValue } }
    }

    /// Asked on WillSleep: seconds to hold the ack (0 = ack now); capped at maxSleepHold.
    public var willSleepHold: (() -> Double)? {
        get { locked { _willSleepHold } }
        set { locked { _willSleepHold = newValue } }
    }

    /// Registers both notifications. False (and logged kern_returns) if either registration fails.
    public func start() -> Bool {
        onQueue { startOnQueue() }
    }

    /// Deregisters (synchronous). Acks any held WillSleep first.
    public func stop() {
        onQueue { stopOnQueue() }
    }

    /// Test seam: behave as started (seeded from the readers) without any IOKit registration.
    func startSimulated() {
        onQueue {
            simulated = true
            lastClosed = readClamshell()?.closed
            lastCapabilities = readCapabilities()
        }
    }

    /// Test seam: one IORegisterForSystemPower message (argument = notification ID), as IOKit would deliver it.
    func simulatePower(_ message: UInt32, argument: Int = 0) {
        onQueue { handlePower(message, UnsafeMutableRawPointer(bitPattern: argument)) }
    }

    /// Test seam: one IOPMrootDomain general-interest message (argument = clamshell bits).
    func simulateInterest(_ message: UInt32, bits: UInt = 0) {
        onQueue { handleInterest(message, UnsafeMutableRawPointer(bitPattern: bits)) }
    }

    /// AppleClamshellState / AppleClamshellCausesSleep from IOPMrootDomain (registry read).
    public static func clamshellState() -> ClamshellState? {
        guard let closed = PowerRegistry.bool(PowerRegistry.rootProperty("AppleClamshellState")) else { return nil }
        let sleeps = PowerRegistry.bool(PowerRegistry.rootProperty("AppleClamshellCausesSleep")) ?? false
        return ClamshellState(closed: closed, causesSleep: sleeps)
    }

    /// "System Capabilities" (15 = full wake on this Mac).
    public static func systemCapabilities() -> UInt32? {
        PowerRegistry.uint32(PowerRegistry.rootProperty("System Capabilities"))
    }

    /// IOPMrootDomain "SleepDisabled" (set by pmset disablesleep — Keep Awake With Lid Closed); read-only.
    public static func sleepDisabled() -> Bool? {
        PowerRegistry.bool(PowerRegistry.rootProperty("SleepDisabled"))
    }

    // MARK: - Pure decoding (unit-tested)

    /// Bits of a kIOPMMessageClamshellStateChange argument.
    public static func decodeClamshell(_ bits: UInt) -> ClamshellState {
        ClamshellState(closed: bits & clamshellClosedBit != 0, causesSleep: bits & clamshellCausesSleepBit != 0)
    }

    /// The event for a clamshell message given the last known bit0 (nil = unknown): only a change of bit0 is
    /// reported; a bit1-only change (e.g. a display attached) is phantom.
    public static func clamshellEvent(previousClosed: Bool?, bits: UInt) -> SystemPowerEvent? {
        let s = decodeClamshell(bits)
        guard previousClosed != s.closed else { return nil }
        return .clamshell(closed: s.closed, causesSleep: s.causesSleep)
    }

    /// The WillSleep hold actually used: non-finite or negative → 0, capped at maxSleepHold.
    public static func clampedHold(_ requested: Double?) -> Double {
        guard let r = requested, r.isFinite, r > 0 else { return 0 }
        return min(r, maxSleepHold)
    }

    /// Messages that must be acknowledged with IOAllowPowerChange.
    public static func requiresAck(_ message: UInt32) -> Bool {
        message == msgCanSystemSleep || message == msgSystemWillSleep
    }

    /// Full wake has Graphics|Audio (0x06); a dark wake lacks them.
    public static func isFullWake(_ capabilities: UInt32) -> Bool {
        capabilities & 0x06 == 0x06
    }

    static func messageName(_ m: UInt32) -> String {
        switch m {
        case msgCanSystemSleep: return "CanSystemSleep"
        case msgSystemWillSleep: return "SystemWillSleep"
        case msgSystemWillNotSleep: return "SystemWillNotSleep"
        case msgSystemHasPoweredOn: return "SystemHasPoweredOn"
        case msgSystemWillPowerOn: return "SystemWillPowerOn"
        case msgSystemCapabilityChange: return "SystemCapabilityChange"
        case msgClamshellStateChange: return "ClamshellStateChange"
        default: return String(format: "0x%08X", m)
        }
    }

    // MARK: - Queue-confined

    private func startOnQueue() -> Bool {
        if port != nil { return true }
        let b = Unmanaged.passRetained(PowerCallbackBox(self))
        var p: IONotificationPortRef?
        var notifier: io_object_t = 0
        let connect = IORegisterForSystemPower(b.toOpaque(), &p, systemPowerCallback, &notifier)
        guard connect != 0, let p else {
            HardwareLog.log("power: IORegisterForSystemPower failed (connect=0)")
            q.async { b.release() }
            return false
        }
        IONotificationPortSetDispatchQueue(p, q)

        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        var interest: io_object_t = 0
        let kr: kern_return_t = root == IO_OBJECT_NULL
            ? KERN_FAILURE
            : IOServiceAddInterestNotification(p, root, kIOGeneralInterest, rootInterestCallback, b.toOpaque(), &interest)
        if root != IO_OBJECT_NULL { IOObjectRelease(root) }
        guard kr == KERN_SUCCESS else {
            HardwareLog.log("power: IOServiceAddInterestNotification(IOPMrootDomain, general) -> \(describeIOReturn(kr))"
                            + (root == IO_OBJECT_NULL ? " (IOPMrootDomain not found)" : ""))
            var n = notifier
            let krDereg = IODeregisterForSystemPower(&n)
            let krClose = IOServiceClose(connect)
            IONotificationPortDestroy(p)
            HardwareLog.log("power: rolled back (deregister \(describeIOReturn(krDereg)), close \(describeIOReturn(krClose)))")
            q.async { b.release() }
            return false
        }
        port = p
        box = b
        rootConnect = connect
        sleepNotifier = notifier
        interestNotifier = interest
        lastClosed = readClamshell()?.closed
        lastCapabilities = readCapabilities()
        HardwareLog.log("power: system power + root-domain interest registered on one port; clamshell closed="
                        + (lastClosed.map { "\($0)" } ?? "nil")
                        + " caps=" + (lastCapabilities.map { String($0) } ?? "nil"))
        return true
    }

    private func stopOnQueue() {
        if simulated {
            ackHeld(reason: "stop")
            simulated = false
        }
        guard let p = port else { return }
        ackHeld(reason: "stop")
        if interestNotifier != 0 { IOObjectRelease(interestNotifier); interestNotifier = 0 }
        if sleepNotifier != 0 {
            let kr = IODeregisterForSystemPower(&sleepNotifier)
            if kr != KERN_SUCCESS { HardwareLog.log("power: IODeregisterForSystemPower -> \(describeIOReturn(kr))") }
            sleepNotifier = 0
        }
        if rootConnect != 0 { IOServiceClose(rootConnect); rootConnect = 0 }
        IONotificationPortDestroy(p)
        port = nil
        // Callbacks already queued behind us find `port == nil`; release the context after them.
        if let b = box { q.async { b.release() } }
        box = nil
        HardwareLog.log("power: system power monitor stopped")
    }

    fileprivate func handlePower(_ message: natural_t, _ argument: UnsafeMutableRawPointer?) {
        let received = DispatchTime.now()
        guard isActive else { return }
        let id = Int(bitPattern: argument)
        switch message {
        case Self.msgCanSystemSleep:
            ack(id, "CanSystemSleep")                   // never veto idle sleep
        case Self.msgSystemWillSleep:
            ackHeld(reason: "new WillSleep")            // a second WillSleep must not strand the first ack
            heldAck = (id, nil)                         // so a stop() from onEvent still acks it
            emit(.willSleep)
            let hold = Self.clampedHold(willSleepHold?())
            guard isActive, heldAck?.id == id else { return }      // stop() already acked
            let deadline = received + hold
            if hold <= 0 || DispatchTime.now() >= deadline {
                heldAck = nil
                ack(id, "SystemWillSleep")
            } else {
                let t = DispatchSource.makeTimerSource(queue: q)
                t.schedule(deadline: deadline, leeway: .milliseconds(10))
                t.setEventHandler { [weak self] in self?.ackHeld(reason: "hold elapsed") }
                t.resume()
                heldAck = (id, t)
                HardwareLog.log(String(format: "power: holding WillSleep ack %.2f s", hold))
            }
        case Self.msgSystemWillNotSleep:
            emit(.willNotSleep)
            refreshCapabilities()
        case Self.msgSystemWillPowerOn:
            ackHeld(reason: "WillPowerOn")
            reconcileClamshell()
            refreshCapabilities()
        case Self.msgSystemHasPoweredOn:
            ackHeld(reason: "HasPoweredOn")
            emit(.hasPoweredOn)
            reconcileClamshell()
            refreshCapabilities()
        default:
            HardwareLog.log("power: system power message \(Self.messageName(message)) (ignored)")
        }
    }

    fileprivate func handleInterest(_ message: natural_t, _ argument: UnsafeMutableRawPointer?) {
        guard isActive else { return }
        switch message {
        case Self.msgClamshellStateChange:
            let bits = UInt(bitPattern: argument)
            let event = Self.clamshellEvent(previousClosed: lastClosed, bits: bits)
            HardwareLog.log(String(format: "power: clamshell message bits=0x%lx -> %@", bits,
                                   event == nil ? "no bit0 change (ignored)" : "reported"))
            let state = Self.decodeClamshell(bits)
            lastClosed = state.closed
            if let event { emit(event) }
            onClamshellBits?(state)
            refreshCapabilities()
        case Self.msgSystemCapabilityChange:
            refreshCapabilities()   // the argument is a kernel pointer: read the registry instead
        default:
            break                   // other root-domain chatter
        }
    }

    /// Registry truth after a wake: a lid change that happened while asleep is reported once.
    private func reconcileClamshell() {
        guard let s = readClamshell(), s.closed != lastClosed else { return }
        let first = lastClosed == nil
        lastClosed = s.closed
        HardwareLog.log("power: clamshell reconciled from registry closed=\(s.closed) causesSleep=\(s.causesSleep)")
        if !first { emit(.clamshell(closed: s.closed, causesSleep: s.causesSleep)) }
    }

    private func refreshCapabilities() {
        guard let caps = readCapabilities(), caps != lastCapabilities else { return }
        lastCapabilities = caps
        emit(.capabilities(caps))
    }

    private var isActive: Bool { port != nil || simulated }

    private func ack(_ id: Int, _ what: String) {
        if let sink = ackSink { sink(id); return }
        let r = IOAllowPowerChange(rootConnect, id)
        if r != KERN_SUCCESS { HardwareLog.log("power: IOAllowPowerChange(\(what)) -> \(describeIOReturn(r))") }
    }

    private func ackHeld(reason: String) {
        guard let held = heldAck else { return }
        heldAck = nil
        held.timer?.cancel()
        ack(held.id, "SystemWillSleep")
        HardwareLog.log("power: WillSleep acked (\(reason))")
    }

    private func emit(_ event: SystemPowerEvent) {
        onEvent?(event)
    }

    private func onQueue<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: queueKey) != nil ? body() : q.sync(execute: body)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

extension SystemPowerMonitor: @unchecked Sendable {}
