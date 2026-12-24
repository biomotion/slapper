// ArbiterFixture.swift — event builders for the EventArbiter tests (namespaced to stay clear of other suites).
import Foundation
@testable import SlapCore

enum ArbiterFixture {
    static func impact(_ t: Double, intensity: Double = 0.5) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: .accelerometer,
                  kind: .impact(ImpactEvent(time: t, peakG: 0.8, peakJerk: 120, tier: .slap, intensity: intensity)))
    }

    static func usb(_ t: Double, _ edge: USBEdge = .attached, vendor: Int = 0x0781, product: Int = 0x5581,
                    port: Int = 0) -> SlapEvent {
        let device = USBDeviceInfo(entryID: 0x1000 + UInt64(product), vendorID: vendor, productID: product,
                                   locationID: UInt32(port) << 24, category: .storage)
        return SlapEvent(id: 0, time: t, source: .usb,
                         kind: .usb(USBBurst(edge: edge, devices: [device], portGroup: port, start: t, end: t)))
    }

    static func power(_ t: Double, _ edge: PowerEdge = .connected, watts: Int? = 96) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: .power, kind: .power(edge, watts.map { PowerAdapterInfo(watts: $0) }))
    }

    static func lid(_ t: Double, _ transition: LidTransition, via: LidTriggerSource = .angle) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: via == .angle ? .lidAngle : .clamshell,
                  kind: .lid(transition, angle: transition == .closed ? 28 : 22, via: via))
    }

    static func sleep(_ t: Double, _ edge: SleepEdge) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: .systemPower, kind: .sleep(edge))
    }

    static func lock(_ t: Double, _ locked: Bool) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: .screenLock, kind: .screenLock(locked: locked))
    }

    static func tamper(_ t: Double) -> SlapEvent {
        SlapEvent(id: 0, time: t, source: .accelerometer, kind: .tamper(.motion(peakG: 0.2, tiltDegrees: 1)))
    }

    /// The same event, routed later than it happened (e.g. a USB burst after the coalescer's quiet window).
    static func at(_ e: SlapEvent, time: Double) -> SlapEvent {
        var e = e
        e.time = time
        return e
    }

    /// An arbiter launched long before the tests' clock so the startup grace is out of the way.
    static func awake(_ edit: (inout ArbiterConfig) -> Void = { _ in }) -> EventArbiter {
        var c = ArbiterConfig()
        edit(&c)
        return EventArbiter(config: c, launchedAt: -1000)
    }

    static func suppressed(_ reason: String) -> ArbiterVerdict { .suppress(reason: reason) }
}

extension EventArbiter {
    /// admit at the event's own time (the common case in these tests).
    mutating func admit(_ e: SlapEvent, _ p: SoundPriority) -> ArbiterVerdict { admit(e, priority: p, now: e.time) }
    mutating func note(_ e: SlapEvent) { note(e, now: e.time) }
    /// admit an impact at `t` with priority .impact.
    mutating func hit(_ t: Double) -> ArbiterVerdict { admit(ArbiterFixture.impact(t), priority: .impact, now: t) }
}
