// Support.swift - clock, logger (stdout text + JSONL file) and read-only IORegistry helpers.
import Foundation
import IOKit

// MARK: - Clock

/// Milliseconds since start on CLOCK_MONOTONIC_RAW (keeps counting across sleep, unlike uptime).
enum Clock {
    static let start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
    static func ms() -> Double {
        let s = start      // touch the lazy static first, or the very first call would go negative
        return Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- s) / 1e6
    }
    static func s() -> Double { ms() / 1000 }
}

// MARK: - Logger (call only on Core.q, except Log.setup)

enum Log {
    private static var file: FileHandle?
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static var quiet = false

    static func setup(jsonlPath: String?) {
        guard let path = jsonlPath else { return }
        FileManager.default.createFile(atPath: path, contents: nil)
        file = FileHandle(forWritingAtPath: path)
        if file == nil { print("WARNING: cannot open \(path) for writing; JSONL disabled") }
    }

    /// One event: a human line on stdout and a JSON object line in the .jsonl file.
    static func event(_ type: String, _ text: String, _ fields: [String: Any] = [:]) {
        let t = Clock.ms()
        if !quiet || !type.hasSuffix(".baseline") {
            print(String(format: "[%10.1f ms] %-18@ %@", t, type as NSString, text))
            fflush(stdout)
        }
        guard let file else { return }
        var obj = fields.mapValues(jsonSafe)
        obj["t_ms"] = NSDecimalNumber(string: String(format: "%.1f", t))   // no binary-float noise in JSON
        obj["wall"] = iso.string(from: Date())
        obj["type"] = type
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]) {
            file.write(data); file.write(Data([0x0A]))
        }
    }

    static func close() { try? file?.synchronize(); try? file?.close(); file = nil }

    static func jsonSafe(_ v: Any) -> Any {
        switch v {
        case is NSNull: return NSNull()
        case let d as Data: return d.map { String(format: "%02x", $0) }.joined()
        case let a as [Any]: return a.map(jsonSafe)
        case let m as [String: Any]: return m.mapValues(jsonSafe)
        case let n as NSNumber: return n
        case let s as String: return s
        case let b as Bool: return b
        case let i as Int: return i
        case let u as UInt64: return NSNumber(value: u)
        case let u as UInt32: return NSNumber(value: u)
        case let x as Double: return x
        default: return "\(v)"
        }
    }
}

/// Optional -> JSON value (NSNull when nil).
func nn(_ x: Any?) -> Any { x ?? NSNull() }

func hex(_ v: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: v)) }
func hex(_ v: UInt32) -> String { String(format: "0x%08x", v) }
func hex16(_ v: Int) -> String { String(format: "0x%04X", v) }
func hexID(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }

// MARK: - Registry (read-only)

enum Reg {
    static func prop(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    static func int(_ e: io_registry_entry_t, _ key: String) -> Int? { (prop(e, key) as? NSNumber)?.intValue }
    static func bool(_ e: io_registry_entry_t, _ key: String) -> Bool? { (prop(e, key) as? NSNumber)?.boolValue }
    static func string(_ e: io_registry_entry_t, _ key: String) -> String? {
        if let s = prop(e, key) as? String { return s }
        if let d = prop(e, key) as? Data { return String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) }
        return nil
    }
    static func firstString(_ e: io_registry_entry_t, _ keys: String...) -> String? {
        for k in keys { if let s = string(e, k), !s.isEmpty { return s } }
        return nil
    }
    /// Little-endian UInt32 from a device-tree OSData property.
    static func dataU32(_ e: io_registry_entry_t, _ key: String) -> UInt32? {
        guard let d = prop(e, key) as? Data, d.count >= 4 else { return nil }
        return d.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
    }
    static func all(_ e: io_registry_entry_t) -> [String: Any]? {
        var dict: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(e, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return dict?.takeRetainedValue() as? [String: Any]
    }
    /// Same as `all` but toll-free NSDictionary: no eager Swift bridging (much cheaper for polling).
    static func allNS(_ e: io_registry_entry_t) -> NSDictionary? {
        var dict: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(e, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return dict?.takeRetainedValue()
    }
    static func entryID(_ e: io_registry_entry_t) -> UInt64 {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(e, &id) == KERN_SUCCESS ? id : 0
    }
    static func className(_ e: io_object_t) -> String { IOObjectCopyClass(e)?.takeRetainedValue() as String? ?? "?" }
    static func name(_ e: io_registry_entry_t) -> String {
        var buf = [CChar](repeating: 0, count: 128)
        return IORegistryEntryGetName(e, &buf) == KERN_SUCCESS ? String(cString: buf) : "?"
    }
    static func path(_ e: io_registry_entry_t) -> String? {
        var buf = [CChar](repeating: 0, count: 1024)    // io_string_t is 512; be generous
        return IORegistryEntryGetPath(e, kIOServicePlane, &buf) == KERN_SUCCESS ? String(cString: buf) : nil
    }
    static func searchUp(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntrySearchCFProperty(e, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                        IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
    }
    /// Look a service up again by registry entry ID (never keep device io_service_t handles around:
    /// a retained handle keeps a terminated device object alive).
    static func service(id: UInt64) -> io_service_t {
        IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
    }
    /// Iterate to exhaustion (re-arms notification iterators); releases every object.
    @discardableResult
    static func drain(_ it: io_iterator_t, _ body: (io_object_t) -> Void) -> Int {
        var n = 0
        while true {
            let o = IOIteratorNext(it)
            if o == IO_OBJECT_NULL { break }
            n += 1; body(o); IOObjectRelease(o)
        }
        return n
    }
    static func children(_ e: io_registry_entry_t, _ body: (io_registry_entry_t) -> Void) {
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(e, kIOServicePlane, &it) == KERN_SUCCESS else { return }
        drain(it, body)
        IOObjectRelease(it)
    }
    static var consoleLocked: Bool? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        return bool(root, "IOConsoleLocked")
    }
    /// Same numbers as `ioclasscount` (root "IOKitDiagnostics" -> "Classes").
    static func classCounts(_ names: [String]) -> [String: Int] {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let diag = prop(root, "IOKitDiagnostics") as? [String: Any],
              let classes = diag["Classes"] as? [String: NSNumber] else { return [:] }
        var out: [String: Int] = [:]
        for n in names { if let v = classes[n] { out[n] = v.intValue } }
        return out
    }
}

/// Serial queue that owns all watcher state; every IOKit / notify / DA callback is delivered here.
enum Core {
    static let q = DispatchQueue(label: "usb-watch.core", qos: .userInitiated)
}
