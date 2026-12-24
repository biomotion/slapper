// ProbeKit.swift - small helpers shared by the step*.swift probes (read-only IOKit access).
// Build each probe as:  swiftc -O -swift-version 5 -parse-as-library ProbeKit.swift stepN_xxx.swift -o stepN
import Foundation
import IOKit

// MARK: time / logging

private let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

/// Milliseconds since process start on the monotonic uptime clock (does not advance during sleep).
func nowMs() -> Double {
    let start = t0   // force the lazy global first, otherwise the first call would read a negative delta
    return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- start) / 1e6
}

func log(_ s: String) {
    print(String(format: "[%9.3f ms] ", nowMs()) + s)
    fflush(stdout)
}

func hex(_ v: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: v)) }
func hex(_ v: UInt32) -> String { String(format: "0x%08x", v) }

/// Every probe must exit on its own.
func armHardExit(after seconds: Double, code: Int32 = 0) {
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
        log("hard timeout \(seconds)s reached -> exit(\(code))")
        exit(code)
    }
}

// MARK: registry helpers

func prop(_ e: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}
func propInt(_ e: io_registry_entry_t, _ key: String) -> Int? { (prop(e, key) as? NSNumber)?.intValue }
func propBool(_ e: io_registry_entry_t, _ key: String) -> Bool? { (prop(e, key) as? NSNumber)?.boolValue }
func propString(_ e: io_registry_entry_t, _ key: String) -> String? {
    if let s = prop(e, key) as? String { return s }
    if let d = prop(e, key) as? Data { return String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) } // device-tree strings
    return nil
}
func firstString(_ e: io_registry_entry_t, _ keys: String...) -> String? {
    for k in keys { if let s = propString(e, k), !s.isEmpty { return s } }
    return nil
}
/// Little-endian UInt32 from a device-tree OSData property.
func propDataU32(_ e: io_registry_entry_t, _ key: String) -> UInt32? {
    guard let d = prop(e, key) as? Data, d.count >= 4 else { return nil }
    return d.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
}

func entryID(_ e: io_registry_entry_t) -> UInt64 {
    var id: UInt64 = 0
    let kr = IORegistryEntryGetRegistryEntryID(e, &id)
    return kr == KERN_SUCCESS ? id : 0
}
func className(_ e: io_object_t) -> String {
    IOObjectCopyClass(e)?.takeRetainedValue() as String? ?? "?"
}
func entryName(_ e: io_registry_entry_t) -> String {
    var buf = [CChar](repeating: 0, count: 128)
    return IORegistryEntryGetName(e, &buf) == KERN_SUCCESS ? String(cString: buf) : "?"
}

/// Iterates to exhaustion (this is what re-arms a notification iterator); releases each object.
func drain(_ it: io_iterator_t, _ body: (io_object_t) -> Void) -> Int {
    var n = 0
    while true {
        let o = IOIteratorNext(it)
        if o == IO_OBJECT_NULL { break }
        n += 1
        body(o)
        IOObjectRelease(o)
    }
    return n
}

/// Walk IOService-plane parents (including self) until `key` is found.
func searchUp(_ e: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntrySearchCFProperty(e, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
}

/// Class instance counts as used by `ioclasscount` (root entry, "IOKitDiagnostics" -> "Classes").
/// NB: xnu bumps a superclass count only when a subclass goes 0 -> 1 instances, so a base-class
/// count is (direct instances + number of subclasses that have instances).
func ioClassCounts() -> [String: Int] {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    defer { IOObjectRelease(root) }
    guard let diag = prop(root, "IOKitDiagnostics") as? [String: Any],
          let classes = diag["Classes"] as? [String: NSNumber] else { return [:] }
    return classes.mapValues { $0.intValue }
}
