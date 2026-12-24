// DebugEventScript.swift — SLAPPER_DEBUG_EVENTS: synthetic events injected into the app (same path as hardware
// events) for silent on-Mac runtime checks without touching the Mac. The app (B-app) routes impact, usb, lid,
// power, clamshell, sleep and wake; lock, unlock and tamper parse already and are routed in phase C.
import Foundation

/// Grammar (comma-separated items, times in seconds after launch):
///   impact[=<intensity 0…1>]@<t>          e.g. "impact=0.8@3"   (bypasses detector/gate, not cooldown/arbiter)
///   usb.attach[:<vid>:<pid>[:<serial>]][;<attr>…]@<t> / usb.detach…@<t>
///   lid.open@<t> / lid.close@<t> / lid.angle=<deg>@<t>
///   power.connect[:<watts>]@<t> / power.disconnect@<t>
///   power.ac[:<watts>]@<t> / power.battery@<t>            (raw power-source snapshots)
///   clamshell.close@<t> / clamshell.open@<t>              (IOPMrootDomain clamshell messages)
///   lock@<t> / unlock@<t> / tamper@<t> / sleep@<t> / wake@<t>
///   accel=<x>:<y>:<z>[:<seconds>]@<t>                    (scripted accelerometer stream, phase C)
///   lowpower.on@<t> / lowpower.off@<t>                    (Low Power Mode for EnergyPolicy, phase C)
/// Unknown items are reported (not fatal) so a typo shows up in the log.
///
/// Details (parse):
/// - Items are trimmed; empty items (",,", a trailing comma) are ignored. Event names are case-insensitive.
/// - `<t>` is a finite number ≥ 0 (seconds after launch); the last "@" separates it.
/// - impact: intensity defaults to `defaultImpactIntensity`; the synthetic ImpactEvent has `time = t` (the
///   injector re-bases it to its clock), peakG = ampThreshold + intensity·(intensityCeiling − ampThreshold) of
///   the default slider's DetectorConfig and the tier the jerk engine gives that peak (tap < 0.5 ≤ slap < 1.5 ≤ punch).
/// - usb: vid/pid are hex (optional "0x"), 1…4 digits, 0…0xFFFF; the serial is the rest after the third ":"
///   (up to the first ";"). Without ids the device is 0000:0000 "Debug USB device". One device per item,
///   start = end = t, entry IDs unique per item (`debugEntryIDBase` + item index). The app feeds each item to the
///   USB coordinator as one raw IOKit edge, so items close in time coalesce into one burst (a dock).
///   Optional ";"-separated attributes describe the device: `name=<product name>`, `vendor=<vendor name>`,
///   `class=<hex bDeviceClass>`, `hub` (class 09), `billboard` (class 11), `if=<cls>/<sub>/<proto>` (hex, repeatable:
///   one interface each), `port=<0…255>` (xHCI bus: locationID = port << 24 | a per-item low part).
/// - lid.open/lid.close: a ready `.lid` transition (angle nil, via .angle). lid.angle: `kind` is nil and
///   `lidAngle` (0…360) feeds the lid pipeline.
/// - power.connect: watts is a positive integer (adapter info with only `watts`); without it the adapter is nil.
///   power.connect / power.disconnect are ready edges (like lid.open / lid.close). power.ac / power.battery are
///   raw snapshots (`extra`, kind nil) that go through the app's PowerEdgeDetector like kIOPSNotifyPowerSource
///   updates: the first one is only the baseline. power.ac[:<watts>] carries an adapter with those watts.
/// - clamshell.close / clamshell.open: `extra` .clamshell(closed:), kind nil (the lid detector's fallback input).
/// - tamper: `.motion(peakG: 1, tiltDegrees: 0)`; sleep/wake: `.sleep(.willSleep / .didWake)`.
/// - accel: a raw accelerometer reading in g (gravity included, Apple's convention: flat on a desk ≈ 0:0:-1), each
///   axis −8…8. `extra` .accel, kind nil. The app streams synthetic samples at 100 Hz from the first accel item
///   on (the same path as the sensor: slap detector, Anti-Theft tamper detector, Motion Cues). Without
///   `<seconds>` the reading becomes the new resting value; with it (0 < s ≤ 60) the reading is held that long,
///   then the stream returns to the resting value (a push, a tilt, a car accelerating).
/// - lowpower.on / lowpower.off: `extra` .lowPowerMode, kind nil (EnergyPolicy's Low Power Mode input; the overlays
///   pause while it is on).
/// - Items keep their order of appearance, then are stably sorted by `at`.
public struct DebugEventScript: Sendable, Equatable {
    /// Raw inputs that are not SlapEvents (they go through the app's pipelines first).
    public enum Extra: Sendable, Equatable {
        /// "power.ac[:<watts>]" / "power.battery": a power-source snapshot for the PowerEdgeDetector.
        case powerSnapshot(PowerSourceSnapshot)
        /// "clamshell.close" / "clamshell.open": a clamshell state message (bit0).
        case clamshell(closed: Bool)
        /// "accel=x:y:z[:seconds]": a scripted accelerometer reading (g); `hold` nil = the new resting value.
        case accel(x: Double, y: Double, z: Double, hold: Double?)
        /// "lowpower.on" / "lowpower.off": ProcessInfo.isLowPowerModeEnabled as the app sees it.
        case lowPowerMode(Bool)
    }

