// USBDeviceMonitor.swift — IOUSBHostDevice attach/detach (USB Moaner).
//
// Registry reads and notifications only — never open a USB user client. Port of probe-kit/usb/usb-watch
// (USBWatcher.swift), with the verify:usb corrections:
//   - one IONotificationPort on the private serial queue; register kIOFirstMatchNotification and
//     kIOTerminatedNotification on IOServiceMatching("IOUSBHostDevice") (NOT also IOUSBDevice: superclass)
//     inside queue.sync and drain both iterators immediately (= baseline + arming)
//   - never keep io_service_t: store the 64-bit entry ID, IOObjectRelease everything from the iterators
//   - read idVendor, idProduct, "kUSBSerialNumberString" (fallback "USB Serial Number"), product/vendor names
//     (new + legacy keys), locationID (missing → nil, never 0), bDeviceClass, USBPortType (1/2 ignored)
//   - enrich (interfaces, HID usages) after the burst quiet window; a failed lookup keeps the cached values
//   - a cheap periodic re-drain + presence check recovers from a missed terminate
//
// Threading: IOKit callbacks, the re-drain timer and onEvent run on `queue`. start() / stop() / revalidate()
// are synchronous and may be called from any thread, including `queue` itself. `present`, `enrich`,
// `categorizer` and `onEvent` are thread-safe.
import Foundation
import IOKit
import IOKit.usb
import SlapCore

public struct USBRawEvent: Sendable, Equatable {
    public var edge: USBEdge
    public var device: USBDeviceInfo
    /// MonotonicClock seconds of the callback.
    public var t: Double
    public init(edge: USBEdge, device: USBDeviceInfo, t: Double) { self.edge = edge; self.device = device; self.t = t }
}

/// Context handed to IOKit: holds the monitor weakly so a late callback can never touch a freed object.
private final class USBCallbackBox {
    weak var monitor: USBDeviceMonitor?
    init(_ monitor: USBDeviceMonitor) { self.monitor = monitor }
}

private let usbNotificationCallback: IOServiceMatchingCallback = { ref, iterator in
    guard let ref else { return }
    Unmanaged<USBCallbackBox>.fromOpaque(ref).takeUnretainedValue().monitor?.handleNotification(iterator)
}

public final class USBDeviceMonitor {
    /// The only class matched (IOUSBDevice is its superclass: matching both returns the same objects twice).
    static let matchClass = "IOUSBHostDevice"
    /// USBPortType values that are never reported: 1 captive, 2 internal.
    static let ignoredPortTypes: Set<Int> = [1, 2]
    /// Period of the re-drain + presence check (seconds).
    static let revalidateInterval: Double = 30

    private let q: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let lock = NSLock()

    // lock-protected (readable from any thread)
    private var _onEvent: ((USBRawEvent) -> Void)?
    private var _categorizer: (USBDeviceInfo) -> USBDeviceCategory? = { USBCategorizer.categorize($0) }
    private var _devices: [UInt64: USBDeviceInfo] = [:]
    private var _order: [UInt64] = []

    // queue-confined
    private var port: IONotificationPortRef?
    private var matchIterator: io_iterator_t = 0
    private var terminateIterator: io_iterator_t = 0
    private var box: Unmanaged<USBCallbackBox>?
    private var timer: DispatchSourceTimer?

    public init() {
        q = DispatchQueue(label: "com.biomotion.slapper.usb", qos: .userInitiated)
        q.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// The monitor's serial queue (callbacks and enrichment run here).
    public var queue: DispatchQueue { q }

    public var onEvent: ((USBRawEvent) -> Void)? {
        get { locked { _onEvent } }
        set { locked { _onEvent = newValue } }
    }

    /// Classifies a device in `enrich` (default: SlapCore's USBCategorizer; replaceable, e.g. in tests).
    public var categorizer: (USBDeviceInfo) -> USBDeviceCategory? {
        get { locked { _categorizer } }
        set { locked { _categorizer = newValue } }
    }

    /// Registers and drains; returns the baseline (already attached devices: never an event). Baseline devices
    /// carry their interfaces and HID usages (already enumerated) but no category: call `enrich` for that.
    /// Calling it again while running returns the current `present` list.
    @discardableResult
    public func start() -> [USBDeviceInfo] {
        onQueue { startOnQueue() }
    }

    public func stop() {
        onQueue { stopOnQueue() }
    }

    /// Re-drains both iterators and drops (with a .detached event) cached devices whose registry entry is gone.
    /// Also runs every `revalidateInterval` seconds; the app may call it after a system wake.
    public func revalidate() {
        onQueue { revalidateOnQueue() }
    }

    /// Re-reads interfaces / HID usages of a present device (by entry ID) and categorises it; returns the
    /// input unchanged if the device is gone.
    public func enrich(_ device: USBDeviceInfo) -> USBDeviceInfo {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(device.entryID))
        guard service != IO_OBJECT_NULL else { return device }
        defer { IOObjectRelease(service) }
        let subtree = USBRegistry.subtree(of: service)
        var d = Self.merging(device, interfaces: subtree.interfaces, hidUsages: subtree.hidUsages)
        d.category = categorizer(d)
        locked {
            if var cached = _devices[d.entryID] {
                cached.interfaces = d.interfaces
                cached.hidUsages = d.hidUsages
                cached.category = d.category
                _devices[d.entryID] = cached
            }
        }
        return d
    }

