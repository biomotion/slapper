import Foundation
import Testing
@testable import SlapCore

@Suite("DebugEventScript grammar")
struct DebugEventScriptTests {
    @Test("the architecture example parses completely, in time order")
    func architectureExample() {
        let s = DebugEventScript.parse(
            "impact=0.8@3,usb.attach:0781:5581@5,lid.close@7,power.connect:96@9,lock@11,tamper@14,unlock@16")
        #expect(s.errors.isEmpty)
        #expect(s.items.map(\.at) == [3, 5, 7, 9, 11, 14, 16])
        #expect(s.items.map(\.raw) == ["impact=0.8@3", "usb.attach:0781:5581@5", "lid.close@7", "power.connect:96@9",
                                        "lock@11", "tamper@14", "unlock@16"])
        guard case .usb(let burst)? = s.items[1].kind else { Issue.record("not usb"); return }
        #expect(burst.edge == .attached)
        #expect(burst.devices.map(\.vendorID) == [0x0781])
        #expect(burst.devices.map(\.productID) == [0x5581])
        #expect(s.items[2].kind == .lid(.closed, angle: nil, via: .angle))
        #expect(s.items[3].kind == .power(.connected, PowerAdapterInfo(watts: 96)))
        #expect(s.items[4].kind == .screenLock(locked: true))
        #expect(s.items[5].kind == .tamper(.motion(peakG: 1, tiltDegrees: 0)))
        #expect(s.items[6].kind == .screenLock(locked: false))
    }

    @Test("impact: default intensity, explicit intensity, tier from the synthetic peak", arguments: [
        ("impact@2", 0.5, ImpactTier.slap),
        ("impact=0@1", 0.0, .tap),
        ("impact=0.1@1", 0.1, .tap),
        ("impact=0.9@1", 0.9, .punch),
        ("impact=1@1", 1.0, .punch),
        (" IMPACT = 0.5 @ 4 ", 0.5, .slap),
    ])
    func impact(spec: String, intensity: Double, tier: ImpactTier) {
        let s = DebugEventScript.parse(spec)
        #expect(s.errors.isEmpty)
        guard case .impact(let e)? = s.items.first?.kind else { Issue.record("no impact for \(spec)"); return }
        #expect(abs(e.intensity - intensity) < 1e-12)
        #expect(e.tier == tier)
        #expect(e.time == s.items[0].at)
        let c = DetectorConfig.preset(.high)
        #expect(abs(e.peakG - (c.ampThreshold + intensity * (c.intensityCeiling - c.ampThreshold))) < 1e-12)
    }

    @Test("a stronger synthetic impact has a higher peak and intensity")
    func impactMonotonic() {
        let a = DebugEventScript.syntheticImpact(intensity: 0.5, at: 0)
        let b = DebugEventScript.syntheticImpact(intensity: 0.9, at: 0)
        #expect(b.peakG > a.peakG && b.intensity > a.intensity)
        #expect(DebugEventScript.syntheticImpact(intensity: .nan, at: 0).intensity == DebugEventScript.defaultImpactIntensity)
        #expect(DebugEventScript.syntheticImpact(intensity: 7, at: 0).intensity == 1)
    }

    @Test("usb forms: bare, ids, 0x ids, serial with colons; unique entry IDs")
    func usb() {
        let s = DebugEventScript.parse("usb.attach@1,usb.detach:05ac:12a8@2,usb.attach:0x05AC:0x12A8:ABC:1@3,usb.attach:1:2:@4")
        #expect(s.errors.isEmpty)
        let bursts = s.items.compactMap { item -> USBBurst? in
            if case .usb(let b)? = item.kind { return b } else { return nil }
        }
        #expect(bursts.count == 4)
        #expect(bursts[0].devices[0].vendorID == 0 && bursts[0].devices[0].productName == "Debug USB device")
        #expect(bursts[1].edge == .detached && bursts[1].devices[0].vendorID == 0x05AC && bursts[1].devices[0].productID == 0x12A8)
        #expect(bursts[2].devices[0].serial == "ABC:1")
        #expect(bursts[3].devices[0].serial == nil)
        #expect(Set(bursts.map { $0.devices[0].entryID }).count == 4)
        #expect(bursts.allSatisfy { $0.start == $0.end && $0.portGroup == nil && $0.devices.count == 1 })
        #expect(bursts.map(\.start) == [1, 2, 3, 4])
    }

    @Test("lid, power, lock, sleep forms")
    func otherKinds() {
        let s = DebugEventScript.parse("lid.open@1,lid.angle=104.5@2,power.connect@3,power.disconnect@4,sleep@5,wake@6")
        #expect(s.errors.isEmpty)
        #expect(s.items[0].kind == .lid(.opened, angle: nil, via: .angle))
        #expect(s.items[1].kind == nil && s.items[1].lidAngle == 104.5)
        #expect(s.items[2].kind == .power(.connected, nil))
        #expect(s.items[3].kind == .power(.disconnected, nil))
        #expect(s.items[4].kind == .sleep(.willSleep))
        #expect(s.items[5].kind == .sleep(.didWake))
    }

    @Test("items are stably sorted by time")
    func ordering() {
        let s = DebugEventScript.parse("lock@5,impact@1,unlock@5,impact=0.9@0.5")
        #expect(s.items.map(\.raw) == ["impact=0.9@0.5", "impact@1", "lock@5", "unlock@5"])
    }

    @Test("empty items and surrounding whitespace are ignored")
    func emptyItems() {
        let s = DebugEventScript.parse(" , impact@1 ,, ,")
        #expect(s.errors.isEmpty)
        #expect(s.items.count == 1)
        #expect(DebugEventScript.parse("").items.isEmpty)
        #expect(DebugEventScript.parse("").errors.isEmpty)
    }

    @Test("bad items are reported with their position and do not stop the rest", arguments: [
        "impact",                    // no time
        "impact@",                   // empty time
        "impact@-1",                 // negative
        "impact@nan",                // not finite
        "impact@inf",
        "impact=1.5@1",              // intensity out of range
        "impact=loud@1",
        "impact:3@1",
        "usb.attach:07811:5581@1",   // 5 hex digits
        "usb.attach:zz:5581@1",
        "usb.attach:0781@1",         // pid missing
        "usb.attach=1@1",
        "lid.angle@1",
        "lid.angle=400@1",
        "lid.open=3@1",
        "power.connect:0@1",
        "power.connect:96:1@1",
        "lock=1@1",
        "slap@1",                    // unknown
        "@1",                        // no name
    ])
    func errors(bad: String) {
        let s = DebugEventScript.parse("impact@1,\(bad),unlock@2")
        #expect(s.errors.count == 1, "\(bad): \(s.errors)")
        #expect(s.errors.first?.hasPrefix("item 2 '\(bad.trimmingCharacters(in: .whitespaces))':") == true, "\(s.errors)")
        #expect(s.items.map(\.raw) == ["impact@1", "unlock@2"])
    }
}

