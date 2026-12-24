// AccelDriver.swift — IORegistry access for the SPU accelerometer (ported from probe-kit/accel/SPUKit.swift).
// Wake-up and report layout after olvvier/ and taigrr/apple-silicon-accelerometer (THIRD_PARTY_NOTICES.md).
//
// Registry layout on macOS 27:  AppleSPUHIDDevice -> IOHIDInterface -> AppleSPUHIDDriver
//   * the *driver* node holds the wake keys (on 27.0.1 only ReportInterval has an effect: nonzero
//     starts the sensor, 0 stops it; the state is global, last-writer-wins, and outlives our process);
//   * the *device* node is what IOHIDDeviceCreate/Open reads reports from.
// Both are matched globally by class + PrimaryUsagePage 0xFF00 / PrimaryUsage 3.
//
// Write scope (enforced in `write`): ONLY SensorPropertyReportingState, SensorPropertyPowerState and
// ReportInterval, ONLY on the accel AppleSPUHIDDriver. Every kern_return_t is returned to the caller.
// ioreg never reflects these writes; DebugState._num_events (≈800/s, reset on each 0 -> nonzero start)
// is the liveness signal.
import Foundation
import IOKit
import IOKit.hid
import SlapCore

public enum SPU {
    public static let vendorPage = 0xFF00
    public static let accelUsage = 3
    public static let reportLength = 22
    public static let q16 = 65536.0
    public static let driverClass = "AppleSPUHIDDriver"
    public static let deviceClass = "AppleSPUHIDDevice"
    public static let keyReporting = "SensorPropertyReportingState"
    public static let keyPower = "SensorPropertyPowerState"
    public static let keyInterval = "ReportInterval"
    /// The only keys this module ever writes (and only on the accel driver).
    static let writableKeys: Set<String> = [keyReporting, keyPower, keyInterval]
    /// Intervals (µs) the SPU supports: 800/400/200/100/50 Hz. Bytes 0-1 count 1250 µs base ticks.
    public static let standardIntervals: [Int32] = [1250, 2500, 5000, 10000, 20000]
    public static let baseTickUS = 1250.0

    /// Nominal report rate for an interval (the SPU clamps anything below 1250 µs to 800 Hz).
    public static func nominalRate(intervalUS: Int32) -> Double {
        guard intervalUS > 0 else { return 0 }
        return 1e6 / max(Double(intervalUS), baseTickUS)
    }

    /// Expected seq advance per report: interval / 1250 µs (1 at 800 Hz, 8 at 100 Hz).
    public static func seqStep(intervalUS: Int32) -> Int {
        max(1, Int((Double(intervalUS) / baseTickUS).rounded()))
    }
}

// MARK: - kern_return formatting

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
    case 0xE00002BE: return "kIOReturnNoResources"
    case 0xE00002D8: return "kIOReturnNotReady"
    case 0xE00002CD: return "kIOReturnNotOpen"
    case 0xE00002EB: return "kIOReturnAborted"
    default: return "?"
    }
}

/// "0x00000000 (kIOReturnSuccess)"
public func describeIOReturn(_ r: Int32) -> String {
    String(format: "0x%08x (%@)", UInt32(bitPattern: r), ioReturnName(r))
}

// MARK: - registry access (internal)

enum Registry {
    static func prop(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func int(_ e: io_registry_entry_t, _ key: String) -> Int? { (prop(e, key) as? NSNumber)?.intValue }

    static func string(_ e: io_registry_entry_t, _ key: String) -> String? { prop(e, key) as? String }

    static func entryID(_ e: io_registry_entry_t) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(e, &id)
        return id
    }

    /// Returns a retained service of `className` with PrimaryUsagePage 0xFF00 and `usage` (caller releases).
    static func findSPU(_ className: String, usage: Int) -> io_service_t? {
        var it: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &it)
        guard kr == KERN_SUCCESS else {
            HardwareLog.log("IOServiceGetMatchingServices(\(className)) -> \(describeIOReturn(kr))")
            return nil
        }
        defer { IOObjectRelease(it) }
        while true {
            let s = IOIteratorNext(it)
            if s == 0 { return nil }
            if int(s, "PrimaryUsagePage") == SPU.vendorPage, int(s, "PrimaryUsage") == usage { return s }
            IOObjectRelease(s)
        }
    }
}

