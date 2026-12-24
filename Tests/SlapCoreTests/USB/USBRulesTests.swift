import Foundation
import Testing
@testable import SlapCore

// New behaviour on top of the prototype port: identity and learn mode, scoring details, decide() with the
// settings types (dock, playForUnlistedDevices, disabled rules, volumes, slots), the categorizer additions and
// the coalescer's time/replug edge cases.

private typealias F = USBFix

// MARK: - Identity & learn mode

@Suite("USBIdentity")
struct USBIdentityTests {
    @Test("junk serials are rejected, real ones kept (trimmed)", arguments: [
        (nil, false), ("", false), ("   ", false), ("0", false), ("000000", false), ("0123456789ABCDEF", false),
        ("0123456789abcdef", false), ("123456789", false), ("1234", false), ("12345678", false), ("AAAAAA", false),
        ("ffffffff", false), ("none", false), ("N/A", false), ("Serial", false), ("----", false), ("..--", false),
        ("000000001", false), ("0042", false), ("A", false),
        ("4C530001230512116243", true), (" 4C530001230512116243 \n", true), ("A1B2", true), ("ABCD", true),
        ("C02XL0GZJGH5", true), ("0000ABCD1234", true), ("00008030-001A2D3E0C42802E", true),
    ] as [(String?, Bool)])
    func plausibleSerial(_ serial: String?, _ plausible: Bool) {
        #expect(USBIdentity.isPlausibleSerial(serial) == plausible)
    }

    @Test("key: serial, else model@location, else model")
    func key() {
        #expect(USBIdentity.key(F.stick) == "0781:5581:4C530001230512116243")
        var padded = F.stick
        padded.serial = "  4C530001230512116243\t"
        #expect(USBIdentity.key(padded) == "0781:5581:4C530001230512116243")
        #expect(USBIdentity.key(F.junkSerialStick) == "0781:5581@00200000")
        var noLocation = F.junkSerialStick
        noLocation.locationID = nil
        #expect(USBIdentity.key(noLocation) == "0781:5581")
        // locationID 0 is a real path (bus 0 root), not "unknown".
        #expect(USBIdentity.key(F.device(1, vid: 0x5, pid: 0xAB, location: 0)) == "0005:00AB@00000000")
        #expect(USBIdentity.key(F.device(1, vid: 0x5, pid: 0xAB, location: nil)) == "0005:00AB")
    }

    @Test("learnedMatch: vendor + product + plausible serial, else + product name")
    func learnedMatch() {
        #expect(USBIdentity.learnedMatch(for: F.stick) == F.match(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243"))
        var junkNamed = F.junkSerialStick
        junkNamed.productName = "  Cruzer Blade "
        #expect(USBIdentity.learnedMatch(for: junkNamed) == F.match(vid: 0x0781, pid: 0x5581, name: "Cruzer Blade"))
        #expect(USBIdentity.learnedMatch(for: F.junkSerialStick) == F.match(vid: 0x0781, pid: 0x5581))
        var blankName = F.junkSerialStick
        blankName.productName = "   "
        #expect(USBIdentity.learnedMatch(for: blankName).productName == nil)

        #expect(USBRuleEngine.score(USBIdentity.learnedMatch(for: F.stick), F.stick) == 14)
        #expect(USBRuleEngine.score(USBIdentity.learnedMatch(for: junkNamed), junkNamed) == 7)
        #expect(USBRuleEngine.score(USBIdentity.learnedMatch(for: F.junkSerialStick), F.junkSerialStick) == 6)
        // A learned serial rule does not match a sibling unit; a learned model rule matches every unit.
        #expect(USBRuleEngine.score(USBIdentity.learnedMatch(for: F.stick), F.otherStickSameModel) == nil)
        #expect(USBRuleEngine.score(USBIdentity.learnedMatch(for: F.junkSerialStick), F.otherStickSameModel) == 6)
    }

    @Test("a learned rule outranks every generic rule")
    func learnedRuleWins() throws {
        var learned = USBIdentity.learnedRule(for: F.keyboard)
        learned.attach = F.sound("my-keyboard.wav")
        #expect(learned.name == "USB Keyboard")
        #expect(learned.match == F.match(vid: 0x046D, pid: 0xC31C, name: "USB Keyboard"))
        let d = try #require(F.decide(F.keyboard, settings: F.settings(F.rules + [learned])))
        #expect(d.rule?.id == learned.id)
        #expect(d.sound == F.sound("my-keyboard.wav"))
        #expect(d.score == 7 && d.priority == .usbRule)
        #expect(learned.detach == .packDefault && learned.volume == 1 && learned.enabled)
    }

