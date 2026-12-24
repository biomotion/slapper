// SPUKit.swift — shared helpers for the Apple SPU IMU (accelerometer / gyroscope) on Apple Silicon
// MacBooks (verified on MacBook Air Mac17,3, M5, macOS 27.0.1).
//
// Registry layout on macOS 27:  AppleSPUHIDDevice -> IOHIDInterface -> AppleSPUHIDDriver
//   * The *driver* node holds the wake/rate properties (SensorPropertyReportingState,
//     SensorPropertyPowerState, ReportInterval).  Matched globally by class + usage pair.
//   * The *device* node is what IOHIDDeviceCreate/Open reads reports from.
//
// Only accel (0xFF00/3) and gyro (0xFF00/9) are ever written.  Every kern_return_t is surfaced.
import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

public enum SPU {
    public static let vendorPage = 0xFF00
    public static let accel = 3
    public static let gyro = 9
    public static let reportLength = 22
    public static let q16 = 65536.0
    /// The only usages this kit will ever write to.
    public static let writableUsages: Set<Int> = [accel, gyro]

    public static let keyReporting = "SensorPropertyReportingState"
    public static let keyPower = "SensorPropertyPowerState"
    public static let keyInterval = "ReportInterval"
}

// MARK: - formatting

public func hex(_ r: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: r)) }

public func ioReturnName(_ r: Int32) -> String {
    switch UInt32(bitPattern: r) {
    case 0: return "kIOReturnSuccess"
    case 0xE00002C1: return "kIOReturnNotPrivileged"
    case 0xE00002E2: return "kIOReturnNotPermitted"
    case 0xE00002C7: return "kIOReturnUnsupported"
    case 0xE00002C5: return "kIOReturnExclusiveAccess"
    case 0xE00002C2: return "kIOReturnBadArgument"
    case 0xE00002F0: return "kIOReturnNotFound"
    case 0xE00002BC: return "kIOReturnError"
    case 0xE00002D8: return "kIOReturnNotReady"
    case 0xE00002CD: return "kIOReturnNotOpen"
    default: return "?"
    }
}

public func rc(_ r: Int32) -> String { "\(hex(r)) (\(ioReturnName(r)))" }

public func hexBytes(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
    (0..<n).map { String(format: "%02x", p[$0]) }.joined(separator: " ")
}

// MARK: - time

public let machTickNs: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return Double(tb.numer) / Double(tb.denom)
}()

// MARK: - registry access

public func regProp(_ e: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

public func regInt(_ e: io_registry_entry_t, _ key: String) -> Int? { (regProp(e, key) as? NSNumber)?.intValue }

public func regString(_ e: io_registry_entry_t, _ key: String) -> String? { regProp(e, key) as? String }

public func registryID(_ e: io_registry_entry_t) -> UInt64 {
    var id: UInt64 = 0
    IORegistryEntryGetRegistryEntryID(e, &id)
    return id
}

/// Calls `body` for each service of `className`; the service is released after `body` returns.
/// `body` returns true to stop iterating.
public func forEachService(_ className: String, _ body: (io_service_t) -> Bool) -> kern_return_t {
    var it: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &it)
    guard kr == KERN_SUCCESS else { return kr }
    defer { IOObjectRelease(it) }
    while true {
        let s = IOIteratorNext(it)
        if s == 0 { break }
        let stop = body(s)
        IOObjectRelease(s)
        if stop { break }
    }
    return KERN_SUCCESS
}

/// Returns a retained service of `className` with PrimaryUsagePage 0xFF00 and the given usage (caller releases).
public func findSPU(_ className: String, usage: Int) -> io_service_t? {
    var found: io_service_t?
    let kr = forEachService(className) { s in
        guard regInt(s, "PrimaryUsagePage") == SPU.vendorPage, regInt(s, "PrimaryUsage") == usage else { return false }
        IOObjectRetain(s)
        found = s
        return true
    }
    if kr != KERN_SUCCESS { fputs("IOServiceGetMatchingServices(\(className)) -> \(rc(kr))\n", stderr) }
    return found
}

public struct DriverState: CustomStringConvertible, Equatable {
    public var reportInterval: Int?
    public var reportingState: Int?
    public var powerState: Int?
    public var numEvents: Int?
    public var description: String {
        func f(_ v: Int?) -> String { v.map(String.init) ?? "absent" }
        return "ReportInterval=\(f(reportInterval)) ReportingState=\(f(reportingState)) PowerState=\(f(powerState)) _num_events=\(f(numEvents))"
    }
}

public func readDriverState(usage: Int) -> DriverState? {
    guard let d = findSPU("AppleSPUHIDDriver", usage: usage) else { return nil }
    defer { IOObjectRelease(d) }
    let dbg = regProp(d, "DebugState") as? [String: Any]
    return DriverState(reportInterval: regInt(d, SPU.keyInterval),
                       reportingState: regInt(d, SPU.keyReporting),
                       powerState: regInt(d, SPU.keyPower),
                       numEvents: (dbg?["_num_events"] as? NSNumber)?.intValue)
}

public struct WriteResult: CustomStringConvertible {
    public var results: [(key: String, value: Int32, kr: kern_return_t)] = []
    public var allOK: Bool { !results.isEmpty && results.allSatisfy { $0.kr == KERN_SUCCESS } }
    public var description: String {
        results.map { "\($0.key)=\($0.value) -> \(rc($0.kr))" }.joined(separator: ", ")
    }
}

