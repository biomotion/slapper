// USBRules.swift — USB Moaner logic: identity, categorisation, burst
// coalescing and per-device rules (user extra). Port of the tested prototype in
// probe-kit/usb/usb-watch/Sources/RuleEngine (17 tests) onto the SlapCore types. See docs/ARCHITECTURE.md §5.5.
//
// Everything here is pure and deterministic: time is an explicit MonotonicClock `Double`, no IOKit, no clocks.
import Foundation

public enum USBIdentity {
    /// False for missing/junk serials: "", "0", all zeros, "0123456789ABCDEF", "123456789", repeated characters.
    ///
    /// Also junk: placeholders ("NONE", "N/A", "SERIAL" …), runs of "0123456789ABCDEF" (≥ 4 characters), strings
    /// without a letter or digit, and zero-padded tiny numbers ("000000001"). Surrounding whitespace and control
    /// characters are ignored.
    public static func isPlausibleSerial(_ serial: String?) -> Bool {
        plausibleSerial(serial) != nil
    }

    /// "VVVV:PPPP:serial" when the serial is plausible, else "VVVV:PPPP@locationIDhex" (stable per port path),
    /// else "VVVV:PPPP".
    public static func key(_ device: USBDeviceInfo) -> String {
        let model = modelKey(device)
        if let serial = plausibleSerial(device.serial) { return "\(model):\(serial)" }
        if let location = device.locationID { return "\(model)@\(hex(UInt64(location), width: 8))" }
        return model
    }

    /// The USBMatch a "learn" click creates: serial if plausible, else vendor+product (plus the product name).
    ///
    /// Vendor and product are always set (a serial is only unique within one product), so a learned rule scores
    /// 14 (serial) or 6–7 (model, + name) and outranks vendor- and category-level rules.
    public static func learnedMatch(for device: USBDeviceInfo) -> USBMatch {
        var match = USBMatch()
        match.vendorID = device.vendorID
        match.productID = device.productID
        if let serial = plausibleSerial(device.serial) {
            match.serial = serial
        } else if let name = RuleMatchText.nonEmpty(device.productName) {
            match.productName = name
        }
        return match
    }

    /// A rule draft for "learn next device" / "recent devices": `learnedMatch`, named after the product
    /// (else the vendor, else the VID:PID). Sounds and volume keep the rule defaults.
    public static func learnedRule(for device: USBDeviceInfo) -> USBDeviceRule {
        var rule = USBDeviceRule()
        rule.match = learnedMatch(for: device)
        rule.name = displayName(for: device)
        return rule
    }

    /// User-facing device label: product name, else "<vendor> 裝置", else "USB 裝置 VVVV:PPPP".
    public static func displayName(for device: USBDeviceInfo) -> String {
        if let name = RuleMatchText.nonEmpty(device.productName) { return name }
        if let vendor = RuleMatchText.nonEmpty(device.vendorName) { return "\(vendor) 裝置" }
        return "USB 裝置 \(modelKey(device))"
    }

    // MARK: Internal

    /// The trimmed serial when it is plausible, else nil.
    static func plausibleSerial(_ serial: String?) -> String? {
        guard let serial else { return nil }
        let trimmed = serial.trimmingCharacters(in: Self.trimSet)
        let upper = trimmed.uppercased()
        if upper.isEmpty || junkSerials.contains(upper) { return nil }
        if Set(upper).count < 2 { return nil }                                  // "0000", "FFFF", "1111", "A"
        if !upper.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { return nil }
        if upper.count >= 4, sequentialRuns.contains(where: { $0.hasPrefix(upper) }) { return nil }  // "1234…"
        let significant = upper.drop(while: { $0 == "0" })
        if significant.count <= 2, significant.count < upper.count { return nil }   // "000000001", "0042"
        return trimmed
    }

    /// "VVVV:PPPP" (uppercase hex).
    static func modelKey(_ device: USBDeviceInfo) -> String {
        "\(hex16(device.vendorID)):\(hex16(device.productID))"
    }

    /// Identities under which a detach is remembered for replug suppression: the strict `key`, plus
    /// "VVVV#serial" for a plausible serial, so a phone that re-enumerates with a new product ID (Android USB
    /// mode switch: same unit, same serial) also counts as a re-enumeration.
    static func replugKeys(_ device: USBDeviceInfo) -> [String] {
        var keys = [key(device)]
        if let serial = plausibleSerial(device.serial) { keys.append("\(hex16(device.vendorID))#\(serial.uppercased())") }
        return keys
    }

