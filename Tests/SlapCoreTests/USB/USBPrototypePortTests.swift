import Foundation
import Testing
@testable import SlapCore

// The 17 tests of probe-kit/usb/usb-watch/Tests/RuleEngineTests (4 suites), ported to the SlapCore types.
// Mapping: Rule.on → per-edge attach/detach slots; Coalescer.ingest/tick → add/due; Decision.sound → SoundRef;
// prototype priority ints 100/50/20 → SoundPriority .usbRule/.usbCategory/.usbDefault; "no decision" → nil.

private typealias F = USBFix

// MARK: - Specificity

@Suite("USB rule specificity (prototype): serial > pid > vid > category > default")
struct USBSpecificityPortTests {
    @Test func exactSerialWins() throws {
        let d = try #require(F.decide(F.stick))
        #expect(d.sound == F.sound("my-own-stick.wav"))
        #expect(d.score == 8 + 4 + 2)
        #expect(d.priority == .usbRule)
    }

    @Test func sameModelDifferentSerialFallsBackToModelRule() {
        #expect(F.decide(F.otherStickSameModel)?.sound == F.sound("ultra-model.wav"))
    }

    @Test func junkSerialNeverMatchesASerialRule() {
        #expect(!USBIdentity.isPlausibleSerial("0123456789ABCDEF"))
        #expect(!USBIdentity.isPlausibleSerial("000000000000"))
        #expect(USBIdentity.isPlausibleSerial("4C530001230512116243"))
        #expect(USBIdentity.key(F.junkSerialStick) == "0781:5581@00200000")
        // The serial rule asks for a real serial; this junk serial can never satisfy it.
        var junkWithRuleSerial = F.junkSerialStick
        junkWithRuleSerial.serial = "0123456789ABCDEF"
        let junkRule = F.rule("junk-serial.wav", F.match(vid: 0x0781, pid: 0x5581, serial: "0123456789ABCDEF"))
        #expect(USBRuleEngine.score(junkRule.match, junkWithRuleSerial) == nil)
        #expect(F.decide(F.junkSerialStick)?.sound == F.sound("ultra-model.wav"))
    }

    @Test func vendorThenCategoryThenDefault() {
        #expect(F.decide(USBDeviceInfo(entryID: 1, vendorID: 0x0781, productID: 0x1234, category: .storage))?.sound
                == F.sound("sandisk-any.wav"))
        #expect(F.decide(USBDeviceInfo(entryID: 1, vendorID: 0x1234, productID: 0x1234, category: .storage))?.sound
                == F.sound("storage.wav"))
        let d = F.decide(USBDeviceInfo(entryID: 1, vendorID: 0x1234, productID: 0x1234, category: .other))
        #expect(d?.sound == F.sound("default.wav"))
        #expect(d?.score == 0)
        #expect(d?.priority == .usbDefault)
    }

    /// Prototype: `on: [.attach]` made the keyboard rule skip detach. Now each rule has an attach and a detach
    /// slot; the keyboard rule's detach slot is `.none`, so its detach stays silent (it does not fall through).
    @Test func onFilterRestrictsEventKind() {
        let attach = F.decide(F.keyboard, .attached)
        #expect(attach?.sound == F.sound("keyboard-in.wav"))
        #expect(attach?.priority == .usbCategory)
        let detach = F.decide(F.keyboard, .detached)
        #expect(detach?.rule?.name == "keyboard-in.wav")
        #expect(detach?.sound == SoundRef.none)
    }

    @Test func noRulesMeansNoSound() {
        #expect(F.decide(F.keyboard, settings: F.settings([], playForUnlisted: false)) == nil)
    }
}

// MARK: - Coalescing