// MARK: - public types

public struct AccelDriverState: Sendable, Equatable, CustomStringConvertible {
    public var driverID: UInt64
    /// Registry value; on macOS 27 it does NOT reflect writes (stays 0 while streaming).
    public var reportInterval: Int?
    public var reportingState: Int?
    public var powerState: Int?
    /// DebugState._num_events: rises ≈800/s while streaming, resets to 0 on each 0 -> nonzero start.
    public var numEvents: Int?
    /// AppleSPUHIDDevice registry ID (nil if the device node was not found).
    public var deviceID: UInt64?

    public var description: String {
        func f(_ v: Int?) -> String { v.map(String.init) ?? "absent" }
        return String(format: "driver 0x%llx: ReportInterval=%@ ReportingState=%@ PowerState=%@ _num_events=%@; device %@",
                      driverID, f(reportInterval), f(reportingState), f(powerState), f(numEvents),
                      deviceID.map { String(format: "0x%llx", $0) } ?? "not found")
    }
}

public struct SPUWriteResult: Sendable, CustomStringConvertible {
    public struct Entry: Sendable {
        public var key: String
        public var value: Int32
        public var kr: Int32
    }
    public var entries: [Entry] = []
    public var allOK: Bool { !entries.isEmpty && entries.allSatisfy { $0.kr == KERN_SUCCESS } }
    public var description: String {
        entries.map { "\($0.key)=\($0.value) -> \(describeIOReturn($0.kr))" }.joined(separator: ", ")
    }
}

// MARK: - the accel driver

public enum AccelDriver {
    public static func readState() -> AccelDriverState? {
        guard let d = Registry.findSPU(SPU.driverClass, usage: SPU.accelUsage) else { return nil }
        defer { IOObjectRelease(d) }
        let dbg = Registry.prop(d, "DebugState") as? [String: Any]
        var deviceID: UInt64?
        if let dev = Registry.findSPU(SPU.deviceClass, usage: SPU.accelUsage) {
            deviceID = Registry.entryID(dev)
            IOObjectRelease(dev)
        }
        return AccelDriverState(driverID: Registry.entryID(d),
                                reportInterval: Registry.int(d, SPU.keyInterval),
                                reportingState: Registry.int(d, SPU.keyReporting),
                                powerState: Registry.int(d, SPU.keyPower),
                                numEvents: (dbg?["_num_events"] as? NSNumber)?.intValue,
                                deviceID: deviceID)
    }

    /// DebugState._num_events of the accel driver (nil if unreadable).
    public static func numEvents() -> Int? {
        guard let d = Registry.findSPU(SPU.driverClass, usage: SPU.accelUsage) else { return nil }
        defer { IOObjectRelease(d) }
        return ((Registry.prop(d, "DebugState") as? [String: Any])?["_num_events"] as? NSNumber)?.intValue
    }

    /// Events/s the accel currently produces (any client), from the _num_events delta over `window`.
    /// Blocks for `window` (twice if the counter reset inside the first window).
    public static func measuredStreamingRate(window: Double = 0.4) -> Double {
        for attempt in 0..<2 {
            guard let a = numEvents() else { return 0 }
            let t0 = MonotonicClock.now()
            Thread.sleep(forTimeInterval: window)
            guard let b = numEvents() else { return 0 }
            let dt = max(MonotonicClock.now() - t0, 1e-3)
            if b >= a { return Double(b - a) / dt }
            // The counter reset to 0 inside the window (someone restarted the sensor): measure again;
            // on a second reset report the events counted since it as a lower bound.
            if attempt == 1 { return Double(b) / dt }
        }
        return 0
    }

    /// Maps a measured rate to the nearest standard interval (log distance); 0 when not streaming (< 5 Hz).
    public static func nearestStandardInterval(rateHz: Double) -> Int32 {
        guard rateHz.isFinite, rateHz >= 5 else { return 0 }
        return SPU.standardIntervals.min {
            abs(log(rateHz / SPU.nominalRate(intervalUS: $0))) < abs(log(rateHz / SPU.nominalRate(intervalUS: $1)))
        }!
    }

