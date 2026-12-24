// SystemPowerMessageTests.swift — SystemPowerMonitor's message handling driven through its internal test seams
// (no IOKit registration, no real acks): CanSystemSleep and WillSleep are ALWAYS acked, WillSleep at most 2 s
// late, held acks are released by stop() (also from inside onEvent), only bit0 clamshell changes are events,
// the registry reconcile after wake, and capability changes.
import Foundation
import Testing
@testable import SlapHardware
import SlapCore

/// Ordered record of events and acks, written on the monitor's queue.
private final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(String, Double)] = []
    func add(_ s: String) { lock.lock(); items.append((s, MonotonicClock.now())); lock.unlock() }
    var names: [String] { lock.lock(); defer { lock.unlock() }; return items.map(\.0) }
    func time(of s: String) -> Double? { lock.lock(); defer { lock.unlock() }; return items.first { $0.0 == s }?.1 }
    var acks: [String] { names.filter { $0.hasPrefix("ack:") } }
}

/// Fake registry readers the test can change between messages.
private final class FakeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var _clamshell: ClamshellState? = ClamshellState(closed: false, causesSleep: false)
    private var _caps: UInt32? = 15
    var clamshell: ClamshellState? {
        get { lock.lock(); defer { lock.unlock() }; return _clamshell }
        set { lock.lock(); _clamshell = newValue; lock.unlock() }
    }
    var caps: UInt32? {
        get { lock.lock(); defer { lock.unlock() }; return _caps }
        set { lock.lock(); _caps = newValue; lock.unlock() }
    }
}

private func name(_ e: SystemPowerEvent) -> String {
    switch e {
    case .clamshell(let closed, let sleeps): return "clamshell:\(closed ? "closed" : "open")\(sleeps ? "+sleeps" : "")"
    case .willSleep: return "willSleep"
    case .willNotSleep: return "willNotSleep"
    case .hasPoweredOn: return "hasPoweredOn"
    case .capabilities(let c): return "caps:\(c)"
    }
}

private func makeMonitor(hold: Double?, trace: Trace, registry: FakeRegistry = FakeRegistry(),
                         onEvent extra: ((SystemPowerMonitor, SystemPowerEvent) -> Void)? = nil) -> SystemPowerMonitor {
    let m = SystemPowerMonitor(queue: DispatchQueue(label: "test.power.messages"))
    m.ackSink = { trace.add("ack:\($0)") }
    m.readClamshell = { registry.clamshell }
    m.readCapabilities = { registry.caps }
    m.onEvent = { [unowned m] e in trace.add(name(e)); extra?(m, e) }
    if let hold { m.willSleepHold = { hold } }
    m.startSimulated()
    return m
}

private let P = SystemPowerMonitor.self

@Suite("SystemPowerMonitor message handling (simulated, no registration)")
struct SystemPowerMessageTests {
    @Test("CanSystemSleep is acked at once and is not an event")
    func canSleep() {
        let t = Trace()
        let m = makeMonitor(hold: 2, trace: t)
        m.simulatePower(P.msgCanSystemSleep, argument: 11)
        #expect(t.names == ["ack:11"])
        m.stop()
    }

    @Test("WillSleep without a hold: event first, then the ack, synchronously", arguments: [nil, 0.0, -3.0])
    func willSleepNow(_ hold: Double?) {
        let t = Trace()
        let m = makeMonitor(hold: hold, trace: t)
        m.simulatePower(P.msgSystemWillSleep, argument: 42)
        #expect(t.names == ["willSleep", "ack:42"])
        m.stop()
        #expect(t.acks == ["ack:42"], "stop() does not ack twice")
    }

