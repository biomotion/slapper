// RuleEngine.swift - pure-Swift prototype of the per-device sound selection.
//
//   * Rule specificity: serial (8) + pid (4) + vid (2) + category (1); a rule with no match fields is
//     the default (0). Every field a rule sets must match. Highest score wins.
//   * Burst coalescing per (event kind, port group): a burst closes after `quiet` seconds without a
//     new member, or `cap` seconds after it opened, whichever comes first. One burst -> one decision.
//   * Replug suppression: an attach of an identity that was detached less than `replug` seconds ago
//     is suppressed; if that detach is still waiting in an open burst it is cancelled too (silent
//     re-enumeration).
//
// Time is an explicit `Double` (seconds, any monotonic origin) so everything here is deterministic.
import Foundation

// MARK: - Model

public enum EventKind: String, Codable, Sendable, CaseIterable { case attach, detach }

public struct InterfaceTriple: Hashable, Codable, Sendable {
    public var cls: Int, sub: Int, proto: Int
    public init(_ cls: Int, _ sub: Int, _ proto: Int) { self.cls = cls; self.sub = sub; self.proto = proto }
}

public struct HIDUsage: Hashable, Codable, Sendable {
    public var page: Int, usage: Int
    public init(_ page: Int, _ usage: Int) { self.page = page; self.usage = usage }
}

public struct USBDevice: Hashable, Codable, Sendable {
    public var vid: Int
    public var pid: Int
    public var serial: String?
    public var name: String?
    public var vendor: String?
    public var locationID: UInt32
    public var deviceClass: Int
    public var interfaces: [InterfaceTriple]
    public var hid: [HIDUsage]
    public var category: String?

    public init(vid: Int, pid: Int, serial: String? = nil, name: String? = nil, vendor: String? = nil,
                locationID: UInt32 = 0, deviceClass: Int = 0, interfaces: [InterfaceTriple] = [],
                hid: [HIDUsage] = [], category: String? = nil) {
        self.vid = vid; self.pid = pid; self.serial = serial; self.name = name; self.vendor = vendor
        self.locationID = locationID; self.deviceClass = deviceClass; self.interfaces = interfaces
        self.hid = hid; self.category = category
    }

    /// Port group. On Mac17,3 the top byte of locationID is the xHCI bus number, one bus per USB-C port
    /// (bus 0 = usb-drd0 = Port-USB-C@1, bus 1 = usb-drd1 = Port-USB-C@2, from the device tree).
    /// Sentinel for devices that publish no locationID; they get group -1 (unknown port), not bus 0.
    public static let unknownLocationID: UInt32 = 0xFFFF_FFFF
    public var group: Int { locationID == USBDevice.unknownLocationID ? -1 : Int(locationID >> 24) }
    public var isHub: Bool { deviceClass == 0x09 }
    public var isBillboard: Bool { deviceClass == 0x11 }
    public var model: String { String(format: "%04X:%04X", vid, pid) }
    /// Serial if it looks like a real per-unit serial, otherwise nil.
    public var validSerial: String? { serial.flatMap { Serial.isPlausible($0) ? $0 : nil } }
    /// Strong identity when a plausible serial exists, else model@locationID (stable per physical path).
    public var identityKey: String {
        validSerial.map { "\(model):\($0)" } ?? "\(model)@\(String(format: "%08X", locationID))"
    }
}

public enum Serial {
    static let junk: Set<String> = ["0", "0123456789ABCDEF", "0123456789", "123456789", "1234567890",
                                    "123456789ABCDEF", "FFFFFFFF", "NONE", "N/A", "SERIAL"]
    public static func isPlausible(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.isEmpty || junk.contains(s) { return false }
        return Set(s).count > 1          // "0000000", "FFFFFF", "1111" ...
    }
}

// MARK: - Categorizer (pure function of descriptors; used at attach, cached for detach)

public enum Categorizer {
    public static func categorize(vid: Int, deviceClass: Int, interfaces: [InterfaceTriple], hid: [HIDUsage]) -> String {
        func has(_ c: Int, _ s: Int? = nil, _ p: Int? = nil) -> Bool {
            interfaces.contains { $0.cls == c && (s == nil || $0.sub == s) && (p == nil || $0.proto == p) }
        }
        if deviceClass == 0x11 { return "billboard" }
        if deviceClass == 0x09 || has(0x09) { return "hub" }
        if vid == 0x05AC && has(0xFF, 0xFE, 0x02) { return "iPhone" }          // usbmux
        if has(0xFF, 0x42, 0x01) || (has(0x06) && vid != 0x05AC) { return "android" } // ADB / MTP-PTP
        if has(0x08) { return "storage" }
        if hid.contains(HIDUsage(1, 6)) || has(0x03, 0x01, 0x01) { return "keyboard" }
        if hid.contains(HIDUsage(1, 2)) || has(0x03, 0x01, 0x02) { return "mouse" }
        if hid.contains(where: { $0.page == 1 && ($0.usage == 4 || $0.usage == 5) }) { return "gamepad" }
        if has(0x01) { return "audio" }
        if has(0x0E) { return "camera" }
        if has(0x07) { return "printer" }
        if has(0x02) || has(0x0A) { return "network" }
        if has(0x03) { return "hid" }
        return "other"
    }
}