    static func hex16(_ value: Int) -> String {
        (0...0xFFFF).contains(value) ? hex(UInt64(value), width: 4) : String(value)
    }

    static func hex(_ value: UInt64, width: Int) -> String {
        let digits = String(value, radix: 16, uppercase: true)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }

    private static let trimSet = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
    private static let junkSerials: Set<String> = [
        "0", "0123456789ABCDEF", "0123456789", "123456789", "1234567890", "123456789ABCDEF", "FFFFFFFF",
        "NONE", "N/A", "NA", "NULL", "NIL", "SERIAL", "SERIALNUMBER", "SERIAL NUMBER", "S/N", "SN", "UNKNOWN",
        "DEFAULT", "TBD", "TO BE FILLED BY O.E.M.", "DEMO", "TEST",
    ]
    private static let sequentialRuns = ["0123456789ABCDEF", "123456789ABCDEF"]
}

public enum USBCategorizer {
    /// From bDeviceClass, interface triples and HID usages (prototype Categorizer): hub 09, billboard → nil,
    /// iPhone (VID 05AC + FF/FE/02 usbmux), Android (FF/42/01 ADB or class 06 MTP), storage 08, keyboard
    /// 03/01/01 or HID 1/6, mouse 03/01/02 or HID 1/2, gamepad HID 1/4–5, audio 01, camera 0E, printer 07,
    /// network (CDC 02/06, 02/0D, vendor ethernet), serial (CDC 02/02, FTDI/CP210x VIDs), else .other.
    ///
    /// Checked in that order (the first hit wins). Additions over the prototype: XInput pads (FF/47/D0) are
    /// gamepads; network also covers CDC EEM/MBIM/ATM, RNDIS and known USB-Ethernet chips (Realtek RTL815x,
    /// ASIX, Apple USB Ethernet) or a product name with "Ethernet"/"LAN"; serial also covers CH34x and PL2303.
    /// A device whose interfaces are not known yet is `.other` (or `.hub` by its device class).
    public static func categorize(_ device: USBDeviceInfo) -> USBDeviceCategory? {
        let interfaces = device.interfaces
        func has(_ cls: Int, _ sub: Int? = nil, _ proto: Int? = nil) -> Bool {
            interfaces.contains { $0.cls == cls && (sub == nil || $0.sub == sub) && (proto == nil || $0.proto == proto) }
        }
        let hid = device.hidUsages
        let vid = device.vendorID, pid = device.productID

        if isBillboard(device) { return nil }
        if device.deviceClass == 0x09 || has(0x09) { return .hub }
        if vid == appleVID && has(0xFF, 0xFE, 0x02) { return .iPhone }                     // usbmux
        if has(0xFF, 0x42, 0x01) || (has(0x06) && vid != appleVID) { return .android }     // ADB / MTP-PTP
        if has(0x08) { return .storage }
        if hid.contains(USBHIDUsage(1, 6)) || has(0x03, 0x01, 0x01) { return .keyboard }
        if hid.contains(USBHIDUsage(1, 2)) || has(0x03, 0x01, 0x02) { return .mouse }
        if hid.contains(where: { $0.page == 1 && ($0.usage == 4 || $0.usage == 5) }) || has(0xFF, 0x47, 0xD0) {
            return .gamepad
        }
        if has(0x01) { return .audio }
        if has(0x0E) { return .camera }
        if has(0x07) { return .printer }
        if networkCDCSubclasses.contains(where: { has(0x02, $0) }) || has(0xE0, 0x01, 0x03) || has(0xEF, 0x04, 0x01)
            || isVendorEthernet(vid: vid, pid: pid, name: device.productName) {
            return .network
        }
        if has(0x02, 0x02) || isSerialBridge(vid: vid, pid: pid) { return .serial }
        return .other
    }

    // MARK: Helpers (public additions: the app's learn mode picks the device a rule is for)

    /// bDeviceClass 0x11: never reported in a burst, never a rule's device.
    public static func isBillboard(_ device: USBDeviceInfo) -> Bool { device.deviceClass == 0x11 }

    public static func isHub(_ device: USBDeviceInfo) -> Bool {
        device.deviceClass == 0x09 || device.category == .hub || device.interfaces.contains { $0.cls == 0x09 }
    }

    /// The device's category, categorising on the fly when the coordinator has not filled it in yet.
    public static func effectiveCategory(_ device: USBDeviceInfo) -> USBDeviceCategory? {
        device.category ?? categorize(device)
    }

