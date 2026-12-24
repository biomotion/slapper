// LASCommon.swift - shared helpers for the lid-angle-sensor ("las") probes.
// Read-only: nothing in this file writes IORegistry properties.
//
// las = AppleSPUHIDDevice, VendorID 0x05AC, ProductID 0x8104, PrimaryUsagePage 0x20 (Sensor),
//       PrimaryUsage 0x8A (Device Orientation). Driver model "ma981" (MagAlpha magnetic angle encoder).

import Foundation
import IOKit
import IOKit.hid

// MARK: - Formatting

func hexIOReturn(_ r: IOReturn) -> String { String(format: "0x%08X", UInt32(bitPattern: r)) }
func hexKern(_ r: kern_return_t) -> String { String(format: "0x%08X", UInt32(bitPattern: r)) }
func hexBytes(_ b: [UInt8], _ n: Int? = nil) -> String {
    b.prefix(n ?? b.count).map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// Human name for IOReturn codes (values taken from the SDK's IOReturn.h: iokit_common_err(x) = 0xE0000000|x).
private let ioReturnNames: [UInt32: String] = [
    0x0000_0000: "kIOReturnSuccess", 0xE000_02BC: "kIOReturnError", 0xE000_02BD: "kIOReturnNoMemory",
    0xE000_02BE: "kIOReturnNoResources", 0xE000_02BF: "kIOReturnIPCError", 0xE000_02C0: "kIOReturnNoDevice",
    0xE000_02C1: "kIOReturnNotPrivileged", 0xE000_02C2: "kIOReturnBadArgument", 0xE000_02C5: "kIOReturnExclusiveAccess",
    0xE000_02C7: "kIOReturnUnsupported", 0xE000_02C9: "kIOReturnInternalError", 0xE000_02CA: "kIOReturnIOError",
    0xE000_02CD: "kIOReturnNotOpen", 0xE000_02CE: "kIOReturnNotReadable", 0xE000_02CF: "kIOReturnNotWritable",
    0xE000_02D5: "kIOReturnBusy", 0xE000_02D6: "kIOReturnTimeout", 0xE000_02D7: "kIOReturnOffline",
    0xE000_02D8: "kIOReturnNotReady", 0xE000_02D9: "kIOReturnNotAttached", 0xE000_02E1: "kIOReturnMessageTooLarge",
    0xE000_02E2: "kIOReturnNotPermitted", 0xE000_02E3: "kIOReturnNoPower", 0xE000_02E7: "kIOReturnUnderrun",
    0xE000_02E8: "kIOReturnOverrun", 0xE000_02E9: "kIOReturnDeviceError", 0xE000_02EB: "kIOReturnAborted",
    0xE000_02ED: "kIOReturnNotResponding", 0xE000_02F0: "kIOReturnNotFound",
]
func ioReturnName(_ r: IOReturn) -> String { ioReturnNames[UInt32(bitPattern: r)] ?? "?" }
func rstr(_ r: IOReturn) -> String { "\(hexIOReturn(r)) (\(ioReturnName(r)))" }

// MARK: - Monotonic time

let machTimebase: (numer: UInt32, denom: UInt32) = {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return (tb.numer, tb.denom)
}()
@inline(__always) func machToNs(_ t: UInt64) -> Double { Double(t) * Double(machTimebase.numer) / Double(machTimebase.denom) }
let processStartMach = mach_absolute_time()
/// Seconds since process start, monotonic (mach_absolute_time; does NOT advance during system sleep).
/// (Globals are lazily initialised in Swift: read the start value BEFORE sampling the clock.)
@inline(__always) func monoNow() -> Double { let s = processStartMach; return machToNs(mach_absolute_time() &- s) / 1e9 }
/// Seconds of CLOCK_MONOTONIC_RAW-like time that DOES include sleep (mach_continuous_time).
let processStartCont = mach_continuous_time()
@inline(__always) func contNow() -> Double { let s = processStartCont; return machToNs(mach_continuous_time() &- s) / 1e9 }

// MARK: - TCC (Input Monitoring) state

func listenAccessString() -> String {
    let a = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
    switch a {
    case kIOHIDAccessTypeGranted: return "Granted(0)"
    case kIOHIDAccessTypeDenied: return "Denied(1)"
    case kIOHIDAccessTypeUnknown: return "Unknown(2)"
    default: return "raw(\(a.rawValue))"
    }
}

// MARK: - Registry helpers (read-only)

func regProp(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}
func regInt(_ entry: io_registry_entry_t, _ key: String) -> Int? { (regProp(entry, key) as? NSNumber)?.intValue }
func regEntryID(_ entry: io_registry_entry_t) -> UInt64 {
    var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(entry, &id); return id
}

/// Finds the las AppleSPUHIDDevice service (caller releases). Matches on Primary usage, not on the name.
func findLASService(verbose: Bool = true) -> io_service_t {
    var it: io_iterator_t = 0
    let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDevice"), &it)
    if verbose { print("IOServiceGetMatchingServices(AppleSPUHIDDevice) kr=\(hexKern(kr))") }
    guard kr == KERN_SUCCESS else { return 0 }
    defer { IOObjectRelease(it) }
    var found: io_service_t = 0
    while case let s = IOIteratorNext(it), s != 0 {
        if found == 0, regInt(s, kIOHIDPrimaryUsagePageKey) == 0x20, regInt(s, kIOHIDPrimaryUsageKey) == 0x8A {
            found = s
        } else { IOObjectRelease(s) }
    }
    return found
}

/// The AppleSPUHIDDriver below the las device (las -> AppleSPUHIDDevice -> IOHIDInterface -> AppleSPUHIDDriver).
func findLASDriver() -> io_registry_entry_t {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleSPUHIDDriver"), &it) == KERN_SUCCESS
    else { return 0 }
    defer { IOObjectRelease(it) }
    var found: io_registry_entry_t = 0
    while case let s = IOIteratorNext(it), s != 0 {
        if found == 0, regInt(s, kIOHIDPrimaryUsagePageKey) == 0x20, regInt(s, kIOHIDPrimaryUsageKey) == 0x8A {
            found = s
        } else { IOObjectRelease(s) }
    }
    return found
}

func lasDriverSnapshot() -> String {
    let d = findLASDriver(); guard d != 0 else { return "las driver not found" }
    defer { IOObjectRelease(d) }
    let ri = regProp(d, "ReportInterval").map { "\($0)" } ?? "nil"
    let sr = regProp(d, "sensor_rates").map { "\"\($0)\"" } ?? "nil"
    let ds = (regProp(d, "DebugState") as? [String: Any]).map { dict in
        dict.keys.sorted().map { "\($0)=\(dict[$0]!)" }.joined(separator: ",")
    } ?? "nil"
    return "driver ReportInterval=\(ri) sensor_rates=\(sr) DebugState{\(ds)}"
}

// MARK: - Root domain (read-only)

func rootDomain() -> io_service_t { IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain")) }
func rootProp(_ key: String) -> Any? {
    let r = rootDomain(); defer { IOObjectRelease(r) }
    return regProp(r, key)
}
func clamshellClosed() -> Bool? { rootProp("AppleClamshellState") as? Bool }
func clamshellCausesSleep() -> Bool? { rootProp("AppleClamshellCausesSleep") as? Bool }
func systemCapabilities() -> UInt32? { (rootProp("System Capabilities") as? NSNumber)?.uint32Value }
func capsString(_ c: UInt32?) -> String {
    guard let c else { return "nil" }
    var f: [String] = []
    if c & 0x01 != 0 { f.append("CPU") }
    if c & 0x02 != 0 { f.append("Graphics") }
    if c & 0x04 != 0 { f.append("Audio") }
    if c & 0x08 != 0 { f.append("Network") }
    if c & 0x10 != 0 { f.append("AOT") }
    return "\(c)=0x\(String(c, radix: 16))[\(f.joined(separator: "|"))]"
}

// MARK: - Power message constants (iokit_common_msg/iokit_family_msg are macros Swift does not import)

enum PMMsg {
    static let canSystemSleep: UInt32     = 0xE000_0270   // kIOMessageCanSystemSleep (ack or cancel)
    static let systemWillSleep: UInt32    = 0xE000_0280   // kIOMessageSystemWillSleep (MUST ack, 30 s cap)
    static let systemWillNotSleep: UInt32 = 0xE000_0290   // kIOMessageSystemWillNotSleep (no ack)
    static let systemHasPoweredOn: UInt32 = 0xE000_0300   // kIOMessageSystemHasPoweredOn (no ack)
    static let systemWillRestart: UInt32  = 0xE000_0310   // kIOMessageSystemWillRestart
    static let systemWillPowerOn: UInt32  = 0xE000_0320   // kIOMessageSystemWillPowerOn (no ack)
    static let capabilityChange: UInt32   = 0xE000_0340   // kIOMessageSystemCapabilityChange (kernel only)
    static let clamshellChange: UInt32    = 0xE003_4100   // kIOPMMessageClamshellStateChange; arg bit0=closed, bit1=causesSleep
    static func name(_ m: UInt32) -> String {
        switch m {
        case canSystemSleep: return "CanSystemSleep"
        case systemWillSleep: return "SystemWillSleep"
        case systemWillNotSleep: return "SystemWillNotSleep"
        case systemHasPoweredOn: return "SystemHasPoweredOn"
        case systemWillRestart: return "SystemWillRestart"
        case systemWillPowerOn: return "SystemWillPowerOn"
        case capabilityChange: return "SystemCapabilityChange"
        case clamshellChange: return "ClamshellStateChange"
        case 0xE000_0250: return "ServiceIsAttemptingOpen?"
        default: return String(format: "msg_0x%08X", m)
        }
    }
}

// MARK: - las access

enum LASReport {
    /// Report 1: angle = (b1 | b2<<8) & 0x1FF, whole degrees (0 = closed).
    static func angle1(_ b: [UInt8], _ len: Int) -> Int? {
        guard len >= 3 else { return nil }
        return Int(UInt16(b[1]) | UInt16(b[2]) << 8) & 0x1FF
    }
    /// Report 7: little-endian value in bytes 1..<len, unit 0.01 degree (descriptor: 0..36000, exp -2).
    /// The descriptor declares 50 bits, but on Mac17,3 / macOS 27.0.1 GetReport returns len=5 (ID + 32-bit LE).
    static func angle7(_ b: [UInt8], _ len: Int) -> Double? {
        guard len >= 3 else { return nil }
        var v: UInt64 = 0
        for i in 0..<min(len - 1, 7) { v |= UInt64(b[1 + i]) << (8 * UInt64(i)) }
        v &= (1 << 50) - 1
        return Double(v) / 100.0
    }
}

/// Thin wrapper around an opened las IOHIDDevice. GetReport is a blocking IPC: call from one serial queue.
final class LASDevice {
    let device: IOHIDDevice
    var buf = [UInt8](repeating: 0, count: 8)
    init(device: IOHIDDevice) { self.device = device }

    struct Result { let ret: IOReturn; let len: Int; let bytes: [UInt8]; let ns: Double }

    @inline(__always) func get(_ type: IOHIDReportType, _ id: Int, size: Int = 8, fill: UInt8 = 0) -> Result {
        if buf.count != size { buf = [UInt8](repeating: fill, count: size) } else { for i in 0..<size { buf[i] = fill } }
        var len = CFIndex(size)
        let t0 = mach_absolute_time()
        let r = IOHIDDeviceGetReport(device, type, CFIndex(id), &buf, &len)
        let t1 = mach_absolute_time()
        return Result(ret: r, len: Int(len), bytes: buf, ns: machToNs(t1 &- t0))
    }

    /// Feature report 1 -> whole-degree angle (the method used by LidAngleSensor/Flytrap/bordeux).
    func readAngle() -> (angle: Int?, res: Result) {
        let r = get(kIOHIDReportTypeFeature, 1)
        return (r.ret == kIOReturnSuccess ? LASReport.angle1(r.bytes, r.len) : nil, r)
    }
}

func reportTypeName(_ t: IOHIDReportType) -> String {
    switch t {
    case kIOHIDReportTypeInput: return "Input"
    case kIOHIDReportTypeOutput: return "Output"
    case kIOHIDReportTypeFeature: return "Feature"
    default: return "type\(t.rawValue)"
    }
}

/// Opens las via IOHIDManager with Primary-usage matching (kIOHIDOptionsTypeNone, no seize).
/// The manager must be kept alive as long as the device is used.
func openLASviaManager(verbose: Bool = true) -> (IOHIDManager, LASDevice?) {
    let none = IOOptionBits(kIOHIDOptionsTypeNone)
    let mgr = IOHIDManagerCreate(kCFAllocatorDefault, none)
    let match: [String: Any] = [kIOHIDVendorIDKey: 0x05AC, kIOHIDProductIDKey: 0x8104,
                                kIOHIDPrimaryUsagePageKey: 0x20, kIOHIDPrimaryUsageKey: 0x8A]
    IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
    let r = IOHIDManagerOpen(mgr, none)
    if verbose { print("IOHIDManagerOpen(Primary 0x20/0x8A, VID/PID) -> \(rstr(r))") }
    guard r == kIOReturnSuccess, let set = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice> else { return (mgr, nil) }
    if verbose { print("IOHIDManagerCopyDevices count=\(set.count)") }
    for d in set {
        let l = LASDevice(device: d)
        if l.readAngle().angle != nil { return (mgr, l) }
    }
    return (mgr, nil)
}

// MARK: - Watchdog

/// Hard timeout: the process exits on its own no matter what.
func installWatchdog(seconds: Double, code: Int32 = 0, _ note: String = "") {
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
        print("[watchdog] \(seconds)s hard timeout reached \(note) -> exit(\(code))"); fflush(stdout); exit(code)
    }
}

// MARK: - Stats

func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return .nan }
    let s = xs.sorted(); let i = min(s.count - 1, max(0, Int((p / 100.0 * Double(s.count - 1)).rounded())))
    return s[i]
}
func mean(_ xs: [Double]) -> Double { xs.isEmpty ? .nan : xs.reduce(0, +) / Double(xs.count) }
