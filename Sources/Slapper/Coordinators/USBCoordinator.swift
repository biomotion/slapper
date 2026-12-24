// USBCoordinator.swift — USB Moaner input (docs/ARCHITECTURE.md §5.5), confined to the monitor's queue:
//   USBDeviceMonitor raw attach/detach → the SharedArbiter at once (plug jolt: the cable moved, whatever the
//   sound settings) → USBBurstCoalescer (450 ms quiet, 2.5 s cap, 1.5 s replug) driven by a DispatchSourceTimer →
//   enrich each attached member (interfaces, HID usages, category) → one .usb event per burst to the EventHub.
// The rules, sounds, recent devices and learn mode are decided downstream (EventHub, main actor).
//
// Read-only: registry reads and notifications (SlapHardware). SLAPPER_NO_SENSORS=1: no monitor; scripted
// usb.attach / usb.detach items enter `injectRaw` on a private queue and take exactly the same path (their
// category comes from SlapCore's USBCategorizer instead of a registry read).
import Foundation
import SlapCore
@preconcurrency import SlapHardware

final class USBCoordinator: @unchecked Sendable {
    let queue: DispatchQueue
    private let monitor: USBDeviceMonitor?
    private let hub: EventHub
    private let log: LineLogger?
    private let clock: @Sendable () -> Double

    // Queue-confined.
    private var coalescer = USBBurstCoalescer()
    private var timer: DispatchSourceTimer?
    private var monitoring = false

    init(monitor: USBDeviceMonitor?, hub: EventHub, log: LineLogger?,
         clock: @escaping @Sendable () -> Double = { MonotonicClock.now() }) {
        self.monitor = monitor
        self.queue = monitor?.queue ?? DispatchQueue(label: "slapper.usb.scripted", qos: .userInitiated)
        self.hub = hub
        self.log = log
        self.clock = clock
        monitor?.onEvent = { [weak self] raw in self?.handle(raw, scripted: false) }
    }

    /// Starts or stops the monitor (synchronous registration + drain on the monitor queue). Returns the
    /// baseline when it starts (already attached devices never produce an event).
    @discardableResult
    func setMonitoring(_ on: Bool) -> [USBDeviceInfo]? {
        guard let monitor else { return nil }
        if on {
            let baseline = monitor.start()
            queue.async { self.monitoring = true }
            return baseline
        }
        monitor.stop()
        queue.async {
            self.monitoring = false
            let dropped = self.coalescer.flush(at: self.clock())
            self.coalescer.reset()
            self.timer?.cancel()
            self.timer = nil
            if !dropped.isEmpty { self.log?.log("usb: monitor stopped; \(dropped.count) pending burst(s) dropped") }
        }
        return nil
    }

    /// willSleep: pending bursts are dropped (the arbiter absorbs everything until didWake anyway).
    func willSleep() {
        queue.async {
            let pending = self.coalescer.flush(at: self.clock())
            self.coalescer.reset()
            if !pending.isEmpty { self.log?.log("usb: \(pending.count) pending burst(s) dropped at willSleep") }
        }
    }

    /// didWake: re-drain (a terminate missed during sleep becomes a .detached event now).
    func didWake() {
        guard monitor != nil else { return }
        queue.async { if self.monitoring { self.monitor?.revalidate() } }
    }

    /// SLAPPER_DEBUG_EVENTS usb.attach / usb.detach: one raw edge, as IOKit would deliver it.
    func injectRaw(_ edge: USBEdge, _ device: USBDeviceInfo, at t: Double) {
        queue.async { self.handle(USBRawEvent(edge: edge, device: device, t: t), scripted: true) }
    }

    func shutdown() {
        queue.sync {
            timer?.cancel()
            timer = nil
            coalescer.reset()
        }
    }

    // MARK: - Queue

    private func handle(_ raw: USBRawEvent, scripted: Bool) {
        let now = clock()
        // Plug jolt first: the arbiter must know about the cable before the burst's quiet window ends.
        let single = USBBurst(edge: raw.edge, devices: [raw.device], portGroup: raw.device.portGroup, start: raw.t, end: raw.t)
        hub.arbiter.note(SlapEvent(id: hub.ids.next(), time: raw.t, source: scripted ? .debug : .usb, kind: .usb(single)),
                         now: now)
        if scripted {
            log?.log("usb raw \(raw.edge == .attached ? "attach" : "detach") \(EventHub.brief(raw.device)) port=\(raw.device.portGroup.map(String.init) ?? "nil") (scripted; coalescing)")
        }
        coalescer.add(raw.edge, raw.device, at: raw.t)
        for s in coalescer.takeSuppressed() {
            log?.log(String(format: "usb replug suppressed %@ %.2fs after its detach%@", EventHub.brief(s.device),
                            s.sinceDetach, s.cancelledPendingDetach ? " (its pending detach was withdrawn too: silent re-enumeration)" : " (the detach burst had already been routed)"))
        }
        armTimer(now: now)
    }

    private func armTimer(now: Double) {
        guard let deadline = coalescer.nextDeadline else {
            timer?.cancel()
            timer = nil
            return
        }
        let t = timer ?? {
            let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            source.setEventHandler { [weak self] in self?.fire() }
            source.resume()
            return source
        }()
        timer = t
        t.schedule(deadline: .now() + max(0, deadline - now), repeating: .never, leeway: .milliseconds(5))
    }

    private func fire() {
        let now = clock()
        for burst in coalescer.due(at: now) {
            var b = burst
            b.devices = burst.devices.map { enrich($0, edge: burst.edge) }
            let scripted = b.devices.contains { $0.entryID >= DebugEventScript.debugEntryIDBase }
            hub.post(.usb(b), time: b.start, source: scripted ? .debug : .usb)
        }
        armTimer(now: now)
    }

    /// Attached hardware devices: interfaces, HID usages and category from the registry (they enumerate late).
    /// Detached devices keep what was cached at attach. Scripted devices: SlapCore's categorizer only.
    private func enrich(_ device: USBDeviceInfo, edge: USBEdge) -> USBDeviceInfo {
        var d = device
        if edge == .attached, device.entryID < DebugEventScript.debugEntryIDBase, let monitor {
            d = monitor.enrich(device)
        }
        if d.category == nil { d.category = USBCategorizer.categorize(d) }
        return d
    }
}