    private static let appleVID = 0x05AC
    /// CDC ECM 06, ATM 07, EEM 0C, NCM 0D, MBIM 0E.
    private static let networkCDCSubclasses = [0x06, 0x07, 0x0C, 0x0D, 0x0E]

    private static func isVendorEthernet(vid: Int, pid: Int, name: String?) -> Bool {
        if vid == 0x0BDA && (0x8150...0x815F).contains(pid) { return true }   // Realtek RTL815x
        if vid == 0x0B95 { return true }                                     // ASIX AX88xxx
        if vid == appleVID && pid == 0x1402 { return true }                  // Apple USB Ethernet Adapter
        guard let name = name?.lowercased() else { return false }
        if name.contains("ethernet") { return true }
        return name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains("lan")
    }

    private static func isSerialBridge(vid: Int, pid: Int) -> Bool {
        switch vid {
        case 0x0403: true                                                    // FTDI
        case 0x10C4: (0xEA60...0xEA7F).contains(pid)                         // Silicon Labs CP210x
        case 0x1A86: [0x7523, 0x5523, 0x55D3, 0x55D4, 0x7522].contains(pid)  // WCH CH34x
        case 0x067B: [0x2303, 0x23A3, 0x23B3, 0x23C3, 0x23D3, 0x23E3, 0x23F3].contains(pid)  // Prolific PL2303
        default: false
        }
    }
}

public struct USBCoalescerConfig: Sendable, Equatable {
    /// A burst fires this long after its last member (s).
    public var quiet: Double = 0.45
    /// …or at the latest this long after its first member (docks enumerate for 1–3 s).
    public var cap: Double = 2.5
    /// A detach + attach of the same identity within this window is a re-enumeration: no sounds.
    public var replug: Double = 1.5
    public init() {}
}

/// One raw attach the coalescer dropped as a re-enumeration (decision logs: `takeSuppressed()`).
public struct USBReplugSuppression: Sendable, Equatable {
    /// The device that came back (its new entry ID).
    public var device: USBDeviceInfo
    public var t: Double
    /// Seconds since the matching detach.
    public var sinceDetach: Double
    /// The detach was still waiting in an open burst and was withdrawn too (silent re-enumeration). False when
    /// the detach burst had already been emitted (its sound may have played).
    public var cancelledPendingDetach: Bool

    public init(device: USBDeviceInfo, t: Double, sinceDetach: Double, cancelledPendingDetach: Bool) {
        self.device = device; self.t = t; self.sinceDetach = sinceDetach
        self.cancelledPendingDetach = cancelledPendingDetach
    }
}

/// Groups raw attach/detach events per (edge, port group) into bursts. Time-driven and pure: the app's USB
/// coordinator calls `due(at:)` from a DispatchSourceTimer armed at `nextDeadline`.
///
/// - Membership depends only on event times, never on when `due(at:)` runs: a member arriving after its
///   burst's quiet window or cap starts a new burst even if the timer is late.
/// - `start` / `end` of an emitted burst are its first / last member times; a burst with only billboards is
///   not emitted. Devices without a locationID form their own group (portGroup nil).
/// - Replug: an attach whose identity (`USBIdentity.key`, or the same vendor + plausible serial) detached less
///   than `replug` ago is dropped, and so is that identity's detach if it is still pending (any port group).
///   Each detach is remembered for `replug` seconds, so every half of a re-enumerating dock is caught.
/// - The same entry ID twice in one open burst (a duplicate notification) is counted once.
public struct USBBurstCoalescer: Sendable {
    public var config: USBCoalescerConfig

    private struct GroupKey: Hashable, Sendable {
        var edge: USBEdge
        var group: Int?
    }

    private struct Member: Sendable {
        var device: USBDeviceInfo
        var t: Double
    }

    private struct Pending: Sendable {
        var edge: USBEdge
        var group: Int?
        var start: Double
        var last: Double
        var members: [Member]
    }

    private struct Closed: Sendable {
        var at: Double
        var burst: Pending
    }

    private var open: [GroupKey: Pending] = [:]
    /// Bursts whose deadline passed (found by `add` or `due`) and that `due` has not returned yet.
    private var closed: [Closed] = []
    /// Replug identity → time of its latest detach (pruned after `replug`).
    private var recentDetaches: [String: Double] = [:]
    private var suppressed: [USBReplugSuppression] = []

    /// `takeSuppressed()` keeps at most this many entries (oldest dropped) if the app never drains it.
    static let suppressedLimit = 64
    /// Float slack so a timer armed at exactly `nextDeadline` always closes its burst.
    private static let epsilon = 1e-9