    @Test("displayName falls back to vendor, then VID:PID")
    func displayName() {
        #expect(USBIdentity.displayName(for: F.stick) == "Ultra")
        var vendorOnly = F.junkSerialStick
        vendorOnly.vendorName = "SanDisk"
        #expect(USBIdentity.displayName(for: vendorOnly) == "SanDisk 裝置")
        #expect(USBIdentity.displayName(for: F.junkSerialStick) == "USB 裝置 0781:5581")
        #expect(USBIdentity.learnedRule(for: F.junkSerialStick).name == "USB 裝置 0781:5581")
    }
}

// MARK: - Score

@Suite("USBRuleEngine.score")
struct USBScoreTests {
    @Test("weights: serial 8, product 4, vendor 2, name/category share 1")
    func weights() {
        let s = F.stick
        #expect(USBRuleEngine.score(F.match(), s) == 0)
        #expect(USBRuleEngine.score(F.match(serial: "4C530001230512116243"), s) == 8)
        #expect(USBRuleEngine.score(F.match(pid: 0x5581), s) == 4)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781), s) == 2)
        #expect(USBRuleEngine.score(F.match(name: "ultra"), s) == 1)
        #expect(USBRuleEngine.score(F.match(category: .storage), s) == 1)
        #expect(USBRuleEngine.score(F.match(name: "Ultra", category: .storage), s) == 1)     // one shared bit
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243",
                                            name: "Ultra", category: .storage), s) == 15)
        // Strict order: vendor + name/category never reaches product, product + vendor + name never serial.
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, category: .storage), s)! < 4)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, pid: 0x5581, name: "Ultra"), s)! < 8)
    }

    @Test("every set field must match")
    func mismatch() {
        let s = F.stick
        #expect(USBRuleEngine.score(F.match(serial: "4C530009999999999999"), s) == nil)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, pid: 0x1111), s) == nil)
        #expect(USBRuleEngine.score(F.match(vid: 0x1111, pid: 0x5581), s) == nil)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, name: "Cruzer"), s) == nil)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, category: .keyboard), s) == nil)
        #expect(USBRuleEngine.score(F.match(name: "Ultra"), F.junkSerialStick) == nil)        // device has no name
    }

    @Test("productName: case- and width-insensitive substring; serial: trimmed, case-insensitive")
    func textMatching() {
        var fit = F.stick
        fit.productName = "Ultra Fit"
        #expect(USBRuleEngine.score(F.match(name: "ULTRA"), fit) == 1)
        #expect(USBRuleEngine.score(F.match(name: "fit"), fit) == 1)
        #expect(USBRuleEngine.score(F.match(name: "ＵＬＴＲＡ"), fit) == 1)                     // full-width IME input
        #expect(USBRuleEngine.score(F.match(name: " Ultra Fit "), fit) == 1)
        #expect(USBRuleEngine.score(F.match(name: "Ultra Fit Plus"), fit) == nil)
        #expect(USBRuleEngine.score(F.match(serial: " 4c530001230512116243 "), F.stick) == 8)
    }

    @Test("empty strings are unset (no free specificity, no impossible rule)")
    func emptyStrings() {
        #expect(USBRuleEngine.score(F.match(name: ""), F.junkSerialStick) == 0)
        #expect(USBRuleEngine.score(F.match(serial: "  "), F.junkSerialStick) == 0)
        #expect(USBRuleEngine.score(F.match(vid: 0x0781, serial: "", name: " "), F.stick) == 2)
    }

    @Test("a device without a category is categorised on the fly")
    func categoryOnTheFly() {
        var raw = F.stick
        raw.category = nil
        #expect(USBRuleEngine.score(F.match(category: .storage), raw) == 1)
        #expect(USBRuleEngine.score(F.match(category: .keyboard), raw) == nil)
        // An explicit category wins over the descriptors.
        var relabelled = F.stick
        relabelled.category = .other
        #expect(USBRuleEngine.score(F.match(category: .storage), relabelled) == nil)
    }
}

// MARK: - Decide

