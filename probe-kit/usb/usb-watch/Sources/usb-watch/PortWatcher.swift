// PortWatcher.swift - physical port layer (undocumented AppleHPMInterface / IOPort objects).
//   * port map: xHCI bus number (locationID >> 24) -> HPM port, joined through the device tree
//     (usb-drdN "function-dock_parent" phandle == HPM "IOFunctionParent<phandle>" key)
//   * polls ConnectionActive / "Plug Event Count" / TransportsActive / authorization keys / Power In
//   * logs interest messages on ports and children, and publish/terminate of IOPortTransportState*
// Everything here is read-only and runs on Core.q.
import Foundation
import IOKit

struct PortSnapshot: Equatable {
    /// Raw registry values (NSNumber / NSString / NSArray), only for keys that exist. Compared with
    /// isEqual and formatted only when something changed: formatting every tick dominated the cost.
    var raw: [String: NSObject]
    static let keys = ["ConnectionActive", "ConnectionCount", "Plug Event Count", "TransportsActive",
                       "TransportsProvisioned", "TransportsUnauthorized", "AuthorizationRequired",
                       "UserAuthorizationStatus", "UserAuthorizationStatusDescription", "IOAccessoryDetect",
                       "ActiveCable", "PlugOrientation", "AccessoryMode", "IOAccessoryUSBConnectString",
                       "IOAccessoryUSBSuperSpeedActive"]
    static func == (a: PortSnapshot, b: PortSnapshot) -> Bool {
        a.raw.count == b.raw.count && a.raw.allSatisfy { k, v in b.raw[k].map { $0.isEqual(v) } ?? false }
    }
    static func format(_ x: NSObject) -> String {
        (x as? NSArray).map { "(" + $0.map { "\($0)" }.joined(separator: ",") + ")" } ?? "\(x)"
    }
    func value(_ k: String) -> String? { raw[k].map(Self.format) }
    var values: [String: String] { raw.mapValues(Self.format) }
    var connectionActive: Bool { (raw["ConnectionActive"] as? NSNumber)?.boolValue ?? false }
}

final class PortWatcher {
    struct Port {
        let name: String                   // "Port-USB-C@1"
        let svc: io_service_t              // retained for the life of the process (3 static services)
        var powerIn: io_service_t          // IOPortFeaturePowerIn child (0 if none)
        var bus: Int?                      // xHCI bus number feeding this port (USB-C only)
        var location: String?              // device-tree "port-location", e.g. "left-front"
        var last: PortSnapshot
        var lastTrigger: [NSObject] = []   // cheap per-tick values; full table is read only when these change
        var lastConnectMs: Double?
        var lastDisconnectMs: Double?
    }

    private(set) var ports: [Port] = []
    private var notePort: IONotificationPortRef?
    private var notes: [io_object_t] = []
    private var iters: [io_iterator_t] = []
    private var timer: DispatchSourceTimer?
    private var pollCount = 0
    private var pollNs: UInt64 = 0

    // MARK: map

    /// bus number -> (dock phandle, drd port-number), read from the xHCI controllers' parents.
    static func controllerMap() -> [(bus: Int, phandle: UInt32?, portNumber: UInt32?, locationID: UInt32)] {
        var out: [(Int, UInt32?, UInt32?, UInt32)] = []
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(root, "IOUSB", &it) == KERN_SUCCESS else { return [] }
        Reg.drain(it) { ctl in
            let loc = UInt32(truncatingIfNeeded: Reg.int(ctl, "locationID") ?? 0)
            var parent: io_registry_entry_t = 0
            var ph: UInt32?, pn: UInt32?
            if IORegistryEntryGetParentEntry(ctl, kIOServicePlane, &parent) == KERN_SUCCESS {
                ph = Reg.dataU32(parent, "function-dock_parent")
                pn = Reg.dataU32(parent, "port-number")
                IOObjectRelease(parent)
            }
            out.append((Int(loc >> 24), ph, pn, loc))
        }
        IOObjectRelease(it)
        return out
    }

    func portName(forBus bus: Int) -> String {
        guard bus >= 0 else { return "unknown-port" }
        guard let p = ports.first(where: { $0.bus == bus }) else { return "bus\(bus)" }
        return p.location.map { "\(p.name) (\($0))" } ?? p.name
    }
    func port(forBus bus: Int) -> Port? { ports.first { $0.bus == bus } }

    // MARK: start

