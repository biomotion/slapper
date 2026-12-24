// PowerSourceMonitor.swift — AC/battery and charger details.
//
// notify_register_dispatch(kIOPSNotifyPowerSource) (verified: status 0) + IOPSCopyPowerSourcesInfo /
// IOPSGetProvidingPowerSourceType / IOPSCopyExternalPowerAdapterDetails (every key optional) +
// ProcessInfo.isLowPowerModeEnabled (NSProcessInfoPowerStateDidChange). kIOPSNotifyAttach does NOT fire for
// AC plug/unplug; IOPSNotificationCreateRunLoopSource fires on every percentage change — not used.
//
// Read-only. onChange runs on `queue`; start()/stop() are synchronous from any thread, including `queue`,
// and after stop() returns no further onChange call starts.
import Foundation
import IOKit.ps
import notify
import SlapCore

public final class PowerSourceMonitor {
    private let q: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()

    // lock-protected
    private var _onChange: ((PowerSourceSnapshot) -> Void)?
    private var generation = 0          // bumped by start/stop; stale queued deliveries are dropped

    // queue-confined
    private var token: Int32 = NOTIFY_TOKEN_INVALID
    private var lowPowerObserver: NSObjectProtocol?

    public init(queue: DispatchQueue) {
        q = queue
        q.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// Every power-source notification (and Low Power Mode change), on the monitor's queue. Edge detection is
    /// SlapCore's PowerEdgeDetector. start() also delivers the current state once, so the detector has its
    /// baseline before the first real notification.
    public var onChange: ((PowerSourceSnapshot) -> Void)? {
        get { locked { _onChange } }
        set { locked { _onChange = newValue } }
    }

    public func start() -> Bool {
        onQueue { startOnQueue() }
    }

    public func stop() {
        onQueue { stopOnQueue() }
    }

    /// Current state (synchronous registry/IOPS read, any thread).
    public static func snapshot() -> PowerSourceSnapshot {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            // IOPS unavailable: fall back to the battery's own flag (a Mac without a battery is on AC).
            let external = PowerRegistry.bool(PowerRegistry.batteryProperty("ExternalConnected")) ?? true
            return PowerSourceSnapshot(onExternalPower: external, lowPowerMode: lowPower)
        }
        let providing = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        var descriptions: [[String: Any]] = []
        if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] {
                    descriptions.append(d)
                }
            }
        }
        let details = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
        return snapshot(providingType: providing, sources: descriptions, adapterDetails: details, lowPowerMode: lowPower)
    }

    /// Pure assembly of a snapshot from IOPS values (unit-tested). The adapter is reported only on external
    /// power (on battery IOPS returns nil, but stale `{FamilyCode = 0}` details exist on some Macs).
    static func snapshot(providingType: String?, sources: [[String: Any]], adapterDetails: [String: Any]?,
                         lowPowerMode: Bool) -> PowerSourceSnapshot {
        let battery = sources.first { PowerRegistry.text($0[kIOPSTypeKey]) == kIOPSInternalBatteryType }
        let onAC: Bool
        if let p = providingType {
            onAC = p == kIOPSACPowerValue
        } else if let state = battery.flatMap({ PowerRegistry.text($0[kIOPSPowerSourceStateKey]) }) {
            onAC = state == kIOPSACPowerValue
        } else {
            onAC = true                                 // no battery at all: a desktop
        }
        let charging = battery.flatMap { PowerRegistry.bool($0[kIOPSIsChargingKey]) }
        var percent: Int?
        if let b = battery, let cur = PowerRegistry.double(b[kIOPSCurrentCapacityKey]) {
            let maxCap = PowerRegistry.double(b[kIOPSMaxCapacityKey]) ?? 100
            if maxCap > 0 { percent = min(max(Int((cur / maxCap * 100).rounded()), 0), 100) }
        }
        let adapter = onAC ? adapterDetails.flatMap { $0.isEmpty ? nil : adapterInfo(from: $0) } : nil
        return PowerSourceSnapshot(onExternalPower: onAC, isCharging: charging, batteryPercent: percent,
                                   adapter: adapter, lowPowerMode: lowPowerMode)
    }

    /// Pure parsing of an IOPSCopyExternalPowerAdapterDetails dictionary (unit-tested).
    /// Watts falls back to Current (mA) × Voltage/AdapterVoltage (mV); a negative 32-bit FamilyCode (a CFNumber
    /// sign artifact) is normalised to its unsigned value (0xE000400A, not −536854518); name falls back to
    /// "Description"; serial to "SerialString".
    public static func adapterInfo(from details: [String: Any]) -> PowerAdapterInfo {
        var watts = PowerRegistry.int64(details[kIOPSPowerAdapterWattsKey]).map { Int($0) }
        if watts == nil || watts == 0,
           let mA = PowerRegistry.double(details[kIOPSPowerAdapterCurrentKey]),
           let mV = PowerRegistry.double(details["Voltage"]) ?? PowerRegistry.double(details["AdapterVoltage"]),
           mA > 0, mV > 0 {
            watts = Int((mA * mV / 1_000_000).rounded())
        }
        if let w = watts, w <= 0 { watts = nil }
        let family = PowerRegistry.int64(details[kIOPSPowerAdapterFamilyKey]).map { v -> Int in
            (v < 0 && v >= Int64(Int32.min)) ? Int(UInt32(bitPattern: Int32(v))) : Int(v)
        }
        return PowerAdapterInfo(
            watts: watts,
            name: PowerRegistry.text(details["Name"]) ?? PowerRegistry.text(details["Description"]),
            manufacturer: PowerRegistry.text(details["Manufacturer"]),
            familyCode: family,
            adapterID: PowerRegistry.int64(details[kIOPSPowerAdapterIDKey]).map { Int($0) },
            serial: PowerRegistry.text(details[kIOPSPowerAdapterSerialNumberKey]) ?? PowerRegistry.text(details["SerialString"]))
    }

    // MARK: - Queue-confined

    private func startOnQueue() -> Bool {
        if token != NOTIFY_TOKEN_INVALID { return true }
        let gen = locked { generation += 1; return generation }
        var t: Int32 = NOTIFY_TOKEN_INVALID
        let status = notify_register_dispatch(kIOPSNotifyPowerSource, &t, q) { [weak self] _ in
            self?.deliver(generation: gen)
        }
        guard status == 0 else {
            HardwareLog.log("power: notify_register_dispatch(\(kIOPSNotifyPowerSource)) status=\(status)")
            return false
        }
        token = t
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.q.async { self.deliver(generation: gen) }
        }
        HardwareLog.log("power: power-source notifications registered (status 0)")
        q.async { [weak self] in self?.deliver(generation: gen) }
        return true
    }

    private func stopOnQueue() {
        locked { generation += 1 }
        if let o = lowPowerObserver { NotificationCenter.default.removeObserver(o); lowPowerObserver = nil }
        guard token != NOTIFY_TOKEN_INVALID else { return }
        let status = notify_cancel(token)
        token = NOTIFY_TOKEN_INVALID
        HardwareLog.log("power: power-source notifications cancelled (status \(status))")
    }

    private func deliver(generation gen: Int) {
        guard let cb = locked({ generation == gen ? _onChange : nil }) else { return }
        cb(Self.snapshot())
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

extension PowerSourceMonitor: @unchecked Sendable {}
