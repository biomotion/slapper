// DebugAccelScriptTests.swift — (C-app) the phase C `accel=` item of SLAPPER_DEBUG_EVENTS and the routing of
// lock / unlock / tamper items (parsed since phase A, routed in phase C).
import Foundation
import Testing
@testable import SlapCore

@Suite("DebugEventScript accel (phase C)")
struct DebugAccelScriptTests {
    @Test("accel=x:y:z is a resting reading, accel=x:y:z:s a held one; kind nil, extra .accel")
    func accelItems() {
        let s = DebugEventScript.parse("accel=0:0:-1@1, accel=0.3:0:-1:0.3@15, ACCEL = -0.2 : 0.1 : -0.98 : 2 @ 20")
        #expect(s.errors.isEmpty, "\(s.errors)")
        #expect(s.items.map(\.at) == [1, 15, 20])
        #expect(s.items.allSatisfy { $0.kind == nil && $0.lidAngle == nil })
        #expect(s.items[0].extra == .accel(x: 0, y: 0, z: -1, hold: nil))
        #expect(s.items[1].extra == .accel(x: 0.3, y: 0, z: -1, hold: 0.3))
        #expect(s.items[2].extra == .accel(x: -0.2, y: 0.1, z: -0.98, hold: 2))
    }

    @Test("bad accel items are reported, not fatal", arguments: [
        "accel@1", "accel=0:0@1", "accel=0:0:-1:1:2@1", "accel=a:0:-1@1", "accel=9:0:-1@1", "accel=0:0:-8.5@1",
        "accel=0:0:-1:0@1", "accel=0:0:-1:61@1", "accel=0:0:-1:-1@1", "accel=nan:0:-1@1", "accel:0:0:-1@1",
    ])
    func badAccel(spec: String) {
        let s = DebugEventScript.parse(spec + ",impact@2")
        #expect(s.errors.count == 1, "\(spec): \(s.errors)")
        #expect(s.errors.first?.contains("accel") == true)
        #expect(s.items.count == 1)
    }

    @Test("the limits are inclusive: ±8 g, 60 s")
    func limits() {
        let s = DebugEventScript.parse("accel=8:-8:0:60@1")
        #expect(s.errors.isEmpty)
        #expect(s.items.first?.extra == .accel(x: 8, y: -8, z: 0, hold: 60))
        #expect(DebugEventScript.maxScriptedG == 8 && DebugEventScript.maxAccelHold == 60)
    }

    @Test("lowpower.on / lowpower.off are raw inputs (extra), take no value")
    func lowPower() {
        let s = DebugEventScript.parse("lowpower.on@3,lowpower.off@5,lowpower.on=1@6")
        #expect(s.items.map(\.extra) == [.lowPowerMode(true), .lowPowerMode(false)])
        #expect(s.items.allSatisfy { $0.kind == nil })
        #expect(s.errors.count == 1)
    }

    @Test("checkpoint C scripts parse: lock, tamper, lid angles, unlock, accel in one spec")
    func checkpointScript() {
        let s = DebugEventScript.parse("accel=0:0:-1@1,lid.angle=110@1,lock@2,accel=0.4:0:-1:0.3@15,lid.angle=103@16.5,unlock@25,tamper@26")
        #expect(s.errors.isEmpty)
        #expect(s.items.map(\.raw) == ["accel=0:0:-1@1", "lid.angle=110@1", "lock@2", "accel=0.4:0:-1:0.3@15",
                                        "lid.angle=103@16.5", "unlock@25", "tamper@26"])
        #expect(s.items[2].kind == .screenLock(locked: true))
        #expect(s.items[5].kind == .screenLock(locked: false))
        #expect(s.items[6].kind == .tamper(.motion(peakG: 1, tiltDegrees: 0)))
    }
}
