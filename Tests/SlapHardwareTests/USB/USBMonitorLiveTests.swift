// USBMonitorLiveTests.swift — USBDeviceMonitor lifecycle. The default suite never registers notifications;
// the live suite (SLAPHW_LIVE=1) registers on the real registry, read-only: no device is opened, nothing is
// written. Run:  SLAPHW_LIVE=1 make test HERMETIC=1   (or swift test --filter USBMonitorLive + plugin path)
import Foundation
import IOKit
import Testing
@testable import SlapHardware
import SlapCore

/// Collects monitor events from the monitor's queue.
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [USBRawEvent] = []
    func append(_ e: USBRawEvent) { lock.lock(); items.append(e); lock.unlock() }
    var all: [USBRawEvent] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite("USBDeviceMonitor lifecycle (no registration)")
struct USBMonitorLifecycleTests {
    @Test("idle monitor: nothing present, stop() before start() and twice is harmless")
    func idle() {
        let m = USBDeviceMonitor()
        #expect(m.present.isEmpty)
        m.stop()
        m.stop()
        #expect(m.present.isEmpty)
    }

    @Test("onEvent and categorizer are settable from any thread")
    func properties() {
        let m = USBDeviceMonitor()
        #expect(m.onEvent == nil)
        m.onEvent = { _ in }
        #expect(m.onEvent != nil)
        m.categorizer = { _ in .storage }
        #expect(m.categorizer(USBDeviceInfo(entryID: 1, vendorID: 1, productID: 1)) == .storage)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in m.onEvent = nil; _ = m.categorizer }
        #expect(m.onEvent == nil)
    }

    @Test("the queue is a private serial queue distinct per monitor")
    func queues() {
        let a = USBDeviceMonitor(), b = USBDeviceMonitor()
        #expect(a.queue !== b.queue && a.queue.label == "com.biomotion.slapper.usb")
    }

    @Test("enrich of a device that no longer exists returns the input unchanged (registry lookup only)")
    func enrichGone() {
        let m = USBDeviceMonitor()
        m.categorizer = { _ in Issue.record("categorizer must not run for a gone device"); return .other }
        let gone = USBDeviceInfo(entryID: UInt64.max - 7, vendorID: 0x0781, productID: 0x5581, serial: "S",
                                 interfaces: [USBInterfaceTriple(8, 6, 0x50)], category: .storage)
        #expect(m.enrich(gone) == gone)
    }
}

private let liveEnabled = ProcessInfo.processInfo.environment["SLAPHW_LIVE"] == "1"

/// Registered IOUSBHostDevice entry IDs right now, minus captive/internal ones (what the monitor reports).
private func registeredDeviceIDs() -> Set<UInt64> {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS
    else { return [] }
    defer { IOObjectRelease(it) }
    var ids = Set<UInt64>()
    while true {
        let s = IOIteratorNext(it)
        if s == IO_OBJECT_NULL { break }
        let portType = USBRegistry.integer(USBRegistry.property(s, "USBPortType"))
        if !(portType.map(USBDeviceMonitor.ignoredPortTypes.contains) ?? false) { ids.insert(USBRegistry.entryID(s)) }
        IOObjectRelease(s)
    }
    return ids
}

@Suite("USBDeviceMonitor live (SLAPHW_LIVE=1, read-only)", .enabled(if: liveEnabled, "set SLAPHW_LIVE=1"),
       .serialized)
struct USBMonitorLiveTests {
    @Test("start() returns the baseline (= registered devices), emits nothing, stop() clears it",
          .timeLimit(.minutes(1)))
    func baseline() async throws {
        let m = USBDeviceMonitor()
        let log = EventLog()
        m.onEvent = { log.append($0) }
        m.categorizer = { _ in .other }
        let before = registeredDeviceIDs()
        let baseline = m.start()
        let after = registeredDeviceIDs()
        print("LIVE usb baseline: \(baseline.count) device(s): "
              + baseline.map { String(format: "%04lX:%04lX", $0.vendorID, $0.productID) }.joined(separator: " "))
        let ids = Set(baseline.map(\.entryID))
        #expect(ids.count == baseline.count, "entry IDs are unique")
        if before == after { #expect(ids == before, "baseline matches the registry") }
        #expect(baseline.allSatisfy { USBDeviceMonitor.isReported($0) && $0.vendorID >= 0 && $0.productID >= 0 })
        #expect(baseline.allSatisfy { $0.locationID != nil }, "every device behind an xHCI port has a locationID")
        #expect(m.present == baseline)
        #expect(m.start() == baseline, "start() while running returns the current list")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        m.revalidate()                                          // nothing changed: no synthetic detach
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(log.all.isEmpty, "the baseline and a quiet revalidate never produce events")
        m.stop()
        #expect(m.present.isEmpty)
        m.stop()
        // Restart works and gives the same baseline (nothing plugged in meanwhile).
        let again = m.start()
        if registeredDeviceIDs() == after { #expect(Set(again.map(\.entryID)) == ids) }
        m.stop()
        #expect(log.all.isEmpty)
    }

    @Test("start()/stop() from the monitor's own queue do not deadlock", .timeLimit(.minutes(1)))
    func onQueue() {
        let m = USBDeviceMonitor()
        let n = m.queue.sync { () -> Int in
            let b = m.start()
            m.revalidate()
            m.stop()
            return b.count
        }
        #expect(n >= 0 && m.present.isEmpty)
    }

    @Test("enrich reads interfaces of present devices: hubs expose interface class 09", .timeLimit(.minutes(1)))
    func enrichHubs() {
        let m = USBDeviceMonitor()
        var asked = 0
        m.categorizer = { d in asked += 1; return d.deviceClass == 9 ? .hub : .other }
        let baseline = m.start()
        defer { m.stop() }
        for d in baseline {
            let e = m.enrich(d)
            #expect(e.entryID == d.entryID && e.vendorID == d.vendorID && e.serial == d.serial)
            #expect(m.present.first { $0.entryID == d.entryID }?.category == e.category, "enrich updates the cache")
            if d.deviceClass == 9 {
                #expect(e.interfaces.contains { $0.cls == 9 }, "hub \(USBDeviceMonitor.brief(d))")
                #expect(e.category == .hub)
            }
        }
        #expect(asked == baseline.count)
        print("LIVE usb enrich: " + baseline.map { d in
            let e = m.enrich(d)
            return "\(USBDeviceMonitor.brief(d)) ifaces=\(e.interfaces.count) hid=\(e.hidUsages.count)"
        }.joined(separator: " | "))
    }

    @Test("port labels come from the device tree on this Mac", .timeLimit(.minutes(1)))
    func portLabels() {
        let labels = USBDeviceMonitor.portLabels()
        print("LIVE usb port labels: \(labels.sorted { $0.key < $1.key })")
        #expect(!labels.isEmpty)
        #expect(labels.values.allSatisfy { !$0.isEmpty })
    }
}
