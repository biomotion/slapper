// USBCommand.swift — `slapper-hwcheck usb [seconds] [--show-serials]`:
// registry-only listing of attached IOUSBHostDevice identities (USBDeviceMonitor baseline, enriched), then (if
// seconds > 0) every attach/detach with identity, category and port label; exits within seconds + 2.
// Serial numbers are masked unless --show-serials is given (they identify the user's own devices).
import Foundation
import SlapCore
import SlapHardware

func cmdUSB() -> Never {
    let showSerials = args.contains("--show-serials")
    let rest = args.filter { $0 != "--show-serials" }
    let secs = rest.first.flatMap(Double.init) ?? 0
    guard secs >= 0, rest.count <= 1, rest.isEmpty || Double(rest[0]) != nil else {
        fputs("usage: slapper-hwcheck usb [seconds] [--show-serials]\n", stderr)
        exit(64)
    }
    let duration = min(secs, 600)
    let t0 = MonotonicClock.now()
    func stamp(_ t: Double = MonotonicClock.now()) -> String { String(format: "%7.3fs", t - t0) }

    // Hard timeout: whatever happens, exit within seconds + 2.
    let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    watchdog.schedule(deadline: .now() + duration + 2)
    watchdog.setEventHandler { fputs("slapper-hwcheck usb: watchdog timeout\n", stderr); exit(3) }
    watchdog.resume()
    keepAlive.append(watchdog)

    HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }
    let labels = USBDeviceMonitor.portLabels()
    print("port labels: " + (labels.isEmpty ? "(unknown)"
        : labels.keys.sorted().map { "bus \($0) = \(labels[$0]!)" }.joined(separator: ", ")))
    func port(_ d: USBDeviceInfo) -> String {
        guard let g = d.portGroup else { return "port ?" }
        return "bus \(g) \(labels[g] ?? "(no label)")"
    }
    func serial(_ s: String?) -> String {
        guard let s else { return "none" }
        if showSerials { return "\"\(s)\"" }
        return s.count <= 4 ? "<\(s.count) chars>" : "\(s.prefix(2))…\(s.suffix(2)) <\(s.count) chars>"
    }
    func line(_ d: USBDeviceInfo) -> String {
        let ifaces = d.interfaces.map { String(format: "%02lX/%02lX/%02lX", $0.cls & 0xFF, $0.sub & 0xFF, $0.proto & 0xFF) }
        let hid = d.hidUsages.map { "\($0.page)/\($0.usage)" }
        return String(format: "%04lX:%04lX", d.vendorID, d.productID)
            + " \"\(d.productName ?? "?")\" vendor=\"\(d.vendorName ?? "?")\" serial=\(serial(d.serial))"
            + " loc=" + (d.locationID.map { String(format: "0x%08X", $0) } ?? "nil")
            + String(format: " class=0x%02lX", d.deviceClass)
            + " portType=" + (d.portType.map(String.init) ?? "nil")
            + " \(port(d)) ifaces=\(ifaces) hid=\(hid) category=\(d.category?.rawValue ?? "nil")"
            + String(format: " entry=0x%llx", d.entryID)
    }

    let monitor = USBDeviceMonitor()
    keepAlive.append(monitor)
    monitor.onEvent = { ev in
        switch ev.edge {
        case .attached:
            print("\(stamp(ev.t)) ATTACH  \(line(ev.device))")
            // Interfaces enumerate late: enrich after a short quiet window, as the app's coalescer does.
            monitor.queue.asyncAfter(deadline: .now() + 0.6) {
                print("\(stamp()) ENRICH  \(line(monitor.enrich(ev.device)))")
            }
        case .detached:
            print("\(stamp(ev.t)) DETACH  \(line(ev.device))")
        }
    }
    let startT = MonotonicClock.now()
    let baseline = monitor.start()
    let startMs = (MonotonicClock.now() - startT) * 1000
    print(String(format: "baseline: %d device(s) (start() %.1f ms; never events)", baseline.count, startMs))
    for d in baseline { print("  " + line(monitor.enrich(d))) }

    guard duration > 0 else {
        monitor.stop()
        print("present after stop: \(monitor.present.count)")
        exit(0)
    }
    print("listening \(duration) s for attach/detach (read-only) …")
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
        let n = monitor.present.count
        monitor.stop()
        print("\(stamp()) done: \(n) present at end; monitor stopped")
        exit(0)
    }
    dispatchMain()
}