@Suite("USBRuleEngine.decide")
struct USBDecideTests {
    @Test("no rule + playForUnlistedDevices → the mode default; off → nil")
    func unlisted() throws {
        let d = try #require(F.decide(F.keyboard, settings: F.settings([], volume: 0.7)))
        #expect(d.rule == nil && d.score == 0 && d.sound == .packDefault && d.priority == .usbDefault)
        #expect(d.volume == 0.7 && d.device == F.keyboard)
        let mouseOnly = [F.rule("mouse.wav", F.match(category: .mouse))]
        #expect(F.decide(F.keyboard, settings: F.settings(mouseOnly, playForUnlisted: false)) == nil)
        #expect(F.decide(F.keyboard, settings: F.settings(mouseOnly))?.rule == nil)
    }

    @Test("a matched rule plays even when playForUnlistedDevices is off")
    func listedPlaysWithoutUnlisted() {
        let d = F.decide(F.stick, settings: F.settings(playForUnlisted: false))
        #expect(d?.sound == F.sound("my-own-stick.wav"))
    }

    @Test("disabled rules are skipped")
    func disabled() {
        var rules = F.rules
        rules[4].enabled = false                                   // my-own-stick
        #expect(F.decide(F.stick, settings: F.settings(rules))?.sound == F.sound("ultra-model.wav"))
        let only = [F.rule("off.wav", F.match(vid: 0x0781), enabled: false)]
        #expect(F.decide(F.stick, settings: F.settings(only, playForUnlisted: false)) == nil)
        let d = F.decide(F.stick, settings: F.settings(only))
        #expect(d?.rule == nil && d?.sound == .packDefault)
    }

    @Test("the edge picks the attach or detach slot; .packDefault and .none are returned as stored")
    func slots() {
        let rules = [F.rule("in-out", F.match(vid: 0x0781), attach: F.sound("in.wav"), detach: .packDefault)]
        #expect(F.decide(F.stick, .attached, settings: F.settings(rules))?.sound == F.sound("in.wav"))
        #expect(F.decide(F.stick, .detached, settings: F.settings(rules))?.sound == .packDefault)
        // A silent slot on the most specific rule never falls through to a lower rule or the default.
        let silent = [F.rule("quiet", F.match(vid: 0x0781), detach: SoundRef.none),
                      F.rule("storage.wav", F.match(category: .storage))]
        let d = F.decide(F.stick, .detached, settings: F.settings(silent))
        #expect(d?.rule?.name == "quiet" && d?.sound == SoundRef.none)
    }

    @Test("volume = rule × mode, clamped")
    func volume() {
        let half = [F.rule("half", F.match(vid: 0x0781), volume: 0.5)]
        #expect(abs((F.decide(F.stick, settings: F.settings(half, volume: 0.8))?.volume ?? -1) - 0.4) < 1e-12)
        let loud = [F.rule("loud", F.match(vid: 0x0781), volume: 3)]
        #expect(F.decide(F.stick, settings: F.settings(loud, volume: 0.5))?.volume == 0.5)
        let broken = [F.rule("nan", F.match(vid: 0x0781), volume: .nan)]
        #expect(F.decide(F.stick, settings: F.settings(broken))?.volume == 0)
        #expect(F.decide(F.keyboard, settings: F.settings([], volume: -1))?.volume == 0)
    }

    @Test("priority follows the score")
    func priorities() {
        func priority(_ m: USBMatch) -> SoundPriority? {
            F.decide(F.stick, settings: F.settings([F.rule("r", m)]))?.priority
        }
        #expect(priority(F.match(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243")) == .usbRule)
        #expect(priority(F.match(vid: 0x0781)) == .usbRule)
        #expect(priority(F.match(name: "Ultra")) == .usbCategory)
        #expect(priority(F.match(category: .storage)) == .usbCategory)
        #expect(priority(F.match()) == .usbDefault)
    }

