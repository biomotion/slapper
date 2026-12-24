import Foundation
import Testing
@testable import RuleEngine

// Fixtures ---------------------------------------------------------------------------------------

let stick = USBDevice(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243", name: "Ultra",
                      locationID: 0x0110_0000, interfaces: [InterfaceTriple(8, 6, 0x50)], category: "storage")
let otherStickSameModel = USBDevice(vid: 0x0781, pid: 0x5581, serial: "4C530009999999999999", name: "Ultra",
                                    locationID: 0x0110_0000, category: "storage")
let junkSerialStick = USBDevice(vid: 0x0781, pid: 0x5581, serial: "0123456789ABCDEF", locationID: 0x0020_0000,
                                category: "storage")
let keyboard = USBDevice(vid: 0x046D, pid: 0xC31C, name: "USB Keyboard", locationID: 0x0010_0000,
                         hid: [HIDUsage(1, 6)], category: "keyboard")
let hub2 = USBDevice(vid: 0x2109, pid: 0x2817, name: "USB2.0 Hub", locationID: 0x0110_0000, deviceClass: 9, category: "hub")
let hub3 = USBDevice(vid: 0x2109, pid: 0x0817, name: "USB3.0 Hub", locationID: 0x0120_0000, deviceClass: 9, category: "hub")
let billboard = USBDevice(vid: 0x2109, pid: 0x0103, name: "Billboard", locationID: 0x0113_0000, deviceClass: 0x11,
                          category: "billboard")
let ethernet = USBDevice(vid: 0x0BDA, pid: 0x8153, name: "USB 10/100/1000 LAN", locationID: 0x0121_0000,
                         interfaces: [InterfaceTriple(2, 6, 0)], category: "network")