    public init(config: USBCoalescerConfig = USBCoalescerConfig()) {
        self.config = config
    }

    /// Hubs (class 09) and billboards (class 11) are members but billboards never appear in the emitted burst.
    public mutating func add(_ edge: USBEdge, _ device: USBDeviceInfo, at t: Double) {
        guard t.isFinite else { return }
        pruneDetaches(at: t)
        // Bursts that elapsed before `t` are final, whatever the timer did (a replug cannot reach into them).
        closeElapsed(at: t)
        let key = GroupKey(edge: edge, group: device.portGroup)

        let identities = USBIdentity.replugKeys(device)
        switch edge {
        case .detached:
            for id in identities { recentDetaches[id] = t }
        case .attached:
            let detachedAt = identities.compactMap { recentDetaches[$0] }.max()
            if let detachedAt, t - detachedAt < replugWindow {
                let cancelled = withdrawPendingDetach(identities)
                record(USBReplugSuppression(device: device, t: t, sinceDetach: max(0, t - detachedAt),
                                            cancelledPendingDetach: cancelled))
                return
            }
        }

        var burst = open[key] ?? Pending(edge: edge, group: device.portGroup, start: t, last: t, members: [])
        if device.entryID != 0, burst.members.contains(where: { $0.device.entryID == device.entryID }) { return }
        burst.members.append(Member(device: device, t: t))
        burst.start = min(burst.start, t)
        burst.last = max(burst.last, t)
        open[key] = burst
    }

    /// Bursts whose quiet window or cap has elapsed at `now`, with replug pairs removed (an attach whose identity
    /// detached < replug ago is dropped, and a pending detach cancelled by a quick re-attach is dropped).
    ///
    /// Ordered by deadline, then start. Each burst is returned once.
    public mutating func due(at now: Double) -> [USBBurst] {
        guard now.isFinite else { return [] }
        pruneDetaches(at: now)
        closeElapsed(at: now)
        return takeClosed()
    }

    /// Earliest time `due(at:)` can return something, nil if nothing is pending.
    ///
    /// May lie in the past (a burst that `add` found elapsed): arm the timer at max(now, nextDeadline).
    public var nextDeadline: Double? {
        (open.values.map(deadline) + closed.map(\.at)).min()
    }

    /// Closes every pending burst now (before sleep, when USB Moaner is switched off, at exit).
    public mutating func flush(at now: Double) -> [USBBurst] {
        for (key, burst) in open {
            closed.append(Closed(at: min(now, deadline(burst)), burst: burst))
            open[key] = nil
        }
        return takeClosed()
    }

    /// Forgets pending bursts, replug memory and suppression records (e.g. on sleep or a monitor restart).
    public mutating func reset() {
        open.removeAll()
        closed.removeAll()
        recentDetaches.removeAll()
        suppressed.removeAll()
    }

    /// The attaches dropped as re-enumerations since the last call, oldest first.
    public mutating func takeSuppressed() -> [USBReplugSuppression] {
        defer { suppressed.removeAll() }
        return suppressed
    }

    // MARK: Private

    private var quietWindow: Double { Self.window(config.quiet, default: USBCoalescerConfig().quiet) }
    private var capWindow: Double { Self.window(config.cap, default: USBCoalescerConfig().cap) }
    private var replugWindow: Double { Self.window(config.replug, default: USBCoalescerConfig().replug) }

    private static func window(_ value: Double, default fallback: Double) -> Double {
        value.isFinite ? max(0, value) : fallback
    }

    private func deadline(_ burst: Pending) -> Double {
        min(burst.last + quietWindow, burst.start + capWindow)
    }

    private mutating func closeElapsed(at t: Double) {
        for (key, burst) in open {
            let due = deadline(burst)
            guard t >= due - Self.epsilon else { continue }
            closed.append(Closed(at: due, burst: burst))
            open[key] = nil
        }
    }

    private mutating func takeClosed() -> [USBBurst] {
        let ready = closed.sorted {
            ($0.at, $0.burst.start, $0.burst.edge.rawValue, $0.burst.group ?? -1)
                < ($1.at, $1.burst.start, $1.burst.edge.rawValue, $1.burst.group ?? -1)
        }
        closed.removeAll()
        return ready.compactMap { item in
            let devices = item.burst.members.map(\.device).filter { !USBCategorizer.isBillboard($0) }
            guard !devices.isEmpty else { return nil }
            return USBBurst(edge: item.burst.edge, devices: devices, portGroup: item.burst.group,
                            start: item.burst.start, end: item.burst.last)
        }
    }