@Suite("USB burst coalescing (prototype): quiet 450 ms, cap 2.5 s")
struct USBCoalescingPortTests {
    @Test func dockBurstIsOneDecisionAndUsesDockRule() throws {
        var c = USBBurstCoalescer()
        c.add(.attached, F.hub2, at: 10.00)
        c.add(.attached, F.hub3, at: 10.12)
        c.add(.attached, F.billboard, at: 10.30)
        c.add(.attached, F.ethernet, at: 10.70)
        #expect(c.due(at: 10.70).isEmpty)
        #expect(abs(try #require(c.nextDeadline) - 11.15) < 1e-9)
        #expect(c.due(at: 11.10).isEmpty)                            // still inside the quiet window
        let bursts = c.due(at: 11.15)
        #expect(bursts.count == 1)
        let b = try #require(bursts.first)
        #expect(b.devices.map(\.entryID) == [1, 2, 4])               // the billboard was a member, never emitted
        #expect(b.edge == .attached && b.portGroup == 1)
        #expect(b.start == 10.00 && b.end == 10.70)
        let d = try #require(USBRuleEngine.decide(b, settings: F.settings()))
        #expect(d.sound == F.sound("dock.wav"))
        #expect(d.device.category == .dock)                          // usedDockFallback
        #expect(d.device.entryID == 1)
        #expect(d.priority == .usbCategory)
        #expect(c.nextDeadline == nil)
    }

    @Test func specificDeviceInsideDockBeatsDockRule() throws {
        var c = USBBurstCoalescer()
        c.add(.attached, F.hub2, at: 0)
        c.add(.attached, F.stick, at: 0.2)                           // the user's own stick behind the hub
        let b = try #require(c.due(at: 1.0).first)
        #expect(USBRuleEngine.decide(b, settings: F.settings())?.sound == F.sound("my-own-stick.wav"))
    }

    @Test func capClosesAnEndlessTrickle() throws {
        var c = USBBurstCoalescer()
        var closed: [USBBurst] = []
        var count = 0
        for i in 0...10 {                                            // a new device every 0.4 s (< quiet)
            let t = Double(i) * 0.4
            count += 1
            c.add(.attached, F.device(UInt64(count), pid: count), at: t)
            if i == 6 { #expect(abs(try #require(c.nextDeadline) - 2.5) < 1e-9) }   // cap, not 2.4 + quiet
            closed += c.due(at: t)
        }
        closed += c.flush(at: 4.4)
        let first = try #require(closed.first)
        #expect(first.end - first.start <= 2.5 + 1e-9)
        #expect(first.devices.count == 7)                            // 0 … 2.4 s
        #expect(closed.flatMap(\.devices).count == count)            // nobody lost
        #expect(Set(closed.flatMap(\.devices).map(\.entryID)).count == count)
    }

    @Test func differentPortsAreSeparateBursts() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.keyboard, at: 0)                          // bus 0
        c.add(.attached, F.stick, at: 0.1)                           // bus 1
        let bursts = c.due(at: 1)
        #expect(bursts.count == 2)
        #expect(Set(bursts.compactMap(\.portGroup)) == [0, 1])
    }
}

// MARK: - Replug suppression

@Suite("USB replug suppression (prototype): 1.5 s")
struct USBReplugPortTests {
    @Test func reEnumerationInsideQuietWindowIsSilent() throws {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 0.3)   // new entry ID, same identity
        let s = try #require(c.takeSuppressed().first)
        #expect(s.device.entryID == 2)
        #expect(s.cancelledPendingDetach)                                 // the pending detach was withdrawn
        #expect(abs(s.sinceDetach - 0.3) < 1e-9)
        #expect(c.due(at: 5).isEmpty)
        #expect(c.nextDeadline == nil)                                    // nothing left open
    }

    @Test func detachAlreadyPlayedThenQuickReattachIsSuppressed() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)
        #expect(c.due(at: 0.45).count == 1)                               // detach sound plays
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 1.0)
        let s = c.takeSuppressed()
        #expect(s.count == 1 && s.first?.cancelledPendingDetach == false)
        #expect(c.due(at: 3).isEmpty)
    }

    @Test func reattachAfterWindowPlays() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)
        _ = c.due(at: 0.5)
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 1.6)
        #expect(c.due(at: 2.1).count == 1)
        #expect(c.takeSuppressed().isEmpty)
    }

    @Test func differentUnitOfSameModelIsNotAReplug() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)
        c.add(.attached, F.otherStickSameModel, at: 0.2)
        #expect(c.takeSuppressed().isEmpty)
        #expect(c.due(at: 1).map(\.edge) == [.detached, .attached])
    }
}