let rules: [Rule] = [
    Rule(sound: "default.wav"),
    Rule(category: "storage", sound: "storage.wav"),
    Rule(vid: 0x0781, sound: "sandisk-any.wav"),
    Rule(vid: 0x0781, pid: 0x5581, sound: "ultra-model.wav"),
    Rule(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243", sound: "my-own-stick.wav"),
    Rule(category: "dock", sound: "dock.wav"),
    Rule(category: "keyboard", on: [.attach], sound: "keyboard-in.wav"),
]

func closedBursts(_ outs: [CoalescerOutput]) -> [Burst] {
    outs.compactMap { if case .burst(let b) = $0 { return b } else { return nil } }
}

// Specificity --------------------------------------------------------------------------------------

@Suite("Rule specificity: serial > pid > vid > category > default")
struct SpecificityTests {
    let engine = RuleEngine(rules: rules)

    func decide(_ d: USBDevice, _ kind: EventKind = .attach) -> Decision {
        engine.decide(Burst(kind: kind, group: d.group, start: 0, last: 0,
                            members: [BurstMember(id: 1, device: d, t: 0)]))
    }

    @Test func exactSerialWins() {
        let d = decide(stick)
        #expect(d.sound == "my-own-stick.wav")
        #expect(d.score == 8 + 4 + 2)
        #expect(d.priority == 100)
    }

    @Test func sameModelDifferentSerialFallsBackToModelRule() {
        #expect(decide(otherStickSameModel).sound == "ultra-model.wav")
    }

    @Test func junkSerialNeverMatchesASerialRule() {
        #expect(!Serial.isPlausible("0123456789ABCDEF"))
        #expect(!Serial.isPlausible("000000000000"))
        #expect(Serial.isPlausible("4C530001230512116243"))
        #expect(junkSerialStick.validSerial == nil)
        #expect(junkSerialStick.identityKey == "0781:5581@00200000")
        #expect(decide(junkSerialStick).sound == "ultra-model.wav")
    }

    @Test func vendorThenCategoryThenDefault() {
        #expect(decide(USBDevice(vid: 0x0781, pid: 0x1234, category: "storage")).sound == "sandisk-any.wav")
        #expect(decide(USBDevice(vid: 0x1234, pid: 0x1234, category: "storage")).sound == "storage.wav")
        let d = decide(USBDevice(vid: 0x1234, pid: 0x1234, category: "other"))
        #expect(d.sound == "default.wav")
        #expect(d.priority == 20)
    }

    @Test func onFilterRestrictsEventKind() {
        #expect(decide(keyboard, .attach).sound == "keyboard-in.wav")
        #expect(decide(keyboard, .detach).sound == "default.wav")
    }

    @Test func noRulesMeansNoSound() {
        let d = RuleEngine(rules: []).decide(Burst(kind: .attach, group: 0, start: 0, last: 0,
                                                   members: [BurstMember(id: 1, device: keyboard, t: 0)]))
        #expect(d.sound == nil)
        #expect(d.score == -1)
        #expect(d.priority == 0)
    }
}

// Coalescing ---------------------------------------------------------------------------------------

@Suite("Burst coalescing (quiet 450 ms, cap 2.5 s)")
struct CoalescingTests {
    @Test func dockBurstIsOneDecisionAndUsesDockRule() throws {
        var c = Coalescer()
        var outs: [CoalescerOutput] = []
        outs += c.ingest(.attach, id: 1, device: hub2, at: 10.00)
        outs += c.ingest(.attach, id: 2, device: hub3, at: 10.12)
        outs += c.ingest(.attach, id: 3, device: billboard, at: 10.30)
        outs += c.ingest(.attach, id: 4, device: ethernet, at: 10.70)
        #expect(closedBursts(outs).isEmpty)
        #expect(abs(c.nextDeadline()! - 11.15) < 1e-9)
        #expect(closedBursts(c.tick(at: 11.10)).isEmpty)          // still inside the quiet window
        let bursts = closedBursts(c.tick(at: 11.15))
        #expect(bursts.count == 1)
        let b = try #require(bursts.first)
        #expect(b.members.map(\.id) == [1, 2, 3, 4])
        #expect(b.closedBy == .quiet)
        let d = RuleEngine(rules: rules).decide(b)
        #expect(d.sound == "dock.wav")
        #expect(d.usedDockFallback)
    }

    @Test func specificDeviceInsideDockBeatsDockRule() throws {
        var c = Coalescer()
        _ = c.ingest(.attach, id: 1, device: hub2, at: 0)
        _ = c.ingest(.attach, id: 2, device: stick, at: 0.2)       // the user's own stick behind the hub
        let b = try #require(closedBursts(c.tick(at: 1.0)).first)
        #expect(RuleEngine(rules: rules).decide(b).sound == "my-own-stick.wav")
    }

    @Test func capClosesAnEndlessTrickle() {
        var c = Coalescer()
        var closed: [Burst] = []
        var t = 0.0
        var id: UInt64 = 0
        while t <= 4.0 {                                           // a new device every 0.4 s (< quiet)
            id += 1
            closed += closedBursts(c.ingest(.attach, id: id, device: USBDevice(vid: 1, pid: Int(id), locationID: 0x0110_0000), at: t))
            t += 0.4
        }
        closed += closedBursts(c.flush(at: t))
        #expect(closed.first?.closedBy == .cap)
        #expect(closed.first.map { $0.last - $0.start }! <= 2.5 + 1e-9)
        #expect(closed.flatMap(\.members).count == Int(id))       // nobody lost
    }

    @Test func differentPortsAreSeparateBursts() {
        var c = Coalescer()
        _ = c.ingest(.attach, id: 1, device: keyboard, at: 0)      // bus 0
        _ = c.ingest(.attach, id: 2, device: stick, at: 0.1)       // bus 1
        let bursts = closedBursts(c.tick(at: 1))
        #expect(bursts.count == 2)
        #expect(Set(bursts.map(\.group)) == [0, 1])
    }
}

// Replug suppression ----------------------------------------------------------------------------------

@Suite("Replug suppression (1.5 s)")
struct ReplugTests {
    @Test func reEnumerationInsideQuietWindowIsSilent() {
        var c = Coalescer()
        var outs = c.ingest(.detach, id: 1, device: stick, at: 0)
        outs += c.ingest(.attach, id: 2, device: stick, at: 0.3)   // new entry ID, same identity
        #expect(outs.contains { if case .cancelledDetach(let m) = $0 { return m.id == 1 } else { return false } })
        #expect(outs.contains { if case .suppressedReplug(let m, _) = $0 { return m.id == 2 } else { return false } })
        #expect(closedBursts(c.tick(at: 5)).isEmpty)
        #expect(c.openBurstCount == 0)
    }

    @Test func detachAlreadyPlayedThenQuickReattachIsSuppressed() {
        var c = Coalescer()
        _ = c.ingest(.detach, id: 1, device: stick, at: 0)
        #expect(closedBursts(c.tick(at: 0.45)).count == 1)          // detach sound plays
        let outs = c.ingest(.attach, id: 2, device: stick, at: 1.0)
        #expect(outs.contains { if case .suppressedReplug = $0 { return true } else { return false } })
        #expect(closedBursts(c.tick(at: 3)).isEmpty)
    }

    @Test func reattachAfterWindowPlays() {
        var c = Coalescer()
        _ = c.ingest(.detach, id: 1, device: stick, at: 0)
        _ = c.tick(at: 0.5)
        _ = c.ingest(.attach, id: 2, device: stick, at: 1.6)
        #expect(closedBursts(c.tick(at: 2.1)).count == 1)
    }

    @Test func differentUnitOfSameModelIsNotAReplug() {
        var c = Coalescer()
        _ = c.ingest(.detach, id: 1, device: stick, at: 0)
        let outs = c.ingest(.attach, id: 2, device: otherStickSameModel, at: 0.2)
        #expect(!outs.contains { if case .suppressedReplug = $0 { return true } else { return false } })
    }
}

// Categorizer + learn mode + JSON ------------------------------------------------------------------------

@Suite("Categorizer, learn mode, rule JSON")
struct MiscTests {
    @Test(arguments: [
        (0x05AC, 0, [InterfaceTriple(6, 1, 1), InterfaceTriple(0xFF, 0xFE, 2)], [HIDUsage](), "iPhone"),
        (0x18D1, 0, [InterfaceTriple(0xFF, 0x42, 1)], [], "android"),
        (0x0781, 0, [InterfaceTriple(8, 6, 0x50)], [], "storage"),
        (0x046D, 0, [InterfaceTriple(3, 1, 1)], [], "keyboard"),
        (0x046D, 0, [InterfaceTriple(3, 0, 0)], [HIDUsage(1, 2)], "mouse"),
        (0x2109, 9, [InterfaceTriple(9, 0, 1)], [], "hub"),
        (0x2109, 0x11, [], [], "billboard"),
        (0x0D8C, 0, [InterfaceTriple(1, 1, 0), InterfaceTriple(1, 2, 0), InterfaceTriple(3, 0, 0)], [HIDUsage(0x0C, 1)], "audio"),
        (0x1234, 0, [InterfaceTriple(0xFF, 0, 0)], [], "other"),
    ])
    func categorize(vid: Int, cls: Int, ifaces: [InterfaceTriple], hid: [HIDUsage], expected: String) {
        #expect(Categorizer.categorize(vid: vid, deviceClass: cls, interfaces: ifaces, hid: hid) == expected)
    }

    @Test func learnModeLineIsStableAndRoundTrips() throws {
        let line = Rule.suggested(for: stick).jsonLine()
        #expect(line == #"{"category":"storage","name":"Ultra","pid":"0x5581","serial":"4C530001230512116243","sound":"TODO.wav","vid":"0x0781"}"#)
        let back = try JSONDecoder().decode(Rule.self, from: Data(line.utf8))
        #expect(back.score(stick, kind: .attach) == 15)
    }

    @Test func rulesFileAcceptsDecimalAndHex() throws {
        let json = #"[{"vid":1452,"pid":"0x12A8","on":["attach"],"sound":"phone.wav"},{"category":"dock","sound":"dock.wav"}]"#
        let r = try Rule.load(json: Data(json.utf8))
        #expect(r.count == 2)
        #expect(r[0].vid == 0x05AC && r[0].pid == 0x12A8 && r[0].on == [.attach])
        #expect(throws: DecodingError.self) { try Rule.load(json: Data(#"[{"vid":"0xZZ","sound":"x"}]"#.utf8)) }
    }
}
