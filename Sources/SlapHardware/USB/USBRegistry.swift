// USBRegistry.swift — read-only IORegistry helpers for the USB monitor, and the physical port map.
//
// Nothing here writes the registry or opens a user client. Value parsing is pure (unit-tested); the live readers
// release every object they get from IOKit.
import Foundation
import IOKit
import SlapCore

// MARK: - Registry reads and value parsing

enum USBRegistry {
    /// Integer from a registry/plist value: NSNumber (any Swift integer bridges to it) or a decimal / 0x-hex string.
    static func integer(_ value: Any?) -> Int? {
        switch value {
        case let n as NSNumber: return n.intValue
        case let s as String: return parseInt(s)
        default: return nil
        }
    }

    /// As `integer` but through Int64, for 32-bit unsigned values a CFNumber may store as signed.
    static func integer64(_ value: Any?) -> Int64? {
        switch value {
        case let n as NSNumber: return n.int64Value
        case let s as String: return parseInt(s).map(Int64.init)
        default: return nil
        }
    }

    static func parseInt(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("0x") { return Int(t.dropFirst(2), radix: 16) }
        return Int(t)
    }

    /// String from a String or a NUL-terminated Data value; whitespace/NUL trimmed; empty → nil.
    static func text(_ value: Any?) -> String? {
        let raw: String?
        switch value {
        case let s as String: raw = s
        case let d as Data: raw = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
        default: raw = nil
        }
        guard let t = raw?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))),
              !t.isEmpty else { return nil }
        return t
    }

    static func firstString(_ props: [String: Any], _ keys: String...) -> String? {
        for k in keys { if let s = text(props[k]) { return s } }
        return nil
    }

    /// Little-endian UInt32 from a device-tree OSData value (phandles, port numbers).
    static func dataU32(_ value: Any?) -> UInt32? {
        guard let d = value as? Data, d.count >= 4 else { return nil }
        return d.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
    }

    static func property(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func properties(_ e: io_registry_entry_t) -> [String: Any]? {
        var dict: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(e, &dict, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return dict?.takeRetainedValue() as? [String: Any]
    }

    static func entryID(_ e: io_registry_entry_t) -> UInt64 {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(e, &id) == KERN_SUCCESS ? id : 0
    }

    static func name(_ e: io_registry_entry_t) -> String? {
        var buf = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(e, &buf) == KERN_SUCCESS else { return nil }
        return text(String(cString: buf))
    }

    /// True while a registered service with this entry ID exists (terminated objects no longer match).
    static func exists(entryID: UInt64) -> Bool {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entryID))
        guard s != IO_OBJECT_NULL else { return false }
        IOObjectRelease(s)
        return true
    }

    struct Subtree: Equatable {
        var interfaces: [USBInterfaceTriple] = []
        var hidUsages: [USBHIDUsage] = []
    }

    /// Interfaces (IOUSBHostInterface triples, registry order) and HID Primary usages below one device, stopping
    /// at downstream devices (behind a hub) and user clients.
    static func subtree(of root: io_registry_entry_t) -> Subtree {
        var interfaces: [USBInterfaceTriple] = []
        var usages = Set<USBHIDUsage>()
        func walk(_ e: io_registry_entry_t, depth: Int) {
            if depth > 0 && IOObjectConformsTo(e, "IOUSBHostDevice") != 0 { return }
            if IOObjectConformsTo(e, "IOUserClient") != 0 { return }
            if IOObjectConformsTo(e, "IOUSBHostInterface") != 0 {
                interfaces.append(USBInterfaceTriple(integer(property(e, "bInterfaceClass")) ?? -1,
                                                     integer(property(e, "bInterfaceSubClass")) ?? -1,
                                                     integer(property(e, "bInterfaceProtocol")) ?? -1))
            }
            if let page = integer(property(e, "PrimaryUsagePage")), let usage = integer(property(e, "PrimaryUsage")) {
                usages.insert(USBHIDUsage(page, usage))
            }
            guard depth < 16 else { return }
            var it: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(e, kIOServicePlane, &it) == KERN_SUCCESS else { return }
            defer { IOObjectRelease(it) }
            while true {
                let child = IOIteratorNext(it)
                if child == IO_OBJECT_NULL { break }
                walk(child, depth: depth + 1)
                IOObjectRelease(child)
            }
        }
        walk(root, depth: 0)
        return Subtree(interfaces: interfaces,
                       hidUsages: usages.sorted { ($0.page, $0.usage) < ($1.page, $1.usage) })
    }
}

// MARK: - Physical port map (see probe-kit/usb/usb-watch/README.md)