    /// Starts (or re-asserts) the sensor: ReportingState=1, PowerState=1, ReportInterval=intervalUS.
    public static func wake(intervalUS: Int32) -> SPUWriteResult {
        precondition(intervalUS > 0, "wake needs a nonzero interval")
        return write([(SPU.keyReporting, 1), (SPU.keyPower, 1), (SPU.keyInterval, intervalUS)])
    }

    /// Changes only ReportInterval (live rate change; 0 stops the sensor).
    public static func setInterval(_ intervalUS: Int32) -> SPUWriteResult {
        write([(SPU.keyInterval, intervalUS)])
    }

    /// Emergency off switch / boot default: 0/0/0.
    public static func turnOff() -> SPUWriteResult {
        write([(SPU.keyReporting, 0), (SPU.keyPower, 0), (SPU.keyInterval, 0)])
    }

    /// Puts back what was found: ReportInterval=intervalUS if another client was streaming, else 0/0/0.
    public static func restore(intervalUS: Int32) -> SPUWriteResult {
        intervalUS > 0 ? setInterval(intervalUS) : turnOff()
    }

    /// The single write gate. Refuses any key outside the wake set and any node that is not the accel
    /// AppleSPUHIDDriver (identity re-checked right before writing). Values are CFNumber SInt32.
    static func write(_ pairs: [(key: String, value: Int32)]) -> SPUWriteResult {
        let usage = SPU.accelUsage
        precondition(usage == 3, "refusing to write to usage \(usage)")
        for p in pairs {
            precondition(SPU.writableKeys.contains(p.key), "refusing to write key \(p.key)")
            precondition(p.value >= 0, "refusing negative value for \(p.key)")
        }
        var out = SPUWriteResult()
        guard let d = Registry.findSPU(SPU.driverClass, usage: usage) else {
            out.entries.append(.init(key: "<accel driver not found>", value: 0, kr: kIOReturnNotFound))
            return out
        }
        defer { IOObjectRelease(d) }
        guard IOObjectConformsTo(d, SPU.driverClass) != 0,
              Registry.int(d, "PrimaryUsagePage") == SPU.vendorPage,
              Registry.int(d, "PrimaryUsage") == usage,
              Registry.string(d, "Transport") == "SPU" else {
            out.entries.append(.init(key: "<identity check failed>", value: 0, kr: kIOReturnBadArgument))
            return out
        }
        for p in pairs {
            let kr = IORegistryEntrySetCFProperty(d, p.key as CFString, NSNumber(value: p.value))
            out.entries.append(.init(key: p.key, value: p.value, kr: kr))
        }
        return out
    }
}

// MARK: - report decoding

/// One decoded 22-byte SPU report: u16 seq @0, Int32 LE Q16 x/y/z @6/10/14 (g), Q16 temperature @18 (°C).
public struct SPUReport: Sendable, Equatable {
    public var seq: UInt16
    public var x: Double
    public var y: Double
    public var z: Double
    public var temperatureC: Double
    /// MonotonicClock seconds of the kernel report timestamp.
    public var t: Double

    public var magnitude: Double { (x * x + y * y + z * z).squareRoot() }

    @inline(__always)
    static func q16(_ p: UnsafePointer<UInt8>, _ off: Int) -> Double {
        let raw = UnsafeRawPointer(p).loadUnaligned(fromByteOffset: off, as: Int32.self)
        return Double(Int32(littleEndian: raw)) / SPU.q16
    }

    /// nil unless `length` == 22.
    public static func decode(_ p: UnsafePointer<UInt8>, length: Int, timestamp: UInt64) -> SPUReport? {
        guard length == SPU.reportLength else { return nil }
        return SPUReport(seq: UInt16(p[0]) | UInt16(p[1]) << 8,
                         x: q16(p, 6), y: q16(p, 10), z: q16(p, 14),
                         temperatureC: q16(p, 18),
                         t: MonotonicClock.seconds(fromTicks: timestamp))
    }
}