    func start(notificationPort: IONotificationPortRef, pollHz: Double) {
        notePort = notificationPort
        let ctls = Self.controllerMap()
        for c in ctls {
            Log.event("map.controller", String(format: "bus %d locationID=0x%08X dock-phandle=%@ drd-port-number=%@",
                                               c.bus, c.locationID, c.phandle.map { hex($0) } ?? "nil",
                                               c.portNumber.map(String.init) ?? "nil"),
                      ["bus": c.bus, "locationID": c.locationID, "phandle": c.phandle ?? 0, "portNumber": c.portNumber ?? 0])
        }

        var it: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it)
        if kr != KERN_SUCCESS { Log.event("port.error", "IOServiceGetMatchingServices(AppleHPMInterface) kr=\(hex(kr))"); return }
        while case let svc = IOIteratorNext(it), svc != IO_OBJECT_NULL {
            let name = Reg.string(svc, "PortDescription") ?? Reg.name(svc)
            let props = Reg.all(svc) ?? [:]
            let phandles = props.keys.filter { $0.hasPrefix("IOFunctionParent") }
                .compactMap { UInt32($0.dropFirst("IOFunctionParent".count), radix: 16) }
            let portType = Reg.int(svc, "PortType")
            let portNumber = Reg.int(svc, "PortNumber")
            var bus = ctls.first { c in c.phandle.map { phandles.contains($0) } ?? false }?.bus
            if bus == nil, portType == 2 {   // fallback: USB-C port number == drd port-number
                bus = ctls.first { c in c.portNumber.map { Int($0) } == portNumber }?.bus
            }
            let location = (Reg.searchUp(svc, "port-location") as? Data).map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            var powerIn: io_service_t = 0
            Reg.children(svc) { c in
                if IOObjectConformsTo(c, "IOPortFeaturePowerIn") != 0 { IOObjectRetain(c); powerIn = c }
            }
            let p = Port(name: name, svc: svc, powerIn: powerIn, bus: bus, location: location,
                         last: snapshot(svc, powerIn), lastConnectMs: nil, lastDisconnectMs: nil)
            ports.append(p)
            ports[ports.count - 1].lastTrigger = trigger(p)
            Log.event("map.port", "\(name) class=\(Reg.className(svc)) PortType=\(portType ?? -1) bus=\(bus.map(String.init) ?? "-")"
                      + " location=\(location ?? "-") " + describe(p.last),
                      ["port": name, "bus": nn(bus), "location": location ?? "", "class": Reg.className(svc),
                       "state": p.last.values])
            armInterest(svc, label: name, types: [kIOGeneralInterest, kIOBusyInterest])
            Reg.children(svc) { c in armInterest(c, label: "\(name)/\(Reg.name(c))", types: [kIOGeneralInterest]) }
        }
        IOObjectRelease(it)

        // Transport/feature nubs appear and disappear as things are negotiated on a port.
        for cls in ["IOPortTransportState", "IOPortFeature"] {
            for type in [kIOFirstPublishNotification, kIOTerminatedNotification] {
                var mi: io_iterator_t = 0
                let kr2 = IOServiceAddMatchingNotification(notificationPort, type, IOServiceMatching(cls), PortWatcher.matchCB,
                                                           Unmanaged.passUnretained(self).toOpaque(), &mi)
                iterLabels[mi] = "\(cls)|\(type)"   // safe: callbacks are delivered on Core.q, where we are now
                let n = kr2 == KERN_SUCCESS ? Reg.drain(mi) { _ in } : -1
                Log.event("port.arm", "IOServiceAddMatchingNotification(\(cls), \(type)) kr=\(hex(kr2)) baseline=\(n)")
                if kr2 == KERN_SUCCESS { iters.append(mi) }
            }
        }