    /// Largest |axis| of a scripted accelerometer reading (g) and the longest hold (s).
    public static let maxScriptedG = 8.0
    public static let maxAccelHold = 60.0

    public struct Item: Sendable, Equatable {
        public var at: Double
        public var kind: SlapEventKind?
        /// For "lid.angle=…": the angle to feed through the lid pipeline instead of a ready event.
        public var lidAngle: Double?
        /// power.ac / power.battery / clamshell.*: raw inputs (kind is nil).
        public var extra: Extra?
        public var raw: String
        public init(at: Double, kind: SlapEventKind?, lidAngle: Double? = nil, extra: Extra? = nil, raw: String) {
            self.at = at; self.kind = kind; self.lidAngle = lidAngle; self.extra = extra; self.raw = raw
        }
    }

    public var items: [Item]
    public var errors: [String]

    public init(items: [Item], errors: [String]) { self.items = items; self.errors = errors }

    /// Intensity of a bare "impact@t".
    public static let defaultImpactIntensity = 0.5
    /// Synthetic USB entry IDs start here (well above real registry entry IDs' typical range is not needed:
    /// they only have to be unique inside one script).
    public static let debugEntryIDBase: UInt64 = 0xDEB0_0000_0000

    public static func parse(_ spec: String) -> DebugEventScript {
        var items: [Item] = []
        var errors: [String] = []
        let parts = spec.split(separator: ",", omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            let raw = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { continue }
            switch parseItem(raw, index: index) {
            case .success(let item): items.append(item)
            case .failure(let error): errors.append("item \(index + 1) '\(raw)': \(error.message)")
            }
        }
        // Stable sort by time (enumerated order breaks ties).
        let sorted = items.enumerated().sorted { a, b in
            a.element.at != b.element.at ? a.element.at < b.element.at : a.offset < b.offset
        }.map(\.element)
        return DebugEventScript(items: sorted, errors: errors)
    }

    /// The synthetic impact for `intensity` (see the type comment), at time `t`.
    public static func syntheticImpact(intensity: Double, at t: Double) -> ImpactEvent {
        let x = intensity.isFinite ? min(max(intensity, 0), 1) : defaultImpactIntensity
        let c = DetectorConfig.preset(.high)
        let peak = c.ampThreshold + x * (c.intensityCeiling - c.ampThreshold)
        let tier: ImpactTier = peak < c.tapMax ? .tap : (peak < c.slapMax ? .slap : .punch)
        return ImpactEvent(time: t, peakG: peak, peakJerk: 0, tier: tier, intensity: x)
    }

    // MARK: - Private

    private struct ParseError: Error { var message: String }