/// Writes the three wake keys to the accel/gyro AppleSPUHIDDriver ONLY (refuses any other usage).
/// Each value is a CFNumber kCFNumberSInt32Type.
public func writeDriver(usage: Int, reporting: Int32, power: Int32, intervalUS: Int32) -> WriteResult {
    var out = WriteResult()
    precondition(SPU.writableUsages.contains(usage), "refusing to write to usage \(usage)")
    guard let d = findSPU("AppleSPUHIDDriver", usage: usage) else {
        out.results.append((key: "<driver not found>", value: 0, kr: kIOReturnNotFound)); return out
    }
    defer { IOObjectRelease(d) }
    // Defence in depth: re-check identity of the node right before writing.
    guard regInt(d, "PrimaryUsagePage") == SPU.vendorPage, regInt(d, "PrimaryUsage") == usage,
          regString(d, "Transport") == "SPU" else {
        out.results.append((key: "<identity check failed>", value: 0, kr: kIOReturnBadArgument)); return out
    }
    for (k, v) in [(SPU.keyReporting, reporting), (SPU.keyPower, power), (SPU.keyInterval, intervalUS)] {
        let kr = IORegistryEntrySetCFProperty(d, k as CFString, NSNumber(value: v))
        out.results.append((key: k, value: v, kr: kr))
    }
    return out
}

public func wake(usage: Int, intervalUS: Int32) -> WriteResult {
    writeDriver(usage: usage, reporting: 1, power: 1, intervalUS: intervalUS)
}

/// Puts the driver back to the boot default (sensor off).  On macOS 27.0.1 the boot state is
/// ReportInterval=0 with the two SensorProperty* keys absent; writing 0/0/0 is the closest equivalent.
public func sleepSensor(usage: Int) -> WriteResult {
    writeDriver(usage: usage, reporting: 0, power: 0, intervalUS: 0)
}

// MARK: - TCC

public func listenEventAccess() -> String {
    let a = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
    switch a {
    case kIOHIDAccessTypeGranted: return "Granted(0)"
    case kIOHIDAccessTypeDenied: return "Denied(1)"
    case kIOHIDAccessTypeUnknown: return "Unknown(2)"
    default: return "raw(\(a.rawValue))"
    }
}

// MARK: - report decoding

public struct IMUSample {
    public var t: UInt64          // mach ticks (kernel timestamp from the callback)
    public var x, y, z: Double    // g (accel) or deg/s (gyro)
}

@inline(__always)
public func decodeQ16(_ p: UnsafePointer<UInt8>, _ off: Int) -> Double {
    let raw = UnsafeRawPointer(p).loadUnaligned(fromByteOffset: off, as: Int32.self)
    return Double(Int32(littleEndian: raw)) / SPU.q16
}

// MARK: - streaming reader (IOKit, dispatch queue)

/// Opens the SPU device (never seized) and delivers every input report on `queue`.
public final class SPUReader {
    public typealias Handler = (_ report: UnsafePointer<UInt8>, _ length: Int, _ timestamp: UInt64) -> Void
    public let usage: Int
    public private(set) var device: IOHIDDevice?
    public private(set) var openResult: IOReturn = kIOReturnNotOpen
    public var onReport: Handler?
    private let bufferSize = 256
    private let buffer: UnsafeMutablePointer<UInt8>
    private let queue: DispatchQueue
    private let cancelled = DispatchSemaphore(value: 0)

    public init(usage: Int, queue: DispatchQueue) {
        self.usage = usage
        self.queue = queue
        buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        buffer.initialize(repeating: 0, count: bufferSize)
    }

    deinit { buffer.deallocate() }

    /// Returns the IOHIDDeviceOpen result (kIOReturnNotFound if the device is absent).
    @discardableResult
    public func start() -> IOReturn {
        guard let svc = findSPU("AppleSPUHIDDevice", usage: usage) else { openResult = kIOReturnNotFound; return openResult }
        defer { IOObjectRelease(svc) }
        guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, svc) else { openResult = kIOReturnNoResources; return openResult }
        openResult = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))   // never kIOHIDOptionsTypeSeizeDevice
        guard openResult == kIOReturnSuccess else { return openResult }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, buffer, bufferSize, { ctx, result, _, _, _, report, length, ts in
            guard let ctx, result == kIOReturnSuccess else { return }
            let me = Unmanaged<SPUReader>.fromOpaque(ctx).takeUnretainedValue()
            me.onReport?(UnsafePointer(report), length, ts)
        }, ctx)
        IOHIDDeviceSetDispatchQueue(dev, queue)
        let sem = cancelled
        IOHIDDeviceSetCancelHandler(dev) { sem.signal() }
        IOHIDDeviceActivate(dev)
        device = dev
        return openResult
    }

    /// Cancels delivery, waits for the cancel handler, closes the device. Returns the close result.
    @discardableResult
    public func stop() -> IOReturn {
        guard let dev = device else { return kIOReturnNotOpen }
        IOHIDDeviceCancel(dev)
        _ = cancelled.wait(timeout: .now() + 2)
        let r = IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        device = nil
        return r
    }
}
