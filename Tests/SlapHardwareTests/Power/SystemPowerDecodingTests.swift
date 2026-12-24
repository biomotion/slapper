// SystemPowerDecodingTests.swift — clamshell bit decoding (only bit0 changes are events), the WillSleep hold
// clamp, which messages need an ack, and the dark-wake test. Pure: no registration.
import Foundation
import Testing
@testable import SlapHardware

@Suite("SystemPowerMonitor decoding")
struct SystemPowerDecodingTests {
    @Test("clamshell argument bits: bit0 closed, bit1 causesSleep", arguments: [
        (UInt(0x0), false, false), (UInt(0x1), true, false), (UInt(0x2), false, true), (UInt(0x3), true, true),
        (UInt(0xFFFF_FFF0), false, false), (UInt(0x7), true, true),
    ])
    func decode(_ bits: UInt, _ closed: Bool, _ sleeps: Bool) {
        #expect(SystemPowerMonitor.decodeClamshell(bits) == ClamshellState(closed: closed, causesSleep: sleeps))
    }

    @Test("a bit0 change is reported with the current causesSleep bit")
    func bit0Change() {
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: false, bits: 0x1) == .clamshell(closed: true, causesSleep: false))
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: false, bits: 0x3) == .clamshell(closed: true, causesSleep: true))
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: true, bits: 0x0) == .clamshell(closed: false, causesSleep: false))
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: true, bits: 0x2) == .clamshell(closed: false, causesSleep: true))
    }

    @Test("bit1-only changes are phantom (e.g. a display attached while the lid is open)")
    func bit1OnlyIsPhantom() {
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: false, bits: 0x2) == nil)
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: true, bits: 0x1) == nil)
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: true, bits: 0x3) == nil)
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: false, bits: 0x0) == nil)
    }

    @Test("unknown previous state: the message is reported")
    func unknownPrevious() {
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: nil, bits: 0x0) == .clamshell(closed: false, causesSleep: false))
        #expect(SystemPowerMonitor.clamshellEvent(previousClosed: nil, bits: 0x3) == .clamshell(closed: true, causesSleep: true))
    }

    @Test("a message sequence yields exactly one closed and one opened event")
    func sequence() {
        // open; display detached (bit1 on); lid closes; display attached (bit1 off, still closed); lid opens
        let messages: [UInt] = [0x2, 0x3, 0x1, 0x1, 0x0, 0x0, 0x2]
        var last: Bool? = false
        var events: [SystemPowerEvent] = []
        for bits in messages {
            if let e = SystemPowerMonitor.clamshellEvent(previousClosed: last, bits: bits) { events.append(e) }
            last = SystemPowerMonitor.decodeClamshell(bits).closed
        }
        #expect(events == [.clamshell(closed: true, causesSleep: true), .clamshell(closed: false, causesSleep: false)])
    }

    @Test("WillSleep hold: nil/negative/NaN/∞ → 0 (ack now), capped at 2 s", arguments: [
        (nil, 0.0), (-1.0, 0.0), (0.0, 0.0), (Double.nan, 0.0), (Double.infinity, 0.0), (0.4, 0.4), (2.0, 2.0), (5.0, 2.0),
    ] as [(Double?, Double)])
    func hold(_ requested: Double?, _ want: Double) {
        #expect(SystemPowerMonitor.clampedHold(requested) == want)
        #expect(SystemPowerMonitor.clampedHold(requested) <= SystemPowerMonitor.maxSleepHold)
    }

    @Test("only CanSystemSleep and WillSleep are acknowledged")
    func acks() {
        #expect(SystemPowerMonitor.requiresAck(SystemPowerMonitor.msgCanSystemSleep))
        #expect(SystemPowerMonitor.requiresAck(SystemPowerMonitor.msgSystemWillSleep))
        for m in [SystemPowerMonitor.msgSystemWillNotSleep, SystemPowerMonitor.msgSystemHasPoweredOn,
                  SystemPowerMonitor.msgSystemWillPowerOn, SystemPowerMonitor.msgSystemCapabilityChange,
                  SystemPowerMonitor.msgClamshellStateChange, 0] {
            #expect(!SystemPowerMonitor.requiresAck(m), "\(SystemPowerMonitor.messageName(m))")
        }
    }

    @Test("constants match the SDK values verified by power_probe")
    func constants() {
        #expect(SystemPowerMonitor.msgSystemWillNotSleep == 0xE000_0290)
        #expect(SystemPowerMonitor.msgSystemWillPowerOn == 0xE000_0320)
        #expect(SystemPowerMonitor.msgSystemCapabilityChange == 0xE000_0340)
        #expect(SystemPowerMonitor.messageName(0xE003_4100) == "ClamshellStateChange")
        #expect(SystemPowerMonitor.messageName(0x1234) == "0x00001234")
    }

    @Test("full wake needs Graphics and Audio", arguments: [
        (UInt32(15), true), (UInt32(0x07), true), (UInt32(0x09), false), (UInt32(0x0B), false), (UInt32(0x0D), false), (UInt32(0), false),
    ])
    func fullWake(_ caps: UInt32, _ full: Bool) {
        #expect(SystemPowerMonitor.isFullWake(caps) == full)
    }
}

@Suite("Power monitors lifecycle (no registration)")
struct PowerMonitorLifecycleTests {
    @Test("stop() before start() and twice is harmless; callbacks are settable from any thread")
    func idle() {
        let q = DispatchQueue(label: "test.power")
        let sys = SystemPowerMonitor(queue: q)
        let src = PowerSourceMonitor(queue: q)
        sys.stop(); sys.stop(); src.stop(); src.stop()
        #expect(sys.onEvent == nil && sys.willSleepHold == nil && src.onChange == nil)
        sys.onEvent = { _ in }
        sys.willSleepHold = { 1.5 }
        src.onChange = { _ in }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in _ = sys.willSleepHold?(); _ = src.onChange }
        #expect(sys.willSleepHold?() == 1.5 && sys.onEvent != nil && src.onChange != nil)
        q.sync { sys.stop(); src.stop() }                       // from the queue itself: no deadlock
    }

    @Test("both monitors can share one queue")
    func sharedQueue() {
        let q = DispatchQueue(label: "test.power.shared")
        let a = SystemPowerMonitor(queue: q), b = PowerSourceMonitor(queue: q), c = SystemPowerMonitor(queue: q)
        q.sync { a.stop(); b.stop(); c.stop() }
        a.stop(); b.stop(); c.stop()
    }
}