// MARK: - Categorizer, learn mode, rule JSON

struct CategorizeCase: Sendable, CustomTestStringConvertible {
    var vid: Int
    var cls: Int
    var interfaces: [USBInterfaceTriple]
    var hid: [USBHIDUsage] = []
    var expected: USBDeviceCategory?
    var testDescription: String { "\(String(format: "%04X", vid)) class \(cls) → \(expected?.rawValue ?? "nil")" }
}

@Suite("USB categorizer, learn mode, rule JSON (prototype)")
struct USBMiscPortTests {
    @Test(arguments: [
        CategorizeCase(vid: 0x05AC, cls: 0, interfaces: [USBInterfaceTriple(6, 1, 1), USBInterfaceTriple(0xFF, 0xFE, 2)],
                       expected: .iPhone),
        CategorizeCase(vid: 0x18D1, cls: 0, interfaces: [USBInterfaceTriple(0xFF, 0x42, 1)], expected: .android),
        CategorizeCase(vid: 0x0781, cls: 0, interfaces: [USBInterfaceTriple(8, 6, 0x50)], expected: .storage),
        CategorizeCase(vid: 0x046D, cls: 0, interfaces: [USBInterfaceTriple(3, 1, 1)], expected: .keyboard),
        CategorizeCase(vid: 0x046D, cls: 0, interfaces: [USBInterfaceTriple(3, 0, 0)], hid: [USBHIDUsage(1, 2)],
                       expected: .mouse),
        CategorizeCase(vid: 0x2109, cls: 9, interfaces: [USBInterfaceTriple(9, 0, 1)], expected: .hub),
        CategorizeCase(vid: 0x2109, cls: 0x11, interfaces: [], expected: nil),            // billboard
        CategorizeCase(vid: 0x0D8C, cls: 0,
                       interfaces: [USBInterfaceTriple(1, 1, 0), USBInterfaceTriple(1, 2, 0), USBInterfaceTriple(3, 0, 0)],
                       hid: [USBHIDUsage(0x0C, 1)], expected: .audio),
        CategorizeCase(vid: 0x1234, cls: 0, interfaces: [USBInterfaceTriple(0xFF, 0, 0)], expected: .other),
    ])
    func categorize(_ c: CategorizeCase) {
        let device = USBDeviceInfo(entryID: 1, vendorID: c.vid, productID: 0, deviceClass: c.cls,
                                   interfaces: c.interfaces, hidUsages: c.hid)
        #expect(USBCategorizer.categorize(device) == c.expected)
    }

    @Test func learnModeLineIsStableAndRoundTrips() throws {
        let match = USBIdentity.learnedMatch(for: F.stick)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let line = String(decoding: try enc.encode(match), as: UTF8.self)
        #expect(line == #"{"productID":21889,"serial":"4C530001230512116243","vendorID":1921}"#)
        let rule = USBIdentity.learnedRule(for: F.stick)
        #expect(rule.name == "Ultra" && rule.match == match)
        let back = try JSONDecoder().decode(USBDeviceRule.self, from: try enc.encode(rule))
        #expect(back == rule)
        #expect(USBRuleEngine.score(back.match, F.stick) == 14)
    }

    /// Prototype: a rules file with decimal or "0x…" IDs. Rules now live in settings.v2 as plain JSON numbers
    /// (lenient element decoding fills missing fields); a value of the wrong type rejects the element.
    @Test func rulesFileAcceptsDecimalAndHex() throws {
        let json = #"[{"name":"phone","match":{"vendorID":1452,"productID":4776}},{"match":{"category":"dock"}}]"#
        let r = try JSONDecoder().decode([USBDeviceRule].self, from: Data(json.utf8))
        #expect(r.count == 2)
        #expect(r[0].match.vendorID == 0x05AC && r[0].match.productID == 0x12A8)
        #expect(r[0].attach == .packDefault && r[0].detach == .packDefault && r[0].enabled && r[0].volume == 1)
        #expect(r[1].match.category == .dock)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([USBDeviceRule].self, from: Data(#"[{"match":{"vendorID":"0xZZ"}}]"#.utf8))
        }
    }
}