    /// Removes the first pending detach member sharing an identity with `identities`; true if one was found.
    private mutating func withdrawPendingDetach(_ identities: [String]) -> Bool {
        let wanted = Set(identities)
        let keys = open.keys.filter { $0.edge == .detached }.sorted { ($0.group ?? -1) < ($1.group ?? -1) }
        for key in keys {
            guard var burst = open[key],
                  let index = burst.members.firstIndex(where: { !wanted.isDisjoint(with: USBIdentity.replugKeys($0.device)) })
            else { continue }
            burst.members.remove(at: index)
            if let first = burst.members.map(\.t).min(), let last = burst.members.map(\.t).max() {
                burst.start = first                     // the window follows the members that remain
                burst.last = last
                open[key] = burst
            } else {
                open[key] = nil
            }
            return true
        }
        return false
    }

    private mutating func pruneDetaches(at t: Double) {
        let window = replugWindow
        recentDetaches = recentDetaches.filter { t - $0.value < window }
    }

    private mutating func record(_ suppression: USBReplugSuppression) {
        suppressed.append(suppression)
        if suppressed.count > Self.suppressedLimit { suppressed.removeFirst(suppressed.count - Self.suppressedLimit) }
    }
}

/// The sound decision for one burst.
public struct USBRuleMatch: Sendable, Equatable {
    /// nil = no rule matched; `sound` is then the mode default (if playForUnlistedDevices).
    public var rule: USBDeviceRule?
    public var device: USBDeviceInfo
    /// serial 8 + productID 4 + vendorID 2 + productName/category 1; 0 = default.
    public var score: Int
    public var sound: SoundRef
    public var volume: Double
    public var priority: SoundPriority

    public init(rule: USBDeviceRule?, device: USBDeviceInfo, score: Int, sound: SoundRef, volume: Double, priority: SoundPriority) {
        self.rule = rule; self.device = device; self.score = score; self.sound = sound; self.volume = volume
        self.priority = priority
    }
}

public enum USBRuleEngine {
    /// Specificity of `match` for `device`, nil if any set field differs (productName: case-insensitive substring).
    ///
    /// - serial (8) compares against the device's plausible serial only (a junk device serial never matches a
    ///   serial rule), trimmed and case-insensitive.
    /// - productName and category share the lowest bit: either or both add 1, so the order serial > product >
    ///   vendor > name/category is strict. A device without a category is categorised on the fly.
    /// - Empty or whitespace-only strings count as unset; an all-unset match scores 0 (a catch-all rule).
    public static func score(_ match: USBMatch, _ device: USBDeviceInfo) -> Int? {
        var score = 0
        if let wanted = RuleMatchText.nonEmpty(match.serial) {
            guard let serial = USBIdentity.plausibleSerial(device.serial),
                  serial.caseInsensitiveCompare(wanted) == .orderedSame else { return nil }
            score += 8
        }
        if let pid = match.productID {
            guard device.productID == pid else { return nil }
            score += 4
        }
        if let vid = match.vendorID {
            guard device.vendorID == vid else { return nil }
            score += 2
        }
        var weak = false
        if let wanted = RuleMatchText.nonEmpty(match.productName) {
            guard RuleMatchText.contains(device.productName, wanted) else { return nil }
            weak = true
        }
        if let category = match.category {
            guard USBCategorizer.effectiveCategory(device) == category else { return nil }
            weak = true
        }
        return score + (weak ? 1 : 0)
    }

