// PowerLiveTests.swift — read-only checks against this Mac's power sources and IOPMrootDomain
// (SLAPHW_LIVE=1). Registering for system power only lets us hear (and ack) sleep messages; nothing here changes
// a power setting or creates an assertion, and nothing can make the Mac sleep.
// Run:  SLAPHW_LIVE=1 make test HERMETIC=1
import Foundation
import Testing
@testable import SlapHardware
import SlapCore

private let liveEnabled = ProcessInfo.processInfo.environment["SLAPHW_LIVE"] == "1"

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite("Power live (SLAPHW_LIVE=1, read-only)", .enabled(if: liveEnabled, "set SLAPHW_LIVE=1"), .serialized)
struct PowerLiveTests {
    @Test("snapshot is consistent", .timeLimit(.minutes(1)))
    func snapshot() {
        let s = PowerSourceMonitor.snapshot()
        print("LIVE power snapshot: AC=\(s.onExternalPower) charging=\(String(describing: s.isCharging)) "
              + "battery=\(String(describing: s.batteryPercent)) watts=\(String(describing: s.adapter?.watts)) "
              + "lowPower=\(s.lowPowerMode)")
        if let p = s.batteryPercent { #expect((0...100).contains(p)) }
        if !s.onExternalPower { #expect(s.adapter == nil) }
        #expect(s.lowPowerMode == ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    @Test("root-domain reads: clamshell, System Capabilities, SleepDisabled", .timeLimit(.minutes(1)))
    func rootDomain() throws {
        let clam = try #require(SystemPowerMonitor.clamshellState(), "a MacBook has AppleClamshellState")
        let caps = try #require(SystemPowerMonitor.systemCapabilities())
        let sleepDisabled = SystemPowerMonitor.sleepDisabled()
        #expect(sleepDisabled != nil, "IOPMrootDomain publishes SleepDisabled")
        print("LIVE root domain: clamshell closed=\(clam.closed) causesSleep=\(clam.causesSleep) caps=\(caps) "
              + "sleepDisabled=\(String(describing: sleepDisabled))")
        #expect(SystemPowerMonitor.isFullWake(caps), "running tests means a full wake")
        _ = clam.closed                                   // may be true in clamshell mode with an external display
    }

    @Test("SystemPowerMonitor registers, stays quiet, deregisters and restarts", .timeLimit(.minutes(1)))
    func systemMonitor() async throws {
        let q = DispatchQueue(label: "test.power.live")
        let m = SystemPowerMonitor(queue: q)
        let events = Box<SystemPowerEvent>()
        m.onEvent = { events.append($0) }
        m.willSleepHold = { 0 }
        #expect(m.start())
        #expect(m.start(), "start() while running is a no-op success")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        m.stop()
        print("LIVE system power events in 1 s: \(events.all)")
        #expect(!events.all.contains(.willSleep), "nothing here makes the Mac sleep")
        #expect(q.sync { m.start() })                      // from its own queue
        q.sync { m.stop() }
        m.stop()
    }

    @Test("PowerSourceMonitor delivers the baseline once, then nothing after stop()", .timeLimit(.minutes(1)))
    func sourceMonitor() async throws {
        let q = DispatchQueue(label: "test.power.sources")
        let m = PowerSourceMonitor(queue: q)
        let snaps = Box<PowerSourceSnapshot>()
        m.onChange = { snaps.append($0) }
        #expect(m.start())
        try await Task.sleep(nanoseconds: 800_000_000)
        let n = snaps.all.count
        #expect(n >= 1, "baseline delivered")
        if let first = snaps.all.first { #expect(first.onExternalPower == PowerSourceMonitor.snapshot().onExternalPower) }
        m.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        let afterStop = snaps.all.count
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(snaps.all.count == afterStop, "no delivery after stop()")
        // A stop() right after start() cancels the queued baseline delivery.
        let m2 = PowerSourceMonitor(queue: q)
        let snaps2 = Box<PowerSourceSnapshot>()
        m2.onChange = { snaps2.append($0) }
        q.sync { _ = m2.start(); m2.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(snaps2.all.isEmpty)
    }
}
