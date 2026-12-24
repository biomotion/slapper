// USBWatcher.swift - IOUSBHostDevice publish / first-match / terminate, device identity, delayed
// interface + HID enrichment, burst coalescing and rule decisions ("WOULD PLAY", no audio).
// Never opens a device (no user clients) and never keeps a device io_service_t past the callback.
import Foundation
import IOKit
import RuleEngine

final class USBWatcher {
    struct Tracked {
        var id: UInt64
        var device: USBDevice
        var path: String?
        var publishMs: Double?
        var matchMs: Double
        var bsdNames: [String] = []
        var drivers: [String] = []
        var eligible: Bool                 // false: baseline / grace / internal / twin -> no sound
        var note: String
    }

    private let ports: PortWatcher
    private var engine: RuleEngine
    private var coalescer: Coalescer
    private var present: [UInt64: Tracked] = [:]
    private var publishedAt: [UInt64: Double] = [:]
    private var iterKinds: [io_iterator_t: String] = [:]
    private var iters: [io_iterator_t] = []
    private var timer: DispatchSourceTimer?
    private var graceUntilMs = Double.infinity
    private(set) var learned: [String] = []
    private(set) var counts: [String: Int] = [:]

    init(ports: PortWatcher, rules: [Rule], config: CoalescerConfig) {
        self.ports = ports
        self.engine = RuleEngine(rules: rules)
        self.coalescer = Coalescer(config: config)
    }

    // MARK: start (call on Core.q)

    /// `deviceClass` is "IOUSBHostDevice"; the hidden --test-class option swaps in another class (e.g.
    /// IOMedia + a disk image) to drive this whole pipeline without USB hardware.
    func start(notificationPort np: IONotificationPortRef, graceSeconds: Double, deviceClass: String = "IOUSBHostDevice") {
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let regs: [(String, String, String)] = [
            (deviceClass, kIOFirstPublishNotification, "usb.publish"),
            (deviceClass, kIOFirstMatchNotification, "usb.match"),
            (deviceClass, kIOTerminatedNotification, "usb.terminate"),
            ("IOThunderboltSwitch", kIOFirstMatchNotification, "tb.match"),
            ("IOThunderboltSwitch", kIOTerminatedNotification, "tb.terminate"),
        ]
        for (cls, type, kind) in regs {
            var it: io_iterator_t = 0
            let kr = IOServiceAddMatchingNotification(np, type, IOServiceMatching(cls), USBWatcher.cb, ref, &it)
            Log.event("usb.arm", "IOServiceAddMatchingNotification(\(cls), \(type)) kr=\(hex(kr))",
                      ["class": cls, "notification": type, "kr": hex(kr)])
            guard kr == KERN_SUCCESS else { continue }
            iterKinds[it] = kind
            iters.append(it)
            handle(it, baseline: true)     // initial drain = baseline AND arms the notification
        }
        graceUntilMs = Clock.ms() + graceSeconds * 1000
        Log.event("usb.arm", "baseline: \(present.count) USB device(s) present; startup grace \(graceSeconds)s")
    }

    private static let cb: IOServiceMatchingCallback = { ref, it in
        Unmanaged<USBWatcher>.fromOpaque(ref!).takeUnretainedValue().handle(it, baseline: false)
    }

    private func handle(_ it: io_iterator_t, baseline: Bool) {
        let kind = iterKinds[it] ?? "?"
        Reg.drain(it) { s in
            switch kind {
            case "usb.publish": onPublish(s, baseline: baseline)
            case "usb.match": onMatch(s, baseline: baseline)
            case "usb.terminate": onTerminate(s)
            case "tb.match", "tb.terminate": onThunderbolt(s, kind: kind, baseline: baseline)
            default: break
            }
        }
    }

    // MARK: identity