    /// Devices currently attached (cached identities), in arrival order. Empty while stopped.
    public var present: [USBDeviceInfo] {
        locked { _order.compactMap { _devices[$0] } }
    }

    /// Physical port labels by xHCI bus from the device tree ("左前 USB-C", "左後 USB-C"); empty if unknown.
    public static func portLabels() -> [Int: String] {
        USBPortMap.labels(controllers: USBPortMap.readControllers(), ports: USBPortMap.readPorts())
    }

    /// Pure parsing of an IOUSBHostDevice property dictionary (unit-tested with recorded dictionaries).
    /// Nil when idVendor or idProduct is missing (not a USB device dictionary).
    public static func deviceInfo(entryID: UInt64, properties: [String: Any]) -> USBDeviceInfo? {
        guard let vid = USBRegistry.integer(properties["idVendor"]),
              let pid = USBRegistry.integer(properties["idProduct"]) else { return nil }
        let location = USBRegistry.integer64(properties["locationID"]).map { UInt32(truncatingIfNeeded: $0) }
        return USBDeviceInfo(
            entryID: entryID,
            vendorID: Int(UInt16(truncatingIfNeeded: vid)),
            productID: Int(UInt16(truncatingIfNeeded: pid)),
            serial: USBRegistry.firstString(properties, "kUSBSerialNumberString", "USB Serial Number"),
            productName: USBRegistry.firstString(properties, "kUSBProductString", "USB Product Name"),
            vendorName: USBRegistry.firstString(properties, "kUSBVendorString", "USB Vendor Name"),
            locationID: location,
            deviceClass: USBRegistry.integer(properties["bDeviceClass"]).map { Int(UInt8(truncatingIfNeeded: $0)) } ?? 0,
            portType: USBRegistry.integer(properties["USBPortType"]))
    }

    /// Enrichment merge: a fresh, non-empty read replaces the cache; an empty read never erases cached values
    /// (interfaces disappear first while a device terminates).
    static func merging(_ device: USBDeviceInfo, interfaces: [USBInterfaceTriple], hidUsages: [USBHIDUsage]) -> USBDeviceInfo {
        var d = device
        if !interfaces.isEmpty || d.interfaces.isEmpty { d.interfaces = interfaces }
        if !hidUsages.isEmpty || d.hidUsages.isEmpty { d.hidUsages = hidUsages }
        return d
    }

    /// Whether the monitor reports this device at all.
    static func isReported(_ device: USBDeviceInfo) -> Bool {
        device.portType.map { !ignoredPortTypes.contains($0) } ?? true
    }

    // MARK: - Queue-confined