    /// Best enabled rule over the burst's devices (ties: non-hub, then earliest). A burst with a hub (or > 2
    /// devices) whose best score ≤ 1 is treated as category .dock. No rule: the mode default when
    /// `playForUnlisted`, else nil. Priority: score ≥ 2 → .usbRule, category → .usbCategory, default → .usbDefault.
    ///
    /// Details:
    /// - Ties after "non-hub, then earliest" go to the earlier rule in the list. Billboards are ignored; a burst
    ///   with no other device decides nothing (nil).
    /// - Dock: every device is re-labelled `.dock` and all enabled rules are scored again (hubs first, then
    ///   earliest); that result wins when it scores at least the plain best (≤ 1), or more than a plain best
    ///   ≥ 2 (e.g. vendor + `.dock` beats vendor). A device-specific rule (≥ 2) for something behind the hub
    ///   still wins. Without any dock-level match a category rule of a member (score 1) still applies. The
    ///   returned `device` is then the hub (or first device) with `category = .dock`; the unlisted default for
    ///   a dock-like burst reports that device too.
    /// - `sound` is the rule's `attach` or `detach` slot as stored: `.packDefault` means the mode pack's
    ///   usb.attach / usb.detach and `.none` stays silent (a matched rule never falls through to the default).
    /// - `volume` = rule volume × mode volume (default: mode volume), clamped to 0…1.
    /// - `settings.enabled` is not consulted: the coordinator only routes bursts while USB Moaner is on.
    public static func decide(_ burst: USBBurst, settings: USBModeSettings) -> USBRuleMatch? {
        let devices = burst.devices.filter { !USBCategorizer.isBillboard($0) }
        guard !devices.isEmpty else { return nil }
        let rules = settings.rules.enumerated().filter { $0.element.enabled }
        let modeVolume = RuleMatchText.unit(settings.volume)

        var plain: Candidate?
        for (deviceIndex, device) in devices.enumerated() {
            for (ruleIndex, rule) in rules {
                guard let score = score(rule.match, device) else { continue }
                let c = Candidate(score: score, device: device, deviceIndex: deviceIndex,
                                  hub: USBCategorizer.isHub(device), ruleIndex: ruleIndex, rule: rule)
                if plain.map({ c.beats($0, preferHub: false) }) ?? true { plain = c }
            }
        }

        let dockLike = devices.contains(where: USBCategorizer.isHub) || devices.count > 2
        var chosen = plain
        var dockRepresentative: USBDeviceInfo?
        if dockLike {
            var docked = devices
            for i in docked.indices { docked[i].category = .dock }
            var dock: Candidate?
            for (deviceIndex, device) in docked.enumerated() {
                for (ruleIndex, rule) in rules {
                    guard let score = score(rule.match, device) else { continue }
                    let c = Candidate(score: score, device: device, deviceIndex: deviceIndex,
                                      hub: USBCategorizer.isHub(devices[deviceIndex]), ruleIndex: ruleIndex, rule: rule)
                    if dock.map({ c.beats($0, preferHub: true) }) ?? true { dock = c }
                }
            }
            let plainScore = plain?.score ?? -1
            if let dock, (plainScore <= 1 && dock.score >= plainScore) || dock.score > plainScore { chosen = dock }
            let hubIndex = devices.firstIndex(where: USBCategorizer.isHub) ?? 0
            dockRepresentative = docked[hubIndex]
        }

        if let chosen {
            let sound = burst.edge == .attached ? chosen.rule.attach : chosen.rule.detach
            let priority: SoundPriority = chosen.score >= 2 ? .usbRule : chosen.score == 1 ? .usbCategory : .usbDefault
            return USBRuleMatch(rule: chosen.rule, device: chosen.device, score: chosen.score, sound: sound,
                                volume: RuleMatchText.unit(chosen.rule.volume) * modeVolume, priority: priority)
        }
        guard settings.playForUnlistedDevices else { return nil }
        return USBRuleMatch(rule: nil, device: dockRepresentative ?? devices[0], score: 0, sound: .packDefault,
                            volume: modeVolume, priority: .usbDefault)
    }

    private struct Candidate {
        var score: Int
        var device: USBDeviceInfo
        var deviceIndex: Int
        var hub: Bool
        var ruleIndex: Int
        var rule: USBDeviceRule

        /// Higher score; then non-hub (dock pass: hub); then earlier device; then earlier rule.
        func beats(_ other: Candidate, preferHub: Bool) -> Bool {
            if score != other.score { return score > other.score }
            if hub != other.hub { return hub == preferHub }
            if deviceIndex != other.deviceIndex { return deviceIndex < other.deviceIndex }
            return ruleIndex < other.ruleIndex
        }
    }
}

/// Small string/number helpers shared by the USB and charger rules.
enum RuleMatchText {
    /// Trimmed string, nil when nil, empty or whitespace-only.
    static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Case- and width-insensitive substring test ("ultra" in "Ultra Fit", full-width letters typed with an IME).
    static func contains(_ haystack: String?, _ needle: String) -> Bool {
        guard let haystack else { return false }
        return haystack.range(of: needle, options: [.caseInsensitive, .widthInsensitive]) != nil
    }

    /// Volume clamped to 0…1 (non-finite → 0).
    static func unit(_ v: Double) -> Double {
        v.isFinite ? min(max(v, 0), 1) : 0
    }
}