// MARK: - Rules

/// JSON: {"vid":"0x05AC","pid":"0x12A8","serial":"...","category":"iPhone","on":["attach"],"sound":"x.wav","name":"..."}
/// vid/pid accept a JSON number or a "0x..." / decimal string.
public struct Rule: Codable, Hashable, Sendable {
    public var vid: Int?
    public var pid: Int?
    public var serial: String?
    public var category: String?
    public var on: [EventKind]?            // nil = attach and detach
    public var sound: String
    public var name: String?               // free-form label, ignored by matching

    public init(vid: Int? = nil, pid: Int? = nil, serial: String? = nil, category: String? = nil,
                on: [EventKind]? = nil, sound: String, name: String? = nil) {
        self.vid = vid; self.pid = pid; self.serial = serial; self.category = category
        self.on = on; self.sound = sound; self.name = name
    }

    /// nil = rule does not apply; otherwise its specificity score.
    public func score(_ d: USBDevice, kind: EventKind) -> Int? {
        if let on, !on.contains(kind) { return nil }
        var s = 0
        if let serial { guard d.validSerial == serial else { return nil }; s += 8 }
        if let pid { guard d.pid == pid else { return nil }; s += 4 }
        if let vid { guard d.vid == vid else { return nil }; s += 2 }
        if let category { guard d.category == category else { return nil }; s += 1 }
        return s
    }

    enum CodingKeys: String, CodingKey { case vid, pid, serial, category, on, sound, name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func hexInt(_ k: CodingKeys) throws -> Int? {
            if let i = try? c.decodeIfPresent(Int.self, forKey: k) { return i }
            guard let s = try c.decodeIfPresent(String.self, forKey: k) else { return nil }
            let t = s.lowercased()
            if let v = t.hasPrefix("0x") ? Int(t.dropFirst(2), radix: 16) : Int(t) { return v }
            throw DecodingError.dataCorruptedError(forKey: k, in: c, debugDescription: "not an integer: \(s)")
        }
        vid = try hexInt(.vid)
        pid = try hexInt(.pid)
        serial = try c.decodeIfPresent(String.self, forKey: .serial)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        on = try c.decodeIfPresent([EventKind].self, forKey: .on)
        sound = try c.decode(String.self, forKey: .sound)
        name = try c.decodeIfPresent(String.self, forKey: .name)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(vid.map { String(format: "0x%04X", $0) }, forKey: .vid)
        try c.encodeIfPresent(pid.map { String(format: "0x%04X", $0) }, forKey: .pid)
        try c.encodeIfPresent(serial, forKey: .serial)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(on, forKey: .on)
        try c.encode(sound, forKey: .sound)
        try c.encodeIfPresent(name, forKey: .name)
    }

    /// "Learn mode": the most specific rule that would match this device.
    public static func suggested(for d: USBDevice, sound: String = "TODO.wav") -> Rule {
        Rule(vid: d.vid, pid: d.pid, serial: d.validSerial, category: d.category, sound: sound, name: d.name)
    }

    public func jsonLine() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    public static func load(json: Data) throws -> [Rule] { try JSONDecoder().decode([Rule].self, from: json) }
}

// MARK: - Coalescer

public struct CoalescerConfig: Sendable, Equatable {
    public var quiet: Double, cap: Double, replug: Double
    public init(quiet: Double = 0.45, cap: Double = 2.5, replug: Double = 1.5) {
        self.quiet = quiet; self.cap = cap; self.replug = replug
    }
}

public struct BurstMember: Hashable, Sendable {
    public var id: UInt64                  // IORegistry entry ID (unique per object per boot)
    public var device: USBDevice
    public var t: Double
    public init(id: UInt64, device: USBDevice, t: Double) { self.id = id; self.device = device; self.t = t }
}

public struct Burst: Hashable, Sendable {
    public enum CloseReason: String, Sendable { case quiet, cap, flush }
    public var kind: EventKind
    public var group: Int
    public var start: Double
    public var last: Double
    public var members: [BurstMember]
    public var closedBy: CloseReason?
    public var closedAt: Double?
}

public enum CoalescerOutput: Hashable, Sendable {
    case burst(Burst)                       // closed burst, ready for RuleEngine.decide
    case suppressedReplug(BurstMember, sinceDetach: Double)
    case cancelledDetach(BurstMember)       // detach withdrawn because the device came straight back
}

public struct Coalescer: Sendable {
    public let config: CoalescerConfig
    struct Key: Hashable { var kind: EventKind; var group: Int }
    private var open: [Key: Burst] = [:]
    private var lastDetach: [String: Double] = [:]

    public init(config: CoalescerConfig = CoalescerConfig()) { self.config = config }