    @Test("ties: non-hub, then earliest device, then rule order")
    func ties() throws {
        // Same vendor on the hub and on a device behind it: the device wins.
        var hub = F.hub2
        hub.vendorID = 0x0781
        let vendor = [F.rule("sandisk", F.match(vid: 0x0781))]
        let behindHub = try #require(USBRuleEngine.decide(F.burst(.attached, [hub, F.stick]), settings: F.settings(vendor)))
        #expect(behindHub.device.entryID == F.stick.entryID)
        // Two plain devices with the same score: the earlier arrival.
        let a = F.device(21, vid: 0x0781, pid: 1), b = F.device(22, vid: 0x0781, pid: 2)
        #expect(USBRuleEngine.decide(F.burst(.attached, [a, b]), settings: F.settings(vendor))?.device.entryID == 21)
        #expect(USBRuleEngine.decide(F.burst(.attached, [b, a]), settings: F.settings(vendor))?.device.entryID == 22)
        // Two rules with the same score on one device: the earlier rule.
        let twins = [F.rule("first", F.match(vid: 0x0781)), F.rule("second", F.match(vid: 0x0781))]
        #expect(F.decide(F.stick, settings: F.settings(twins))?.rule?.name == "first")
    }

    @Test("a hub burst without a rule is reported as one .dock (the hub) with the default sound")
    func dockDefault() throws {
        let d = try #require(USBRuleEngine.decide(F.burst(.attached, [F.hub2, F.hub3, F.ethernet]),
                                                  settings: F.settings([])))
        #expect(d.rule == nil && d.sound == .packDefault && d.priority == .usbDefault)
        #expect(d.device.entryID == F.hub2.entryID && d.device.category == .dock)
        #expect(USBRuleEngine.decide(F.burst(.attached, [F.hub2]), settings: F.settings([], playForUnlisted: false)) == nil)
    }

    @Test("more than two devices count as a dock even without a hub")
    func dockWithoutHub() {
        let three = [F.device(31), F.device(32, pid: 2), F.device(33, pid: 3)]
        let rules = [F.rule("dock.wav", F.match(category: .dock))]
        #expect(USBRuleEngine.decide(F.burst(.attached, three), settings: F.settings(rules))?.sound == F.sound("dock.wav"))
        // Two devices without a hub are not a dock.
        #expect(USBRuleEngine.decide(F.burst(.attached, Array(three.prefix(2))),
                                     settings: F.settings(rules, playForUnlisted: false)) == nil)
    }

    @Test("dock vs member category: a dock rule wins the tie; without one the member's category rule plays")
    func dockVersusCategory() {
        let burst = F.burst(.attached, [F.hub2, F.junkSerialStick])
        let storage = F.rule("storage.wav", F.match(category: .storage))
        let dock = F.rule("dock.wav", F.match(category: .dock))
        #expect(USBRuleEngine.decide(burst, settings: F.settings([storage, dock]))?.sound == F.sound("dock.wav"))
        #expect(USBRuleEngine.decide(burst, settings: F.settings([dock, storage]))?.sound == F.sound("dock.wav"))
        let onlyStorage = USBRuleEngine.decide(burst, settings: F.settings([storage]))
        #expect(onlyStorage?.sound == F.sound("storage.wav"))
        #expect(onlyStorage?.device.entryID == F.junkSerialStick.entryID)
    }

    @Test("a rule naming the dock beats a member's category rule (the burst is treated as .dock)")
    func dockByName() throws {
        var hub = F.hub2
        hub.productName = "CalDigit TS4 Hub"
        let rules = [F.rule("storage.wav", F.match(category: .storage)), F.rule("caldigit.wav", F.match(name: "caldigit"))]
        let d = try #require(USBRuleEngine.decide(F.burst(.attached, [hub, F.junkSerialStick]), settings: F.settings(rules)))
        #expect(d.sound == F.sound("caldigit.wav"))
        #expect(d.device.entryID == hub.entryID && d.device.category == .dock)
        #expect(d.priority == .usbCategory)
    }

    @Test("vendor + .dock outranks vendor alone; a device-specific rule behind the dock still wins")
    func specificDock() throws {
        let vendor = F.rule("via.wav", F.match(vid: 0x2109))
        let viaDock = F.rule("via-dock.wav", F.match(vid: 0x2109, category: .dock))
        let burst = F.burst(.attached, [F.hub2, F.hub3])
        let d = try #require(USBRuleEngine.decide(burst, settings: F.settings([vendor, viaDock])))
        #expect(d.sound == F.sound("via-dock.wav") && d.score == 3 && d.priority == .usbRule)
        #expect(d.device.category == .dock)
        let withStick = F.burst(.attached, [F.hub2, F.hub3, F.stick])
        #expect(USBRuleEngine.decide(withStick, settings: F.settings(F.rules + [vendor, viaDock]))?.sound
                == F.sound("my-own-stick.wav"))
    }

    @Test("a learned dock (its hub's model) plays its own rule")
    func learnedDock() throws {
        var rule = USBIdentity.learnedRule(for: F.hub2)
        rule.attach = F.sound("my-dock.wav")
        let d = try #require(USBRuleEngine.decide(F.burst(.attached, [F.hub2, F.hub3, F.ethernet]),
                                                  settings: F.settings(F.rules + [rule])))
        #expect(d.sound == F.sound("my-dock.wav") && d.score == 7 && d.priority == .usbRule)
    }

    @Test("billboards are ignored; an empty or billboard-only burst decides nothing")
    func billboards() {
        #expect(USBRuleEngine.decide(F.burst(.attached, []), settings: F.settings()) == nil)
        #expect(USBRuleEngine.decide(F.burst(.attached, [F.billboard]), settings: F.settings()) == nil)
        // billboard + one device: not a dock (the billboard does not count), the device's rule plays.
        let d = USBRuleEngine.decide(F.burst(.attached, [F.billboard, F.stick]), settings: F.settings())
        #expect(d?.sound == F.sound("my-own-stick.wav"))
    }

    @Test("an injected debug device (no descriptors, no port) gets the plain default")
    func debugDevice() throws {
        let debug = USBDeviceInfo(entryID: 0xDEB0_0000, vendorID: 0x0781, productID: 0x5581, productName: "Debug USB device")
        let d = try #require(USBRuleEngine.decide(USBBurst(edge: .attached, devices: [debug], portGroup: nil, start: 3, end: 3),
                                                  settings: F.settings([])))
        #expect(d.device.category == nil && d.sound == .packDefault)
        #expect(USBRuleEngine.decide(USBBurst(edge: .attached, devices: [debug], portGroup: nil, start: 3, end: 3),
                                     settings: F.settings())?.sound == F.sound("ultra-model.wav"))
    }

    @Test("decide categorises devices whose category is not filled in yet")
    func lateCategory() {
        var raw = F.junkSerialStick
        raw.category = nil
        raw.interfaces = [USBInterfaceTriple(8, 6, 0x50)]
        raw.vendorID = 0x1234
        #expect(F.decide(raw)?.sound == F.sound("storage.wav"))
    }
}