    private func startOnQueue() -> [USBDeviceInfo] {
        if port != nil { return present }
        guard let p = IONotificationPortCreate(kIOMainPortDefault) else {
            HardwareLog.log("usb: IONotificationPortCreate failed")
            return []
        }
        IONotificationPortSetDispatchQueue(p, q)
        let b = Unmanaged.passRetained(USBCallbackBox(self))
        // Terminated first: a device that goes away between the two registrations is still seen leaving.
        var term: io_iterator_t = 0
        let krTerm = IOServiceAddMatchingNotification(p, kIOTerminatedNotification, IOServiceMatching(Self.matchClass),
                                                      usbNotificationCallback, b.toOpaque(), &term)
        var match: io_iterator_t = 0
        let krMatch = krTerm == KERN_SUCCESS
            ? IOServiceAddMatchingNotification(p, kIOFirstMatchNotification, IOServiceMatching(Self.matchClass),
                                               usbNotificationCallback, b.toOpaque(), &match)
            : KERN_FAILURE
        guard krTerm == KERN_SUCCESS, krMatch == KERN_SUCCESS else {
            HardwareLog.log("usb: IOServiceAddMatchingNotification terminated -> \(describeIOReturn(krTerm)), "
                            + "firstMatch -> \(describeIOReturn(krMatch))")
            if term != 0 { IOObjectRelease(term) }
            if match != 0 { IOObjectRelease(match) }
            IONotificationPortDestroy(p)
            q.async { b.release() }
            return []
        }
        port = p
        box = b
        matchIterator = match
        terminateIterator = term
        locked { _devices = [:]; _order = [] }
        drainMatched(match, baseline: true)       // baseline AND arming
        drainTerminated(term, baseline: true)     // arming
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + Self.revalidateInterval, repeating: Self.revalidateInterval, leeway: .seconds(3))
        t.setEventHandler { [weak self] in self?.revalidateOnQueue() }
        t.resume()
        timer = t
        let baseline = present
        HardwareLog.log("usb: monitor armed (IOUSBHostDevice first-match + terminated); baseline \(baseline.count) device(s)")
        return baseline
    }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        if matchIterator != 0 { IOObjectRelease(matchIterator); matchIterator = 0 }
        if terminateIterator != 0 { IOObjectRelease(terminateIterator); terminateIterator = 0 }
        guard let p = port else { return }
        IONotificationPortDestroy(p)
        port = nil
        // Callbacks already queued behind us find `port == nil`; release the context after them.
        if let b = box { q.async { b.release() } }
        box = nil
        locked { _devices = [:]; _order = [] }
        HardwareLog.log("usb: monitor stopped")
    }

    private func revalidateOnQueue() {
        guard port != nil else { return }
        drainMatched(matchIterator, baseline: false)
        drainTerminated(terminateIterator, baseline: false)
        guard port != nil else { return }
        let now = MonotonicClock.now()
        for device in present where !USBRegistry.exists(entryID: device.entryID) {
            guard port != nil, let gone = remove(device.entryID) else { continue }
            HardwareLog.log("usb: missed terminate recovered — " + Self.brief(gone))
            emit(.detached, gone, t: now)
        }
    }

    fileprivate func handleNotification(_ iterator: io_iterator_t) {
        guard port != nil else { return }
        if iterator == matchIterator {
            drainMatched(iterator, baseline: false)
        } else if iterator == terminateIterator {
            drainTerminated(iterator, baseline: false)
        }
    }

    private func drainMatched(_ iterator: io_iterator_t, baseline: Bool) {
        guard iterator != 0 else { return }
        while true {
            let service = IOIteratorNext(iterator)
            if service == IO_OBJECT_NULL { break }
            attached(service, baseline: baseline)
            IOObjectRelease(service)
            if port == nil { break }        // onEvent called stop(): the iterator is already released
        }
    }

    private func drainTerminated(_ iterator: io_iterator_t, baseline: Bool) {
        guard iterator != 0 else { return }
        while true {
            let service = IOIteratorNext(iterator)
            if service == IO_OBJECT_NULL { break }
            let id = USBRegistry.entryID(service)
            IOObjectRelease(service)
            guard id != 0, let gone = remove(id) else { continue }   // ignored or never seen
            guard !baseline else { continue }
            HardwareLog.log("usb: detach " + Self.brief(gone))
            emit(.detached, gone, t: MonotonicClock.now())
            if port == nil { break }        // onEvent called stop()
        }
    }

    private func attached(_ service: io_service_t, baseline: Bool) {
        let t = MonotonicClock.now()
        let id = USBRegistry.entryID(service)
        guard id != 0, !locked({ _devices[id] != nil }) else { return }   // re-drain duplicate
        guard let props = USBRegistry.properties(service),
              var info = Self.deviceInfo(entryID: id, properties: props) else {
            HardwareLog.log(String(format: "usb: entry 0x%llx has no idVendor/idProduct; ignored", id))
            return
        }
        guard Self.isReported(info) else {
            HardwareLog.log("usb: ignoring USBPortType=\(info.portType ?? -1) device " + Self.brief(info))
            return
        }
        if info.productName == nil, let name = USBRegistry.name(service), name != Self.matchClass {
            info.productName = name
        }
        // Interfaces usually appear tens of ms after first-match: complete for the baseline, often empty here.
        let subtree = USBRegistry.subtree(of: service)
        info.interfaces = subtree.interfaces
        info.hidUsages = subtree.hidUsages
        locked {
            _devices[id] = info
            _order.append(id)
        }
        guard !baseline else { return }
        HardwareLog.log("usb: attach " + Self.brief(info))
        emit(.attached, info, t: t)
    }

    private func remove(_ id: UInt64) -> USBDeviceInfo? {
        locked {
            guard let d = _devices.removeValue(forKey: id) else { return nil }
            _order.removeAll { $0 == id }
            return d
        }
    }

    private func emit(_ edge: USBEdge, _ device: USBDeviceInfo, t: Double) {
        onEvent?(USBRawEvent(edge: edge, device: device, t: t))
    }

    // MARK: - Helpers

    /// Decision-log form (no serial number).
    static func brief(_ d: USBDeviceInfo) -> String {
        String(format: "%04lX:%04lX \"%@\" loc=%@ class=0x%02lX", d.vendorID, d.productID, d.productName ?? "?",
               d.locationID.map { String(format: "0x%08X", $0) } ?? "nil", d.deviceClass)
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

extension USBDeviceMonitor: @unchecked Sendable {}