    private func readDevice(_ s: io_service_t) -> USBDevice {
        USBDevice(vid: Reg.int(s, "idVendor") ?? -1, pid: Reg.int(s, "idProduct") ?? -1,
                  serial: Reg.firstString(s, "kUSBSerialNumberString", "USB Serial Number"),
                  name: Reg.firstString(s, "kUSBProductString", "USB Product Name") ?? Reg.name(s),
                  vendor: Reg.firstString(s, "kUSBVendorString", "USB Vendor Name"),
                  locationID: Reg.int(s, "locationID").map { UInt32(truncatingIfNeeded: $0) } ?? USBDevice.unknownLocationID,
                  deviceClass: Reg.int(s, "bDeviceClass") ?? -1)
    }

    private func brief(_ d: USBDevice) -> String {
        "\(d.model) \"\(d.name ?? "?")\" vendor=\"\(d.vendor ?? "?")\" serial=\(d.serial.map { "\"\($0)\"" } ?? "nil")"
            + String(format: " loc=0x%08X class=0x%02X", d.locationID, d.deviceClass & 0xFF)
    }

    private func identityFields(_ d: USBDevice) -> [String: Any] {
        ["vid": hex16(d.vid), "pid": hex16(d.pid), "serial": nn(d.serial), "validSerial": nn(d.validSerial),
         "name": nn(d.name), "vendor": nn(d.vendor), "locationID": String(format: "0x%08X", d.locationID),
         "bDeviceClass": d.deviceClass, "identityKey": d.identityKey, "bus": d.group, "port": ports.portName(forBus: d.group),
         "category": nn(d.category)]
    }

    private func sincePortConnect(_ d: USBDevice, now: Double) -> Double? {
        ports.port(forBus: d.group)?.lastConnectMs.map { now - $0 }
    }

    // MARK: events

    private func onPublish(_ s: io_service_t, baseline: Bool) {
        let id = Reg.entryID(s), t = Clock.ms()
        if baseline { return }
        publishedAt[id] = t
        let d = readDevice(s)
        let sinceConnect = sincePortConnect(d, now: t)
        Log.event("usb.publish", "\(hexID(id)) \(brief(d)) port=\(ports.portName(forBus: d.group))"
                  + (sinceConnect.map { String(format: " +%.0f ms after port ConnectionActive", $0) } ?? ""),
                  identityFields(d).merging(["entryID": hexID(id), "sincePortConnectMs": nn(sinceConnect),
                                             "consoleLocked": nn(Reg.consoleLocked)]) { a, _ in a })
    }

    private func onMatch(_ s: io_service_t, baseline: Bool) {
        let id = Reg.entryID(s), t = Clock.ms()
        var d = readDevice(s)
        let props = Reg.all(s) ?? [:]
        let portType = Reg.int(s, "USBPortType")
        let inGrace = !baseline && t < graceUntilMs
        let twin = d.vid < 0 ? nil :   // only real USB IDs can be twins (legacy duplicate nubs)
            present.values.first { $0.device.vid == d.vid && $0.device.pid == d.pid && $0.device.locationID == d.locationID }
        let e = enrich(id, service: s) ?? Enrichment()
        d.interfaces = e.ifaces; d.hid = e.hid
        d.category = Categorizer.categorize(vid: d.vid, deviceClass: d.deviceClass, interfaces: d.interfaces, hid: d.hid)

        var note = "ok"
        if baseline { note = "baseline" } else if inGrace { note = "startup-grace" }
        else if portType == 1 || portType == 2 { note = "internal/captive (USBPortType=\(portType!))" }
        else if let twin { note = "twin of \(hexID(twin.id))" }
        let eligible = note == "ok"
        present[id] = Tracked(id: id, device: d, path: Reg.path(s), publishMs: publishedAt.removeValue(forKey: id),
                              matchMs: t, bsdNames: e.bsd, drivers: e.drivers, eligible: eligible, note: note)
        counts[baseline ? "baseline" : "attach", default: 0] += 1

        let pub = present[id]!.publishMs
        let sinceConnect = sincePortConnect(d, now: t)
        var text = "\(hexID(id)) \(brief(d)) USBPortType=\(portType.map(String.init) ?? "nil") speed=\(Reg.int(s, "USBSpeed").map(String.init) ?? "nil")"
            + " port=\(ports.portName(forBus: d.group)) ifaces=\(e.ifaces.count) hid=\(e.hid.count) cat=\(d.category ?? "?") [\(note)]"
        if let pub { text += String(format: " publish->match %.1f ms", t - pub) }
        if let sinceConnect { text += String(format: " plug->match %.0f ms", sinceConnect) }
        var fields = identityFields(d)
        fields["entryID"] = hexID(id)
        fields["note"] = note
        fields["USBPortType"] = nn(portType)
        fields["publishToMatchMs"] = nn(pub.map { t - $0 })
        fields["sincePortConnectMs"] = nn(sinceConnect)
        fields["consoleLocked"] = nn(Reg.consoleLocked)
        fields["conformsIOUSBDevice"] = IOObjectConformsTo(s, "IOUSBDevice") != 0
        fields["interfaces"] = e.ifaces.map { [$0.cls, $0.sub, $0.proto] }
        fields["hid"] = e.hid.map { [$0.page, $0.usage] }
        fields["drivers"] = e.drivers
        fields["props"] = props
        Log.event(baseline ? "usb.baseline" : "usb.attach", text, fields)

        guard !baseline else { return }
        // Interfaces / HID nodes / media appear asynchronously: sample the subtree a few times.
        for delay in [150, 500, 1500, 4000] {
            Core.q.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in self?.resample(id, afterMs: delay) }
        }
        if eligible { feed(coalescer.ingest(.attach, id: id, device: d, at: Clock.s())) }
    }

    private func onTerminate(_ s: io_service_t) {
        let id = Reg.entryID(s), t = Clock.ms()
        // Are properties still readable on the terminated object? (decides whether identity must be cached)
        var dict: Unmanaged<CFMutableDictionary>?
        let propsKr = IORegistryEntryCreateCFProperties(s, &dict, kCFAllocatorDefault, 0)
        let propCount = (dict?.takeRetainedValue() as NSDictionary?)?.count ?? 0
        let readable = propsKr == KERN_SUCCESS && propCount > 0
        publishedAt[id] = nil
        guard let tr = present.removeValue(forKey: id) else {
            Log.event("usb.detach", "\(hexID(id)) (not tracked; propsOnTerminate=\(propCount))", ["entryID": hexID(id), "tracked": false])
            return
        }
        counts["detach", default: 0] += 1
        var fields = identityFields(tr.device)
        fields["entryID"] = hexID(id)
        fields["presentForMs"] = t - tr.matchMs
        fields["propsReadableOnTerminate"] = readable
        fields["propsKrOnTerminate"] = hex(propsKr)
        fields["propCountOnTerminate"] = propCount
        fields["consoleLocked"] = nn(Reg.consoleLocked)
        Log.event("usb.detach", "\(hexID(id)) \(brief(tr.device)) cat=\(tr.device.category ?? "?") present \(Int(t - tr.matchMs)) ms"
                  + " propsOnTerminate=\(propCount) (kr=\(hex(propsKr))) [\(tr.eligible ? "ok" : tr.note)]", fields)
        if tr.eligible { feed(coalescer.ingest(.detach, id: id, device: tr.device, at: Clock.s())) }
    }

    private func onThunderbolt(_ s: io_service_t, kind: String, baseline: Bool) {
        let depth = Reg.int(s, "Depth") ?? -1
        let text = "\(Reg.className(s)) depth=\(depth) vendor=\"\(Reg.string(s, "Device Vendor Name") ?? "?")\""
            + " model=\"\(Reg.string(s, "Device Model Name") ?? "?")\" UID=\(Reg.int(s, "UID").map(String.init) ?? "nil")"
        Log.event(baseline ? "tb.baseline" : (kind == "tb.match" ? "tb.attach" : "tb.detach"), text,
                  ["class": Reg.className(s), "depth": depth, "entryID": hexID(Reg.entryID(s)),
                   "vendorName": nn(Reg.string(s, "Device Vendor Name")), "modelName": nn(Reg.string(s, "Device Model Name")),
                   "UID": nn(Reg.int(s, "UID"))])
    }

    // MARK: enrichment

    struct Enrichment { var ifaces: [InterfaceTriple] = []; var hid: [HIDUsage] = []; var bsd: [String] = []; var drivers: [String] = [] }

    /// nil when the registry entry no longer exists (device already terminated); callers keep their cached enrichment.
    private func enrich(_ id: UInt64, service: io_service_t? = nil) -> Enrichment? {
        var r = Enrichment()
        var hid = Set<HIDUsage>(), drivers = Set<String>()
        let svc = service ?? Reg.service(id: id)
        guard svc != IO_OBJECT_NULL else { return nil }
        func walk(_ e: io_registry_entry_t, depth: Int, isRoot: Bool) {
            if !isRoot && IOObjectConformsTo(e, "IOUSBHostDevice") != 0 { return }   // downstream device behind a hub
            if IOObjectConformsTo(e, "IOUSBHostInterface") != 0 {
                r.ifaces.append(InterfaceTriple(Reg.int(e, "bInterfaceClass") ?? -1, Reg.int(e, "bInterfaceSubClass") ?? -1,
                                                Reg.int(e, "bInterfaceProtocol") ?? -1))
            } else if !isRoot {
                drivers.insert(Reg.className(e))
            }
            if let p = Reg.int(e, "PrimaryUsagePage"), let u = Reg.int(e, "PrimaryUsage") { hid.insert(HIDUsage(p, u)) }
            if IOObjectConformsTo(e, "IOMedia") != 0, Reg.bool(e, "Whole") == true, let b = Reg.string(e, "BSD Name") { r.bsd.append(b) }
            if depth < 16 { Reg.children(e) { walk($0, depth: depth + 1, isRoot: false) } }
        }
        walk(svc, depth: 0, isRoot: true)
        if service == nil { IOObjectRelease(svc) }
        r.hid = hid.sorted { ($0.page, $0.usage) < ($1.page, $1.usage) }
        r.drivers = drivers.sorted()
        return r
    }

    private func resample(_ id: UInt64, afterMs: Int) {
        guard var tr = present[id], let e = enrich(id) else { return }
        let changed = e.ifaces != tr.device.interfaces || e.hid != tr.device.hid || e.bsd != tr.bsdNames
        tr.device.interfaces = e.ifaces; tr.device.hid = e.hid; tr.bsdNames = e.bsd; tr.drivers = e.drivers
        tr.device.category = Categorizer.categorize(vid: tr.device.vid, deviceClass: tr.device.deviceClass,
                                                    interfaces: e.ifaces, hid: e.hid)
        present[id] = tr
        Log.event("usb.enrich", "\(hexID(id)) +\(afterMs) ms ifaces=\(e.ifaces.map { String(format: "%02X/%02X/%02X", $0.cls & 0xFF, $0.sub & 0xFF, $0.proto & 0xFF) })"
                  + " hid=\(e.hid.map { "\($0.page)/\($0.usage)" }) bsd=\(e.bsd) cat=\(tr.device.category ?? "?")\(changed ? " (changed)" : "")",
                  ["entryID": hexID(id), "afterMs": afterMs, "changed": changed, "category": nn(tr.device.category),
                   "interfaces": e.ifaces.map { [$0.cls, $0.sub, $0.proto] }, "hid": e.hid.map { [$0.page, $0.usage] },
                   "bsd": e.bsd, "drivers": e.drivers])
    }

    // MARK: coalescing + decisions

    private func feed(_ outs: [CoalescerOutput]) {
        for o in outs {
            switch o {
            case .burst(var b):
                if b.kind == .attach {      // refresh categories now that interfaces had time to appear
                    for i in b.members.indices {
                        guard let e = enrich(b.members[i].id) else { continue }   // gone: keep enrichment cached at attach
                        var d = b.members[i].device
                        d.interfaces = e.ifaces; d.hid = e.hid
                        d.category = Categorizer.categorize(vid: d.vid, deviceClass: d.deviceClass, interfaces: e.ifaces, hid: e.hid)
                        b.members[i].device = d
                        present[b.members[i].id]?.device = d
                    }
                }
                let dec = engine.decide(b)
                counts["decision", default: 0] += 1
                let dur = ((b.closedAt ?? b.last) - b.start) * 1000
                Log.event("rule.decision", "\(b.kind.rawValue) burst port=\(ports.portName(forBus: b.group)) members=\(b.members.count)"
                          + String(format: " span=%.0f ms closedBy=%@", dur, b.closedBy?.rawValue ?? "?")
                          + " -> WOULD PLAY \(dec.sound ?? "(nothing)") score=\(dec.score) prio=\(dec.priority)"
                          + (dec.usedDockFallback ? " [dock fallback]" : "") + " for \(dec.device.map { "\($0.model) \"\($0.name ?? "?")\"" } ?? "-")",
                          ["kind": b.kind.rawValue, "group": b.group, "members": b.members.map { hexID($0.id) },
                           "memberIdentities": b.members.map(\.device.identityKey), "spanMs": dur,
                           "closedBy": b.closedBy?.rawValue ?? "?", "sound": nn(dec.sound), "score": dec.score,
                           "priority": dec.priority, "dockFallback": dec.usedDockFallback,
                           "rule": nn(dec.rule?.jsonLine()), "chosen": nn(dec.device?.identityKey)])
                if b.kind == .attach {
                    for m in b.members where !m.device.isBillboard {
                        let line = Rule.suggested(for: m.device).jsonLine()
                        learned.append(line)
                        Log.event("learn", line, ["rule": line, "entryID": hexID(m.id)])
                    }
                }
            case .suppressedReplug(let m, let since):
                counts["suppressedReplug", default: 0] += 1
                Log.event("rule.suppressed", "attach \(m.device.identityKey) \(String(format: "%.0f", since * 1000)) ms after its detach (replug/re-enumeration)",
                          ["identityKey": m.device.identityKey, "sinceDetachMs": since * 1000, "entryID": hexID(m.id)])
            case .cancelledDetach(let m):
                Log.event("rule.cancelled", "pending detach of \(m.device.identityKey) withdrawn (device came back)",
                          ["identityKey": m.device.identityKey, "entryID": hexID(m.id)])
            }
        }
        rescheduleTimer()
    }

    private func rescheduleTimer() {
        timer?.cancel(); timer = nil
        guard let deadline = coalescer.nextDeadline() else { return }
        let t = DispatchSource.makeTimerSource(queue: Core.q)
        t.schedule(deadline: .now() + max(0, deadline - Clock.s()) + 0.001, leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.feed(self.coalescer.tick(at: Clock.s()))
        }
        t.resume()
        timer = t
    }

    /// Volume -> USB device correlation: DA's DADevicePath starts with the device's IOService path.
    func owner(ofDevicePath path: String) -> Tracked? {
        present.values.filter { $0.path.map { path.hasPrefix($0) } ?? false }.max { ($0.path?.count ?? 0) < ($1.path?.count ?? 0) }
    }

    func stop() {
        feed(coalescer.flush(at: Clock.s()))
        timer?.cancel(); timer = nil
        for it in iters { IOObjectRelease(it) }
        iters = []
    }
}