/// xHCI bus (locationID >> 24) → physical port. The controller's IOService parent (usb-drdN) carries the
/// device-tree "function-dock_parent" phandle, which equals the AppleHPMInterface "IOFunctionParent<phandle>"
/// key of the port it feeds; the port's DT ancestor (hpmN) has "port-location" ("left-front"). Fallback: drd
/// "port-number" == HPM PortNumber for USB-C ports (PortType 2). Nothing is hard-coded.
enum USBPortMap {
    struct Controller: Equatable {
        var bus: Int
        var phandle: UInt32?
        var portNumber: Int?
    }

    struct Port: Equatable {
        var phandles: [UInt32]
        var portType: Int?
        var portNumber: Int?
        /// DT "port-location", e.g. "left-front".
        var location: String?
        /// "Port-USB-C@1", "Port-MagSafe 3@1".
        var description: String?
    }

    /// Pure join (unit-tested with the probe's values).
    static func labels(controllers: [Controller], ports: [Port]) -> [Int: String] {
        var out: [Int: String] = [:]
        for c in controllers {
            let byPhandle = c.phandle.flatMap { ph in ports.first { $0.phandles.contains(ph) } }
            let byNumber = c.portNumber.flatMap { n in ports.first { $0.portType == 2 && $0.portNumber == n } }
            guard let port = byPhandle ?? byNumber, let label = label(for: port) else { continue }
            out[c.bus] = label
        }
        return out
    }

    /// "左前 USB-C"; without a location "USB-C 連接埠 1"; nil when nothing identifies the port.
    static func label(for port: Port) -> String? {
        let kind = connectorName(description: port.description, portType: port.portType)
        if let place = port.location.flatMap(locationName) { return "\(place) \(kind)" }
        if let n = port.portNumber { return "\(kind) 連接埠 \(n)" }
        return port.description
    }

    static func connectorName(description: String?, portType: Int?) -> String {
        if let d = description {
            // "Port-USB-C@1" → "USB-C", "Port-MagSafe 3@1" → "MagSafe 3"
            var s = Substring(d)
            if s.hasPrefix("Port-") { s = s.dropFirst(5) }
            if let at = s.firstIndex(of: "@") { s = s[..<at] }
            let t = s.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        return portType == 2 ? "USB-C" : "USB"
    }

    /// Device-tree location words in Traditional Chinese (unknown values are shown as-is).
    static func locationName(_ raw: String) -> String? {
        let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return nil }
        let table: [String: String] = [
            "left-front": "左前", "left-rear": "左後", "left-back": "左後", "left-middle": "左側中間", "left": "左側",
            "right-front": "右前", "right-rear": "右後", "right-back": "右後", "right-middle": "右側中間", "right": "右側",
            "rear": "背面", "back": "背面", "front": "前方",
        ]
        return table[key] ?? raw
    }

    // MARK: live reads

    static func readControllers() -> [Controller] {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return [] }
        defer { IOObjectRelease(root) }
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, "IOUSB", &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        var out: [Controller] = []
        while true {
            let ctl = IOIteratorNext(it)
            if ctl == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(ctl) }
            guard let loc = USBRegistry.integer64(USBRegistry.property(ctl, "locationID")) else { continue }
            var c = Controller(bus: Int(UInt32(truncatingIfNeeded: loc) >> 24))
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(ctl, kIOServicePlane, &parent) == KERN_SUCCESS {
                c.phandle = USBRegistry.dataU32(USBRegistry.property(parent, "function-dock_parent"))
                c.portNumber = USBRegistry.dataU32(USBRegistry.property(parent, "port-number")).map(Int.init)
                IOObjectRelease(parent)
            }
            out.append(c)
        }
        return out
    }

    static func readPorts() -> [Port] {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(it) }
        var out: [Port] = []
        while true {
            let svc = IOIteratorNext(it)
            if svc == IO_OBJECT_NULL { break }
            defer { IOObjectRelease(svc) }
            let props = USBRegistry.properties(svc) ?? [:]
            let phandles = props.keys.filter { $0.hasPrefix("IOFunctionParent") }
                .compactMap { UInt32($0.dropFirst("IOFunctionParent".count), radix: 16) }
            let location = IORegistryEntrySearchCFProperty(
                svc, kIOServicePlane, "port-location" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            out.append(Port(phandles: phandles.sorted(),
                            portType: USBRegistry.integer(props["PortType"]),
                            portNumber: USBRegistry.integer(props["PortNumber"]),
                            location: USBRegistry.text(location),
                            description: USBRegistry.text(props["PortDescription"]) ?? USBRegistry.name(svc)))
        }
        return out
    }
}
