// PowerRegistry.swift — read-only IOPMrootDomain / AppleSmartBattery property reads and value parsing for the
// power monitors. Nothing here writes the registry or changes a power setting.
import Foundation
import IOKit

enum PowerRegistry {
    /// IOPMrootDomain, looked up once and kept for the process lifetime (a static kernel service, unlike USB
    /// devices); 0 if absent.
    private static let rootDomain: io_service_t =
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

    static func rootProperty(_ key: String) -> Any? {
        guard rootDomain != IO_OBJECT_NULL else { return nil }
        return IORegistryEntryCreateCFProperty(rootDomain, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// One property of the first AppleSmartBattery service (nil without a battery).
    static func batteryProperty(_ key: String) -> Any? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard s != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(s) }
        return IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "yes", "true", "1": return true
            case "no", "false", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    static func uint32(_ value: Any?) -> UInt32? {
        guard let v = int64(value) else { return nil }
        return UInt32(truncatingIfNeeded: v)
    }

    /// Integer from an NSNumber (any Swift integer bridges to it) or a decimal / 0x-hex / "-123" string.
    static func int64(_ value: Any?) -> Int64? {
        switch value {
        case let n as NSNumber:
            return n.int64Value
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.lowercased().hasPrefix("0x") { return Int64(t.dropFirst(2), radix: 16) }
            return Int64(t)
        default:
            return nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Non-empty trimmed string (String or NUL-terminated Data).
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
}