// MARK: - Categorizer additions

@Suite("USBCategorizer additions")
struct USBCategorizerTests {
    private func cat(vid: Int = 0x1234, pid: Int = 0x0001, cls: Int = 0, _ ifaces: [USBInterfaceTriple] = [],
                     hid: [USBHIDUsage] = [], name: String? = nil) -> USBDeviceCategory? {
        USBCategorizer.categorize(USBDeviceInfo(entryID: 1, vendorID: vid, productID: pid, productName: name,
                                                deviceClass: cls, interfaces: ifaces, hidUsages: hid))
    }

    @Test func network() {
        #expect(cat([USBInterfaceTriple(2, 6, 0), USBInterfaceTriple(0x0A, 0, 0)]) == .network)    // ECM
        #expect(cat([USBInterfaceTriple(2, 0x0D, 0), USBInterfaceTriple(0x0A, 0, 1)]) == .network) // NCM
        #expect(cat([USBInterfaceTriple(0xE0, 1, 3)]) == .network)                                 // RNDIS
        #expect(cat(vid: 0x0BDA, pid: 0x8153, [USBInterfaceTriple(0xFF, 0xFF, 0)]) == .network)    // RTL8153
        #expect(cat(vid: 0x0B95, pid: 0x1790, [USBInterfaceTriple(0xFF, 0xFF, 0)]) == .network)    // AX88179
        #expect(cat([USBInterfaceTriple(0xFF, 0, 0)], name: "USB-C Ethernet Adapter") == .network)
        #expect(cat([USBInterfaceTriple(0xFF, 0, 0)], name: "Gigabit LAN") == .network)
        #expect(cat([USBInterfaceTriple(0xFF, 0, 0)], name: "Plant Sensor") == .other)              // not a word
        #expect(cat(vid: 0x0BDA, pid: 0x0129, [USBInterfaceTriple(0xFF, 6, 0x50)]) == .other)       // Realtek reader
    }