    public var openBurstCount: Int { open.count }

    /// Earliest time at which `tick` would close something (for scheduling a timer).
    public func nextDeadline() -> Double? {
        open.values.map { min($0.last + config.quiet, $0.start + config.cap) }.min()
    }

    /// Close every burst whose quiet window or cap has elapsed at time `t`.
    public mutating func tick(at t: Double) -> [CoalescerOutput] {
        var out: [CoalescerOutput] = []
        for (k, b) in open.sorted(by: { $0.value.start < $1.value.start }) {
            let reason: Burst.CloseReason? =
                t >= b.start + config.cap ? .cap : (t >= b.last + config.quiet ? .quiet : nil)
            if let reason {
                var closed = b
                closed.closedBy = reason
                closed.closedAt = t
                open[k] = nil
                out.append(.burst(closed))
            }
        }
        return out
    }

    /// Close everything now (e.g. before sleep or at exit).
    public mutating func flush(at t: Double) -> [CoalescerOutput] {
        let all = open.values.sorted { $0.start < $1.start }.map { b -> CoalescerOutput in
            var c = b; c.closedBy = .flush; c.closedAt = t; return .burst(c)
        }
        open.removeAll()
        return all
    }

    public mutating func ingest(_ kind: EventKind, id: UInt64, device: USBDevice, at t: Double) -> [CoalescerOutput] {
        var out = tick(at: t)
        let member = BurstMember(id: id, device: device, t: t)
        let key = device.identityKey

        switch kind {
        case .detach:
            lastDetach[key] = t
        case .attach:
            if let td = lastDetach[key], t - td < config.replug {
                lastDetach[key] = nil
                // Withdraw a still-pending detach of the same identity: silent re-enumeration.
                let dk = Key(kind: .detach, group: device.group)
                if var b = open[dk], let i = b.members.firstIndex(where: { $0.device.identityKey == key }) {
                    out.append(.cancelledDetach(b.members.remove(at: i)))
                    open[dk] = b.members.isEmpty ? nil : b
                }
                out.append(.suppressedReplug(member, sinceDetach: t - td))
                return out
            }
        }

        let k = Key(kind: kind, group: device.group)
        var b = open[k] ?? Burst(kind: kind, group: device.group, start: t, last: t, members: [])
        b.members.append(member)
        b.last = t
        if t - b.start >= config.cap {
            b.closedBy = .cap
            b.closedAt = t
            open[k] = nil
            out.append(.burst(b))
        } else {
            open[k] = b
        }
        return out
    }
}

// MARK: - Decision

public struct Decision: Sendable, Equatable {
    public var kind: EventKind
    public var group: Int
    public var device: USBDevice?          // the burst member the rule was matched against
    public var rule: Rule?
    public var score: Int                  // -1 when no rule (not even a default) applied
    public var usedDockFallback: Bool
    public var sound: String? { rule?.sound }
    /// Arbiter priority (see design): exact/model/vendor 100, category 50, default 20, nothing 0.
    public var priority: Int { score >= 2 ? 100 : score == 1 ? 50 : score == 0 ? 20 : 0 }
}

public struct RuleEngine: Sendable {
    public var rules: [Rule]
    public init(rules: [Rule]) { self.rules = rules }

    public func decide(_ burst: Burst) -> Decision {
        let nonBillboard = burst.members.filter { !$0.device.isBillboard }
        let candidates = nonBillboard.isEmpty ? burst.members : nonBillboard

        var best: (score: Int, member: BurstMember, rule: Rule, ruleIndex: Int)?
        for m in candidates {
            for (ri, r) in rules.enumerated() {
                guard let s = r.score(m.device, kind: burst.kind) else { continue }
                if let b = best {
                    // higher score; then prefer a non-hub device; then earliest arrival; then rule order
                    let better = s != b.score ? s > b.score
                        : m.device.isHub != b.member.device.isHub ? !m.device.isHub
                        : m.t != b.member.t ? m.t < b.member.t
                        : ri < b.ruleIndex
                    if !better { continue }
                }
                best = (s, m, r, ri)
            }
        }

        // A dock/hub burst with nothing better than a category/default match uses the "dock" rule.
        let looksLikeDock = burst.members.contains { $0.device.isHub } || burst.members.count > 2
        if looksLikeDock, (best?.score ?? -1) <= 1,
           let dock = rules.first(where: { $0.category == "dock" && $0.vid == nil && $0.pid == nil && $0.serial == nil
                                          && ($0.on?.contains(burst.kind) ?? true) }) {
            let hub = burst.members.first { $0.device.isHub } ?? candidates.first
            return Decision(kind: burst.kind, group: burst.group, device: hub?.device, rule: dock, score: 1,
                            usedDockFallback: true)
        }
        return Decision(kind: burst.kind, group: burst.group, device: best?.member.device ?? candidates.first?.device,
                        rule: best?.rule, score: best?.score ?? -1, usedDockFallback: false)
    }
}