    private static func parseItem(_ raw: String, index: Int) -> Result<Item, ParseError> {
        guard let atIndex = raw.lastIndex(of: "@") else {
            return .failure(ParseError(message: "missing '@<seconds>'"))
        }
        var body = raw[..<atIndex].trimmingCharacters(in: .whitespaces)
        let timeText = raw[raw.index(after: atIndex)...].trimmingCharacters(in: .whitespaces)
        guard let t = Double(timeText), t.isFinite, t >= 0 else {
            return .failure(ParseError(message: "time '\(timeText)' is not a number ≥ 0"))
        }
        guard !body.isEmpty else { return .failure(ParseError(message: "missing event name")) }

        // usb.*: ";attr" suffixes describe the device (split off before the name/value parse, since they use "=").
        var attributes: [String] = []
        if body.lowercased().hasPrefix("usb."), let semi = body.firstIndex(of: ";") {
            attributes = body[body.index(after: semi)...].split(separator: ";", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            body = body[..<semi].trimmingCharacters(in: .whitespaces)
        }

        // name[=value] or name:arg:arg…
        var name = body
        var value: String?
        var args: [String] = []
        if let eq = body.firstIndex(of: "=") {
            name = String(body[..<eq])
            value = String(body[body.index(after: eq)...])
        } else if let colon = body.firstIndex(of: ":") {
            name = String(body[..<colon])
            args = body[body.index(after: colon)...].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        }
        name = name.trimmingCharacters(in: .whitespaces).lowercased()

        func item(_ kind: SlapEventKind?, lidAngle: Double? = nil, extra: Extra? = nil) -> Result<Item, ParseError> {
            .success(Item(at: t, kind: kind, lidAngle: lidAngle, extra: extra, raw: raw))
        }
        func noArguments() -> ParseError? {
            if value != nil || !args.isEmpty { return ParseError(message: "'\(name)' takes no value") }
            return nil
        }

        switch name {
        case "impact":
            guard args.isEmpty else { return .failure(ParseError(message: "use impact=<intensity>")) }
            var intensity = defaultImpactIntensity
            if let value {
                guard let x = Double(value.trimmingCharacters(in: .whitespaces)), x.isFinite, (0...1).contains(x) else {
                    return .failure(ParseError(message: "intensity '\(value)' must be 0…1"))
                }
                intensity = x
            }
            return item(.impact(syntheticImpact(intensity: intensity, at: t)))

        case "usb.attach", "usb.detach":
            guard value == nil else { return .failure(ParseError(message: "use \(name):<vid>:<pid>[:<serial>]")) }
            var vid = 0, pid = 0
            var serial: String?
            if !args.isEmpty {
                guard args.count >= 2, let v = hexID(args[0]), let p = hexID(args[1]) else {
                    return .failure(ParseError(message: "vendor/product IDs must be 1–4 hex digits (\(name):0781:5581)"))
                }
                vid = v; pid = p
                if args.count > 2 {
                    let s = args[2...].joined(separator: ":")
                    serial = s.isEmpty ? nil : s
                }
            }
            var device = USBDeviceInfo(entryID: debugEntryIDBase + UInt64(index), vendorID: vid, productID: pid,
                                       serial: serial, productName: args.isEmpty ? "Debug USB device" : nil)
            if let error = apply(attributes, to: &device, index: index) { return .failure(error) }
            let edge: USBEdge = name == "usb.attach" ? .attached : .detached
            return item(.usb(USBBurst(edge: edge, devices: [device], portGroup: nil, start: t, end: t)))

        case "lid.open", "lid.close":
            if let e = noArguments() { return .failure(e) }
            return item(.lid(name == "lid.open" ? .opened : .closed, angle: nil, via: .angle))

        case "lid.angle":
            guard args.isEmpty, let value, let deg = Double(value.trimmingCharacters(in: .whitespaces)),
                  deg.isFinite, (0...360).contains(deg) else {
                return .failure(ParseError(message: "use lid.angle=<degrees 0…360>"))
            }
            return item(nil, lidAngle: deg)

        case "power.connect":
            guard value == nil, args.count <= 1 else { return .failure(ParseError(message: "use power.connect[:<watts>]")) }
            var adapter: PowerAdapterInfo?
            if let w = args.first {
                guard let watts = Int(w.trimmingCharacters(in: .whitespaces)), watts > 0 else {
                    return .failure(ParseError(message: "watts '\(w)' must be a positive integer"))
                }
                adapter = PowerAdapterInfo(watts: watts)
            }
            return item(.power(.connected, adapter))

        case "power.disconnect":
            if let e = noArguments() { return .failure(e) }
            return item(.power(.disconnected, nil))

        case "power.ac":
            guard value == nil, args.count <= 1 else { return .failure(ParseError(message: "use power.ac[:<watts>]")) }
            var adapter: PowerAdapterInfo?
            if let w = args.first {
                guard let watts = Int(w.trimmingCharacters(in: .whitespaces)), watts > 0 else {
                    return .failure(ParseError(message: "watts '\(w)' must be a positive integer"))
                }
                adapter = PowerAdapterInfo(watts: watts)
            }
            return item(nil, extra: .powerSnapshot(PowerSourceSnapshot(onExternalPower: true, adapter: adapter)))

        case "power.battery":
            if let e = noArguments() { return .failure(e) }
            return item(nil, extra: .powerSnapshot(PowerSourceSnapshot(onExternalPower: false)))

        case "clamshell.close", "clamshell.open":
            if let e = noArguments() { return .failure(e) }
            return item(nil, extra: .clamshell(closed: name == "clamshell.close"))

        case "lock", "unlock":
            if let e = noArguments() { return .failure(e) }
            return item(.screenLock(locked: name == "lock"))

        case "tamper":
            if let e = noArguments() { return .failure(e) }
            return item(.tamper(.motion(peakG: 1, tiltDegrees: 0)))

        case "sleep", "wake":
            if let e = noArguments() { return .failure(e) }
            return item(.sleep(name == "sleep" ? .willSleep : .didWake))

        case "lowpower.on", "lowpower.off":
            if let e = noArguments() { return .failure(e) }
            return item(nil, extra: .lowPowerMode(name == "lowpower.on"))

        case "accel":
            let usage = ParseError(message: "use accel=<x>:<y>:<z>[:<seconds>] (g, each axis −8…8; seconds 0…60)")
            guard args.isEmpty, let value else { return .failure(usage) }
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
                .map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 3 || parts.count == 4, parts.allSatisfy({ $0?.isFinite == true }) else { return .failure(usage) }
            let v = parts.map { $0! }
            guard v[0...2].allSatisfy({ abs($0) <= maxScriptedG }) else { return .failure(usage) }
            var hold: Double?
            if v.count == 4 {
                guard v[3] > 0, v[3] <= maxAccelHold else { return .failure(usage) }
                hold = v[3]
            }
            return item(nil, extra: .accel(x: v[0], y: v[1], z: v[2], hold: hold))

        default:
            return .failure(ParseError(message: "unknown event '\(name)'"))
        }
    }

    /// The ";attr" list of a usb item (see the type comment). Nil on success.
    private static func apply(_ attributes: [String], to device: inout USBDeviceInfo, index: Int) -> ParseError? {
        for attribute in attributes {
            var key = attribute.lowercased()
            var value = ""
            if let eq = attribute.firstIndex(of: "=") {
                key = attribute[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                value = attribute[attribute.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
            switch key {
            case "name":
                guard !value.isEmpty else { return ParseError(message: "use name=<product name>") }
                device.productName = value
            case "vendor":
                guard !value.isEmpty else { return ParseError(message: "use vendor=<vendor name>") }
                device.vendorName = value
            case "class":
                guard let c = hexByte(value) else { return ParseError(message: "class '\(value)' must be 1–2 hex digits") }
                device.deviceClass = c
            case "hub":
                device.deviceClass = 0x09
            case "billboard":
                device.deviceClass = 0x11
            case "if":
                let parts = value.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3, let c = hexByte(parts[0]), let sub = hexByte(parts[1]), let p = hexByte(parts[2]) else {
                    return ParseError(message: "use if=<class>/<subclass>/<protocol> (hex, e.g. if=08/06/50)")
                }
                device.interfaces.append(USBInterfaceTriple(c, sub, p))
            case "port":
                guard let port = Int(value), (0...255).contains(port) else {
                    return ParseError(message: "port '\(value)' must be 0…255")
                }
                device.locationID = UInt32(port) << 24 | UInt32(0x10_0000 + (index & 0xF_FFFF))
            default:
                return ParseError(message: "unknown usb attribute '\(attribute)' (name=, vendor=, class=, hub, billboard, if=, port=)")
            }
        }
        return nil
    }

    private static func hexByte(_ text: String) -> Int? {
        var s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("0x") { s.removeFirst(2) }
        guard (1...2).contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        return Int(s, radix: 16)
    }

    /// "0781", "0x0781", "5ac" → Int; nil unless 1…4 hex digits.
    private static func hexID(_ text: String) -> Int? {
        var s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("0x") { s.removeFirst(2) }
        guard (1...4).contains(s.count), s.allSatisfy(\.isHexDigit) else { return nil }
        return Int(s, radix: 16)
    }
}