    @Test func serial() {
        #expect(cat([USBInterfaceTriple(2, 2, 1), USBInterfaceTriple(0x0A, 0, 0)]) == .serial)     // CDC ACM
        #expect(cat(vid: 0x0403, pid: 0x6001, [USBInterfaceTriple(0xFF, 0xFF, 0xFF)]) == .serial)  // FTDI
        #expect(cat(vid: 0x10C4, pid: 0xEA60, [USBInterfaceTriple(0xFF, 0, 0)]) == .serial)        // CP2102
        #expect(cat(vid: 0x1A86, pid: 0x7523, [USBInterfaceTriple(0xFF, 1, 2)]) == .serial)        // CH340
        #expect(cat(vid: 0x067B, pid: 0x2303, [USBInterfaceTriple(0xFF, 0, 0)]) == .serial)        // PL2303
        #expect(cat(vid: 0x10C4, pid: 0x8A2A, [USBInterfaceTriple(0xFF, 0, 0)]) == .other)         // other SiLabs
    }

    @Test func otherClasses() {
        #expect(cat([USBInterfaceTriple(3, 0, 0)], hid: [USBHIDUsage(1, 5)]) == .gamepad)
        #expect(cat([USBInterfaceTriple(3, 0, 0)], hid: [USBHIDUsage(1, 4)]) == .gamepad)
        #expect(cat(vid: 0x045E, pid: 0x0B12, [USBInterfaceTriple(0xFF, 0x47, 0xD0)]) == .gamepad) // XInput
        #expect(cat([USBInterfaceTriple(0x0E, 1, 0), USBInterfaceTriple(0x0E, 2, 0)]) == .camera)
        #expect(cat([USBInterfaceTriple(7, 1, 2)]) == .printer)
        #expect(cat([USBInterfaceTriple(9, 0, 0)]) == .hub)                                        // class 0, hub iface
        #expect(cat([], hid: [USBHIDUsage(1, 6)]) == .keyboard)                                    // HID usage only
        #expect(cat([USBInterfaceTriple(3, 0, 0)], hid: [USBHIDUsage(0x0C, 1)]) == .other)         // consumer keys
        #expect(cat([]) == .other)                                                                 // not enriched yet
        #expect(cat(cls: 9) == .hub)
        #expect(cat(vid: 0x05AC, [USBInterfaceTriple(6, 1, 1)]) == .other)                         // Apple PTP only
        #expect(cat(vid: 0x2341, [USBInterfaceTriple(8, 6, 0x50), USBInterfaceTriple(2, 2, 1)]) == .storage)
    }
}

// MARK: - Coalescer edge cases