    @Test("WillSleep held 0.3 s: acked after the hold, not before", .timeLimit(.minutes(1)))
    func willSleepHeld() async throws {
        let t = Trace()
        let m = makeMonitor(hold: 0.3, trace: t)
        let t0 = MonotonicClock.now()
        m.simulatePower(P.msgSystemWillSleep, argument: 7)
        #expect(t.names == ["willSleep"])
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(t.acks.isEmpty)
        try await Task.sleep(nanoseconds: 850_000_000)
        let ackAt = try #require(t.time(of: "ack:7")) - t0
        #expect(ackAt >= 0.29 && ackAt < 0.9, "acked after \(ackAt) s")   // upper bound: scheduler slack under load
        m.stop()
        #expect(t.acks == ["ack:7"])
    }

    @Test("a 10 s hold request is capped: acked within 2 s", .timeLimit(.minutes(1)))
    func holdCapped() async throws {
        let t = Trace()
        let m = makeMonitor(hold: 10, trace: t)
        let t0 = MonotonicClock.now()
        m.simulatePower(P.msgSystemWillSleep, argument: 9)
        try await Task.sleep(nanoseconds: 1_700_000_000)
        #expect(t.acks.isEmpty)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        let ackAt = try #require(t.time(of: "ack:9")) - t0
        #expect(ackAt >= 1.95 && ackAt <= 2.6, "acked after \(ackAt) s")  // deadline 2.0 s + scheduler slack
        m.stop()
    }

    @Test("stop() during a hold acks immediately and exactly once", .timeLimit(.minutes(1)))
    func stopReleasesHold() async throws {
        let t = Trace()
        let m = makeMonitor(hold: 1.5, trace: t)
        m.simulatePower(P.msgSystemWillSleep, argument: 5)
        #expect(t.acks.isEmpty)
        m.stop()
        #expect(t.acks == ["ack:5"])
        try await Task.sleep(nanoseconds: 1_800_000_000)
        #expect(t.acks == ["ack:5"], "the cancelled timer never acks again")
    }

    @Test("stop() from inside onEvent(.willSleep) still acks exactly once", .timeLimit(.minutes(1)))
    func stopFromHandler() async throws {
        let t = Trace()
        let m = makeMonitor(hold: 1, trace: t) { m, e in if e == .willSleep { m.stop() } }
        m.simulatePower(P.msgSystemWillSleep, argument: 3)
        #expect(t.names == ["willSleep", "ack:3"])
        try await Task.sleep(nanoseconds: 1_300_000_000)
        #expect(t.acks == ["ack:3"])
    }

    @Test("a second WillSleep acks the first at once and holds the second", .timeLimit(.minutes(1)))
    func secondWillSleep() async throws {
        let t = Trace()
        let m = makeMonitor(hold: 0.3, trace: t)
        m.simulatePower(P.msgSystemWillSleep, argument: 1)
        m.simulatePower(P.msgSystemWillSleep, argument: 2)
        #expect(t.acks == ["ack:1"])
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(t.acks == ["ack:1", "ack:2"])
        m.stop()
    }

    @Test("WillNotSleep / WillPowerOn / HasPoweredOn are never acked; HasPoweredOn releases a stray hold")
    func noAckMessages() {
        let t = Trace()
        let m = makeMonitor(hold: 0, trace: t)
        m.simulatePower(P.msgSystemWillNotSleep, argument: 20)
        m.simulatePower(P.msgSystemWillPowerOn, argument: 21)
        m.simulatePower(P.msgSystemHasPoweredOn, argument: 22)
        m.simulatePower(0xE000_0310, argument: 23)                  // WillRestart: ignored
        #expect(t.names == ["willNotSleep", "hasPoweredOn"])
        m.stop()
        let t2 = Trace()
        let m2 = makeMonitor(hold: 2, trace: t2)
        m2.simulatePower(P.msgSystemWillSleep, argument: 30)
        m2.simulatePower(P.msgSystemHasPoweredOn, argument: 31)
        #expect(t2.names == ["willSleep", "ack:30", "hasPoweredOn"])
        m2.stop()
    }