@Suite("DebugEventScript phase B additions")
struct DebugEventScriptPhaseBTests {
    private func device(_ s: DebugEventScript, _ i: Int) -> USBDeviceInfo? {
        guard case .usb(let b)? = s.items[i].kind else { return nil }
        return b.devices.first
    }

    @Test("usb attributes describe the device: name, vendor, hub, class, interfaces, port")
    func usbAttributes() {
        let s = DebugEventScript.parse(
            "usb.attach:05e3:0610;hub;name=USB3.1 Hub;port=1@3,usb.attach:0781:5581:4C53;if=08/06/50;name=Ultra Fit;vendor=SanDisk@3.1,usb.attach:05ac:1234;billboard@3.2,usb.attach:1:2;class=e0;if=e0/01/01;if=ff/0/0@3.3")
        #expect(s.errors.isEmpty, "\(s.errors)")
        let hub = device(s, 0), stick = device(s, 1), bb = device(s, 2), other = device(s, 3)
        #expect(hub?.deviceClass == 0x09)
        #expect(hub?.productName == "USB3.1 Hub")
        #expect(hub?.portGroup == 1)
        #expect(stick?.serial == "4C53")
        #expect(stick?.productName == "Ultra Fit")
        #expect(stick?.vendorName == "SanDisk")
        #expect(stick?.interfaces == [USBInterfaceTriple(8, 6, 0x50)])
        #expect(stick?.portGroup == nil)
        #expect(bb?.deviceClass == 0x11)
        #expect(other?.deviceClass == 0xE0)
        #expect(other?.interfaces == [USBInterfaceTriple(0xE0, 1, 1), USBInterfaceTriple(0xFF, 0, 0)])
        // Two devices on the same port get distinct locationIDs (unique per item) on the same bus.
        let t = DebugEventScript.parse("usb.attach:1:1;port=0@1,usb.attach:1:2;port=0@1")
        let a = device(t, 0)?.locationID, b = device(t, 1)?.locationID
        #expect(a != nil && b != nil && a != b)
        #expect(device(t, 0)?.portGroup == 0 && device(t, 1)?.portGroup == 0)
    }

    @Test("attributes are only for usb items; the serial stops at ';'")
    func attributeScope() {
        let s = DebugEventScript.parse("usb.detach:0781:5581:AB:CD;name=X@2")
        #expect(device(s, 0)?.serial == "AB:CD")
        #expect(device(s, 0)?.productName == "X")
        // A ';' in any other item is still an unknown name.
        #expect(DebugEventScript.parse("lock;x@1").errors.count == 1)
    }

    @Test("power.ac / power.battery are raw snapshots; clamshell.* are clamshell inputs")
    func rawInputs() {
        let s = DebugEventScript.parse("power.ac:96@1,power.battery@2,power.ac@3,clamshell.close@4,clamshell.open@5")
        #expect(s.errors.isEmpty)
        #expect(s.items.allSatisfy { $0.kind == nil && $0.lidAngle == nil })
        #expect(s.items[0].extra == .powerSnapshot(PowerSourceSnapshot(onExternalPower: true, adapter: PowerAdapterInfo(watts: 96))))
        #expect(s.items[1].extra == .powerSnapshot(PowerSourceSnapshot(onExternalPower: false)))
        #expect(s.items[2].extra == .powerSnapshot(PowerSourceSnapshot(onExternalPower: true)))
        #expect(s.items[3].extra == .clamshell(closed: true))
        #expect(s.items[4].extra == .clamshell(closed: false))
        // The ready forms are unchanged.
        let r = DebugEventScript.parse("power.connect:96@1,lid.close@2")
        #expect(r.items.allSatisfy { $0.extra == nil })
    }

    @Test("bad phase B items are reported", arguments: [
        "usb.attach:1:2;port=300@1",
        "usb.attach:1:2;port=x@1",
        "usb.attach:1:2;class=123@1",
        "usb.attach:1:2;if=08/06@1",
        "usb.attach:1:2;if=zz/0/0@1",
        "usb.attach:1:2;name=@1",
        "usb.attach:1:2;speed=fast@1",
        "power.ac:0@1",
        "power.ac:1:2@1",
        "power.battery:5@1",
        "clamshell.close=1@1",
        "clamshell@1",
    ])
    func errors(bad: String) {
        let s = DebugEventScript.parse("impact@1,\(bad),unlock@2")
        #expect(s.errors.count == 1, "\(bad): \(s.errors)")
        #expect(s.items.map(\.raw) == ["impact@1", "unlock@2"])
    }
}