        let t = DispatchSource.makeTimerSource(queue: Core.q)
        let periodMs = max(10, Int(1000 / max(pollHz, 0.1)))
        t.schedule(deadline: .now(), repeating: .milliseconds(periodMs), leeway: .milliseconds(max(1, periodMs / 10)))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
        Log.event("port.arm", "polling \(ports.count) ports every \(periodMs) ms; \(notes.count) interest notifications armed")
    }

    private var iterLabels: [io_iterator_t: String] = [:]

    private static let matchCB: IOServiceMatchingCallback = { ref, it in
        let me = Unmanaged<PortWatcher>.fromOpaque(ref!).takeUnretainedValue()
        let label = me.iterLabels[it] ?? "?"
        Reg.drain(it) { s in
            let desc = Reg.string(s, "TransportDescription") ?? Reg.string(s, "Description") ?? Reg.name(s)
            let kind = label.hasSuffix(kIOTerminatedNotification) ? "port.nub.gone" : "port.nub.new"
            Log.event(kind, "\(Reg.className(s)) \(desc) Active=\(Reg.bool(s, "Active").map { "\($0)" } ?? "-")"
                      + " AuthorizationStatus=\(Reg.string(s, "AuthorizationStatusDescription") ?? "-")",
                      ["class": Reg.className(s), "desc": desc, "label": label,
                       "props": (Reg.all(s) ?? [:]).filter { !$0.key.hasPrefix("IOGeneralInterest") }])
        }
    }

    private static let interestCB: IOServiceInterestCallback = { _, service, msg, arg in
        Log.event("port.interest", "\(Reg.string(service, "Description") ?? Reg.name(service)) messageType=\(hex(msg))",
                  ["service": Reg.string(service, "Description") ?? Reg.name(service), "messageType": hex(msg),
                   "arg": arg.map { String(UInt(bitPattern: $0), radix: 16) } ?? "nil"])
    }

    private func armInterest(_ svc: io_service_t, label: String, types: [String]) {
        guard let np = notePort else { return }
        for type in types {
            var n: io_object_t = 0
            let kr = IOServiceAddInterestNotification(np, svc, type, PortWatcher.interestCB,
                                                      Unmanaged.passUnretained(self).toOpaque(), &n)
            if kr == KERN_SUCCESS { notes.append(n) }
            else { Log.event("port.error", "IOServiceAddInterestNotification(\(label), \(type)) kr=\(hex(kr))") }
        }
    }

    // MARK: poll

    func snapshot(_ svc: io_service_t, _ powerIn: io_service_t) -> PortSnapshot {
        // One IPC per service (whole property table, ~60-85 us) instead of one IPC per key.
        var raw: [String: NSObject] = [:]
        if let all = Reg.allNS(svc) {
            for k in PortSnapshot.keys { if let x = all[k] as? NSObject { raw[k] = x } }
        }
        if powerIn != 0, let a = Reg.prop(powerIn, "Active") as? NSNumber { raw["PowerIn.Active"] = a }
        return PortSnapshot(raw: raw)
    }

    func describe(_ s: PortSnapshot) -> String {
        ["ConnectionActive", "Plug Event Count", "TransportsActive", "PowerIn.Active", "UserAuthorizationStatusDescription"]
            .map { "\($0)=\(s.value($0) ?? "-")" }.joined(separator: " ")
    }

    /// Polled every tick (measured under a 20 Hz timer: ~15-45 us per single-key IPC when the CPU is
    /// cold, whole property table 0.2-0.8 ms), so read 4 trigger keys + Power In and fetch the full
    /// table only when one of them changed.
    static let triggerKeys = ["ConnectionActive", "Plug Event Count", "TransportsActive", "UserAuthorizationStatus"]
    private func trigger(_ p: Port) -> [NSObject] {
        var v = Self.triggerKeys.map { (Reg.prop(p.svc, $0) as? NSObject) ?? NSNull() }
        if p.powerIn != 0 { v.append((Reg.prop(p.powerIn, "Active") as? NSObject) ?? NSNull()) }
        return v
    }

    private func poll() {
        let a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        for i in ports.indices {
            let trig = trigger(ports[i])
            let same = trig.count == ports[i].lastTrigger.count && zip(trig, ports[i].lastTrigger).allSatisfy { $0.isEqual($1) }
            if same { continue }
            ports[i].lastTrigger = trig
            let now = snapshot(ports[i].svc, ports[i].powerIn)
            let old = ports[i].last
            guard now != old else { continue }
            let changed = Set(now.raw.keys).union(old.raw.keys).filter { k in
                !(now.raw[k].map { v in old.raw[k].map { v.isEqual($0) } ?? false } ?? (old.raw[k] == nil))
            }.sorted()
            let t = Clock.ms()
            if now.connectionActive && !old.connectionActive { ports[i].lastConnectMs = t }
            if !now.connectionActive && old.connectionActive { ports[i].lastDisconnectMs = t }
            ports[i].last = now
            Log.event("port.delta", "\(ports[i].name): " + changed.map { "\($0) \(old.value($0) ?? "-")->\(now.value($0) ?? "-")" }.joined(separator: ", "),
                      ["port": ports[i].name, "bus": nn(ports[i].bus),
                       "changed": Dictionary(uniqueKeysWithValues: changed.map { ($0, ["from": old.value($0) ?? "", "to": now.value($0) ?? ""]) }),
                       "consoleLocked": nn(Reg.consoleLocked)])
        }
        pollNs += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a
        pollCount += 1
    }

    var pollStats: String {
        String(format: "%d polls, mean %.1f us", pollCount, pollCount > 0 ? Double(pollNs) / Double(pollCount) / 1000 : 0)
    }

    func powerInActivePorts() -> [String] {
        ports.filter { ($0.last.raw["PowerIn.Active"] as? NSNumber)?.boolValue == true }.map(\.name)
    }

    func stop() {
        timer?.cancel(); timer = nil
        for n in notes { IOObjectRelease(n) }
        for i in iters { IOObjectRelease(i) }
        for p in ports { IOObjectRelease(p.svc); if p.powerIn != 0 { IOObjectRelease(p.powerIn) } }
        notes = []; iters = []; ports = []
    }
}