@Suite("USBBurstCoalescer edge cases")
struct USBCoalescerEdgeTests {
    @Test("a billboard-only burst is never emitted")
    func billboardOnly() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.billboard, at: 0)
        #expect(c.nextDeadline == 0.45)
        #expect(c.due(at: 1).isEmpty)
        #expect(c.nextDeadline == nil)
    }

    @Test("attach and detach on one port are separate bursts; devices without a location form their own group")
    func groups() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.keyboard, at: 0)                        // bus 0
        c.add(.detached, F.junkSerialStick, at: 0.1)               // bus 0
        var unknown = F.device(40)
        unknown.locationID = nil
        c.add(.attached, unknown, at: 0.2)
        let bursts = c.due(at: 5)
        #expect(bursts.count == 3)
        #expect(bursts.map(\.edge) == [.attached, .detached, .attached])
        #expect(bursts.map(\.portGroup) == [0, 0, nil])
    }

    @Test("a duplicate notification (same entry ID) counts once")
    func duplicates() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.stick, at: 0)
        c.add(.attached, F.stick, at: 0.1)
        c.add(.attached, F.otherStickSameModel, at: 0.2)
        #expect(c.due(at: 1).first?.devices.map(\.entryID) == [11, 12])
    }

    @Test("membership follows event times even when the timer is late")
    func lateTimer() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.device(51), at: 0)
        c.add(.attached, F.device(52, pid: 2), at: 1.0)            // after the first burst's quiet window
        #expect(c.nextDeadline == 0.45)                            // the first burst is already due
        let bursts = c.due(at: 10)
        #expect(bursts.map { $0.devices.map(\.entryID) } == [[51], [52]])
        #expect(bursts.map(\.start) == [0, 1.0])
    }

    @Test("nextDeadline is the earliest over all groups; due returns bursts by deadline")
    func deadlines() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.keyboard, at: 0.5)                      // bus 0 → 0.95
        c.add(.attached, F.stick, at: 0.9)                         // bus 1 → 1.35
        #expect(abs((c.nextDeadline ?? 0) - 0.95) < 1e-9)
        #expect(c.due(at: 0.95).map(\.portGroup) == [0])
        #expect(abs((c.nextDeadline ?? 0) - 1.35) < 1e-9)
        #expect(c.due(at: 1.0).isEmpty)
        #expect(c.due(at: 1.35).map(\.portGroup) == [1])
    }

    @Test("a replug into the other port is still a re-enumeration (serial identity)")
    func replugAcrossPorts() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)                           // bus 1
        var moved = F.reenumerated(F.stick, entryID: 99)
        moved.locationID = 0x0010_0000                             // bus 0
        c.add(.attached, moved, at: 0.4)
        #expect(c.takeSuppressed().first?.cancelledPendingDetach == true)
        #expect(c.due(at: 5).isEmpty)
    }

    @Test("an Android USB-mode switch (same vendor + serial, new product ID) is a re-enumeration")
    func androidModeSwitch() {
        let charging = F.device(61, vid: 0x18D1, pid: 0x4EE7, serial: "1A2B3C4D5E6F", interfaces: [USBInterfaceTriple(0xFF, 0x42, 1)])
        let mtp = F.device(62, vid: 0x18D1, pid: 0x4EE1, serial: "1A2B3C4D5E6F", interfaces: [USBInterfaceTriple(6, 1, 1)])
        var c = USBBurstCoalescer()
        c.add(.detached, charging, at: 10)
        c.add(.attached, mtp, at: 10.3)
        #expect(c.takeSuppressed().map(\.device.entryID) == [62])
        #expect(c.due(at: 20).isEmpty)
        // A different phone of the same model is not.
        var other = mtp
        other.serial = "9F8E7D6C5B4A"
        c.add(.detached, charging, at: 30)
        c.add(.attached, other, at: 30.2)
        #expect(c.takeSuppressed().isEmpty)
    }

    @Test("junk-serial devices are identified by port path")
    func junkSerialByPath() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.junkSerialStick, at: 0)
        c.add(.attached, F.reenumerated(F.junkSerialStick, entryID: 70), at: 0.3)   // same path
        #expect(c.takeSuppressed().count == 1)
        var elsewhere = F.reenumerated(F.junkSerialStick, entryID: 71)
        elsewhere.locationID = 0x0130_0000
        c.add(.detached, F.junkSerialStick, at: 10)
        c.add(.attached, elsewhere, at: 10.3)                       // same model, another path: a new plug
        #expect(c.takeSuppressed().isEmpty)
    }

    @Test("a dock that re-enumerates (hub halves sharing one serial) stays silent")
    func dockReplug() {
        var hub2 = F.hub2, hub3 = F.hub3
        hub2.serial = "VIA2817SN0042"
        hub3.serial = "VIA2817SN0042"
        func unplug(_ c: inout USBBurstCoalescer) {
            c.add(.detached, hub2, at: 0)
            c.add(.detached, hub3, at: 0.02)
            c.add(.detached, F.ethernet, at: 0.05)
        }
        // Back inside the quiet window: every pending detach is withdrawn, nothing plays at all.
        var quick = USBBurstCoalescer()
        unplug(&quick)
        quick.add(.attached, F.reenumerated(hub2, entryID: 101), at: 0.2)
        quick.add(.attached, F.reenumerated(hub3, entryID: 102), at: 0.25)
        quick.add(.attached, F.reenumerated(F.ethernet, entryID: 104), at: 0.3)
        let s = quick.takeSuppressed()
        #expect(s.map(\.device.entryID) == [101, 102, 104])
        #expect(s.allSatisfy { $0.cancelledPendingDetach })
        #expect(quick.nextDeadline == nil && quick.due(at: 10).isEmpty)
        // Back after the detach burst played (0.5 s): only the re-attach is dropped, every half of it.
        var late = USBBurstCoalescer()
        unplug(&late)
        #expect(late.due(at: 0.5).map { $0.devices.count } == [3])
        late.add(.attached, F.reenumerated(hub2, entryID: 101), at: 0.8)
        late.add(.attached, F.reenumerated(hub3, entryID: 102), at: 0.85)
        late.add(.attached, F.reenumerated(F.ethernet, entryID: 104), at: 1.1)
        #expect(late.takeSuppressed().map(\.cancelledPendingDetach) == [false, false, false])
        #expect(late.due(at: 10).isEmpty)
    }

    @Test("a late timer does not let a replug cancel a detach burst that had already elapsed")
    func replugAfterElapsedDetach() {
        var c = USBBurstCoalescer()
        c.add(.detached, F.stick, at: 0)                           // elapses at 0.45; nobody calls due
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 1.0)
        #expect(c.takeSuppressed().first?.cancelledPendingDetach == false)
        #expect(c.due(at: 5).map(\.edge) == [.detached])           // it would have played on time
    }

    @Test("withdrawing a pending detach shrinks that burst's window")
    func withdrawShrinksWindow() throws {
        var c = USBBurstCoalescer()
        c.add(.detached, F.hub2, at: 0)
        c.add(.detached, F.stick, at: 0.4)                         // same bus 1
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 0.5)
        #expect(c.nextDeadline == 0.45)                            // hub2 alone: 0 + quiet
        let b = try #require(c.due(at: 0.5).first)
        #expect(b.edge == .detached && b.devices.map(\.entryID) == [1] && b.end == 0)
    }

    @Test("plug then unplug inside the quiet window plays both")
    func plugUnplug() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.stick, at: 0)
        c.add(.detached, F.stick, at: 0.2)
        #expect(c.due(at: 1).map(\.edge) == [.attached, .detached])
        #expect(c.takeSuppressed().isEmpty)
    }

    @Test("flush closes everything now; reset forgets everything")
    func flushAndReset() {
        var c = USBBurstCoalescer()
        c.add(.attached, F.stick, at: 0)
        c.add(.attached, F.keyboard, at: 0.1)
        #expect(c.flush(at: 0.2).count == 2)
        #expect(c.nextDeadline == nil)

        c.add(.detached, F.stick, at: 1)
        c.add(.attached, F.keyboard, at: 1)
        c.reset()
        #expect(c.nextDeadline == nil && c.due(at: 9).isEmpty)
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 1.2)   // replug memory is gone too
        #expect(c.takeSuppressed().isEmpty)
        #expect(c.due(at: 9).count == 1)
    }

    @Test("takeSuppressed drains and is bounded")
    func suppressedBound() {
        var c = USBBurstCoalescer()
        for i in 0..<100 {
            let t = Double(i)
            c.add(.detached, F.stick, at: t)
            c.add(.attached, F.reenumerated(F.stick, entryID: UInt64(1000 + i)), at: t + 0.1)
        }
        let s = c.takeSuppressed()
        #expect(s.count == USBBurstCoalescer.suppressedLimit)
        #expect(s.last?.device.entryID == 1099)
        #expect(c.takeSuppressed().isEmpty)
    }

    @Test("custom and broken configs")
    func configs() {
        var config = USBCoalescerConfig()
        config.quiet = 0.1
        config.cap = 1
        config.replug = 0                                          // replug suppression off
        var c = USBBurstCoalescer(config: config)
        c.add(.detached, F.stick, at: 0)
        c.add(.attached, F.reenumerated(F.stick, entryID: 2), at: 0.05)
        #expect(c.takeSuppressed().isEmpty)
        #expect(c.nextDeadline == 0.1)
        #expect(c.due(at: 0.15).count == 2)

        var broken = USBCoalescerConfig()
        broken.quiet = .nan
        broken.cap = -.infinity
        var b = USBBurstCoalescer(config: broken)
        b.add(.attached, F.stick, at: 0)
        #expect(b.nextDeadline == 0.45)                            // non-finite → defaults
        b.add(.attached, F.keyboard, at: .nan)                     // ignored
        #expect(b.due(at: .infinity).isEmpty)                      // ignored
        #expect(b.due(at: 1).count == 1)
    }

    @Test("out-of-order timestamps keep start ≤ end")
    func outOfOrder() throws {
        var c = USBBurstCoalescer()
        c.add(.attached, F.hub2, at: 1.0)
        c.add(.attached, F.hub3, at: 0.9)
        let b = try #require(c.due(at: 2).first)
        #expect(b.start == 0.9 && b.end == 1.0)
        #expect(b.devices.map(\.entryID) == [1, 2])                // arrival order
    }
}