    @Test("clamshell messages: only bit0 changes are events")
    func clamshell() {
        let t = Trace()
        let m = makeMonitor(hold: 0, trace: t)                       // registry: open
        for bits: UInt in [0x2, 0x0, 0x3, 0x1, 0x3, 0x0, 0x2] {
            m.simulateInterest(P.msgClamshellStateChange, bits: bits)
        }
        #expect(t.names == ["clamshell:closed+sleeps", "clamshell:open"])
        m.stop()
    }

    @Test("onClamshellBits sees every clamshell message, bit1-only changes included (causesSleep)")
    func clamshellBits() {
        let t = Trace()
        let m = makeMonitor(hold: 0, trace: t)
        m.onClamshellBits = { s in t.add("bits:\(s.closed ? "closed" : "open")\(s.causesSleep ? "+sleeps" : "")") }
        for bits: UInt in [0x3, 0x1, 0x3, 0x0] {
            m.simulateInterest(P.msgClamshellStateChange, bits: bits)
        }
        // The event (bit0) comes first, then the bits; a bit1-only change is bits only.
        #expect(t.names == ["clamshell:closed+sleeps", "bits:closed+sleeps", "bits:closed", "bits:closed+sleeps",
                            "clamshell:open", "bits:open"])
        m.stop()
    }

    @Test("after wake the registry is reconciled once; a late message does not repeat it")
    func reconcileAfterWake() {
        let t = Trace()
        let reg = FakeRegistry()
        let m = makeMonitor(hold: 0, trace: t, registry: reg)
        m.simulateInterest(P.msgClamshellStateChange, bits: 0x3)    // lid closed
        reg.clamshell = ClamshellState(closed: false, causesSleep: false)   // opened while asleep
        m.simulatePower(P.msgSystemHasPoweredOn)
        m.simulateInterest(P.msgClamshellStateChange, bits: 0x0)    // the late message
        #expect(t.names == ["clamshell:closed+sleeps", "hasPoweredOn", "clamshell:open"])
        m.stop()
    }

    @Test("unknown clamshell state at start: a registry read alone is not an event, a message is")
    func unknownAtStart() {
        let t = Trace()
        let reg = FakeRegistry()
        reg.clamshell = nil
        let m = makeMonitor(hold: 0, trace: t, registry: reg)
        reg.clamshell = ClamshellState(closed: false, causesSleep: false)
        m.simulatePower(P.msgSystemWillPowerOn)
        #expect(t.names.isEmpty)
        m.simulateInterest(P.msgClamshellStateChange, bits: 0x1)
        #expect(t.names == ["clamshell:closed"])
        m.stop()
    }

    @Test("System Capabilities: reported only when the value changes (dark wake → full wake)")
    func capabilities() {
        let t = Trace()
        let reg = FakeRegistry()                                     // 15 at start
        let m = makeMonitor(hold: 0, trace: t, registry: reg)
        m.simulatePower(P.msgSystemHasPoweredOn)                     // unchanged
        reg.caps = 0x09                                              // dark wake: CPU|Network
        m.simulatePower(P.msgSystemWillPowerOn)
        m.simulatePower(P.msgSystemWillPowerOn)
        reg.caps = 15
        m.simulateInterest(P.msgSystemCapabilityChange)
        m.simulateInterest(P.msgClamshellStateChange, bits: 0x0)    // no bit0 change, caps unchanged
        reg.caps = nil                                               // unreadable: no event
        m.simulatePower(P.msgSystemHasPoweredOn)
        #expect(t.names == ["hasPoweredOn", "caps:9", "caps:15", "hasPoweredOn"])
        m.stop()
    }

    @Test("after stop() messages are ignored: no events, no acks")
    func afterStop() {
        let t = Trace()
        let m = makeMonitor(hold: 0, trace: t)
        m.stop()
        m.simulatePower(P.msgCanSystemSleep, argument: 1)
        m.simulatePower(P.msgSystemWillSleep, argument: 2)
        m.simulateInterest(P.msgClamshellStateChange, bits: 0x1)
        #expect(t.names.isEmpty)
    }
}
