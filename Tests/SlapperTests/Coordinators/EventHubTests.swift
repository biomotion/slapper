// EventHubTests.swift — the non-impact event path: USB rules → resolver → arbiter → output, open/close sounds
// (dark-wake filter, creak ducking, WillSleep hold), charger rules, sleep/wake, previews, muted runs, the per-direction
// USB switches (插入時出聲 / 拔除時出聲) and the Anti-Theft arm/disarm cues (× master volume, 開始／解除警戒時播提示音).
// Built-in packs (manifests only); the sound output records instead of playing.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware
@testable import SlapAudio

private struct HubRig {
    let clock = TestClock(5000)
    let sound = RecordingSound()
    let log = TestLog("hub")
    let usbReports = Sink<USBBurstReport>()
    let hub: EventHub

    init(_ configure: (inout SlapperSettings) -> Void = { _ in }, muted: Bool = false) {
        var s = SlapperSettings()
        s.usb.enabled = true
        s.lid.openCloseEnabled = true
        s.power.enabled = true
        configure(&s)
        let arbiter = SharedArbiter(config: ArbiterConfig(settings: s.advanced), launchedAt: 0)
        hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(), arbiter: arbiter, ids: EventIDs(),
                       log: log.logger, muted: muted, readsRegistry: false, clock: clock.closure,
                       onUSB: usbReports.closure)
    }

    /// Posts and waits for the hub queue.
    func post(_ kind: SlapEventKind, after dt: Double = 3, source: EventSource = .debug) {
        clock.advance(dt)
        hub.post(kind, time: clock.now, source: source)
        hub.queue.sync {}
    }
}

private func device(_ vid: Int, _ pid: Int, serial: String? = nil, name: String? = nil, cls: Int = 0,
                    interfaces: [USBInterfaceTriple] = [], id: UInt64 = 1, port: UInt32? = nil) -> USBDeviceInfo {
    USBDeviceInfo(entryID: id, vendorID: vid, productID: pid, serial: serial, productName: name,
                  locationID: port.map { $0 << 24 | UInt32(id & 0xFFFF) }, deviceClass: cls, interfaces: interfaces)
}

private func burst(_ edge: USBEdge, _ devices: [USBDeviceInfo], at t: Double) -> SlapEventKind {
    .usb(USBBurst(edge: edge, devices: devices, portGroup: devices.first?.portGroup, start: t, end: t))
}

private func rule(_ name: String, _ configure: (inout USBMatch) -> Void, attach: SoundRef = .packDefault,
                  detach: SoundRef = .packDefault, volume: Double = 1) -> USBDeviceRule {
    var r = USBDeviceRule()
    r.name = name
    configure(&r.match)
    r.attach = attach
    r.detach = detach
    r.volume = volume
    return r
}

@Suite("EventHub: USB Moaner", .serialized)
struct EventHubUSBTests {
    static let stick = device(0x0781, 0x5581, serial: "4C530001234567891234", name: "Ultra Fit",
                              interfaces: [USBInterfaceTriple(8, 6, 0x50)], id: 11)

    @Test("serial rule beats vendor, category and default; the rule's own slot and volume are used")
    func precedence() {
        let rig = HubRig { s in
            s.usb.rules = [
                rule("SanDisk", { $0.vendorID = 0x0781 }),
                rule("隨身碟", { $0.category = .storage }, attach: .pack(id: "cartoon", key: nil)),
                rule("我的隨身碟", { $0.vendorID = 0x0781; $0.productID = 0x5581; $0.serial = "4C530001234567891234" },
                     attach: .pack(id: "lid", key: EventKey.lidOpen), volume: 0.5),
            ]
        }
        rig.post(burst(.attached, [Self.stick], at: rig.clock.now + 3))
        let line = rig.log.lines(containing: "usb burst attach").last ?? ""
        #expect(line.contains("rule=\"我的隨身碟\" score=14 priority=usbRule"), "\(line)")
        #expect(line.contains("sound=lid/lid-open_") && line.contains("verdict=play output=played"), "\(line)")
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("lid-open_"))
        // 0.5 rule × 1 mode × 0.8 master (× group gain 1).
        if case .play(_, let v)? = rig.sound.calls.first { #expect(abs(v - 0.4) < 1e-6) }
        // Vendor only (another product) and category only (another vendor).
        rig.post(burst(.attached, [device(0x0781, 0x5590, interfaces: [USBInterfaceTriple(8, 6, 0x50)], id: 12)], at: 0))
        #expect(rig.log.lines(containing: "usb burst attach").last?.contains("rule=\"SanDisk\" score=2 priority=usbRule") == true)
        rig.post(burst(.attached, [device(0x090C, 0x1000, interfaces: [USBInterfaceTriple(8, 6, 0x50)], id: 13)], at: 0))
        let cat = rig.log.lines(containing: "usb burst attach").last ?? ""
        #expect(cat.contains("rule=\"隨身碟\" score=1 priority=usbCategory") && cat.contains("key=slap"), "voice clips: \(cat)")
        rig.post(burst(.attached, [device(0x1234, 0x5678, id: 14)], at: 0))
        #expect(rig.log.lines(containing: "usb burst attach").last?.contains("rule=default score=0 priority=usbDefault") == true)
        #expect(rig.sound.plays.count == 4)
        // The report tells the main actor which rule each device matched (recent devices).
        let ids = rig.usbReports.all.map { $0.matchedRuleIDs[$0.burst.devices[0].entryID] }
        #expect(ids.count == 4 && ids[3] == nil && ids[0] != nil)
    }

    @Test("a dock burst (hub + devices) plays once as category .dock; a hub-only rule is not needed")
    func dock() {
        let rig = HubRig()
        let hub = device(0x05E3, 0x0610, name: "USB3.1 Hub", cls: 0x09, id: 21, port: 1)
        let lan = device(0x0BDA, 0x8153, name: "LAN", interfaces: [USBInterfaceTriple(0xFF, 0xFF, 0)], id: 22, port: 1)
        let rx = device(0x046D, 0xC547, name: "Receiver", interfaces: [USBInterfaceTriple(3, 1, 2)], id: 23, port: 1)
        rig.post(.usb(USBBurst(edge: .attached, devices: [hub, lan, rx], portGroup: 1, start: rig.clock.now + 3, end: rig.clock.now + 3.2)))
        let line = rig.log.lines(containing: "usb burst attach").last ?? ""
        #expect(line.contains("devices=3") && line.contains("category=dock") && line.contains("priority=usbDefault"), "\(line)")
        #expect(rig.sound.plays.count == 1)
    }

    @Test("USB Moaner off, a silent rule, unlisted devices off: nothing plays, but the plug jolt is noted")
    func silentButNoted() {
        for (name, configure) in [
            ("off", { (s: inout SlapperSettings) in s.usb.enabled = false }),
            ("none", { (s: inout SlapperSettings) in s.usb.rules = [rule("靜音", { $0.vendorID = 0x0781 }, attach: .none)] }),
            ("unlisted", { (s: inout SlapperSettings) in s.usb.playForUnlistedDevices = false }),
        ] as [(String, (inout SlapperSettings) -> Void)] {
            let rig = HubRig(configure)
            rig.post(burst(.attached, [Self.stick], at: rig.clock.now + 3))
            #expect(rig.sound.plays.isEmpty, "\(name)")
            #expect(rig.log.lines(containing: "usb burst attach").last?.contains("verdict=") == true, "\(name)")
            // A slap right after the burst is its jolt.
            #expect(rig.hub.arbiter.impactSuppression(at: rig.clock.now + 0.3) == ArbiterReason.plugJolt, "\(name)")
            #expect(rig.usbReports.all.count == 1, "\(name): recent devices are reported anyway")
        }
    }

    @Test("the arbiter's grace and sleep rules apply: startup grace, asleep, wake grace")
    func arbiterRules() {
        let rig = HubRig()
        rig.clock.now = 1                                    // inside the 2 s startup grace (launchedAt 0)
        rig.hub.post(burst(.attached, [Self.stick], at: 1), time: 1, source: .debug)
        rig.hub.queue.sync {}
        #expect(rig.log.lines(containing: "usb burst").last?.contains("reason=\"startup grace\"") == true)
        rig.post(.sleep(.willSleep), after: 10)
        rig.post(burst(.attached, [Self.stick], at: 0), after: 1)
        #expect(rig.log.lines(containing: "usb burst").last?.contains("reason=\"asleep\"") == true)
        rig.post(.sleep(.didWake), after: 1)
        rig.post(burst(.attached, [Self.stick], at: 0), after: 1)
        #expect(rig.log.lines(containing: "usb burst").last?.contains("reason=\"wake grace\"") == true)
        rig.post(burst(.attached, [Self.stick], at: 0), after: 4)
        #expect(rig.log.lines(containing: "usb burst").last?.contains("verdict=play") == true)
        #expect(rig.sound.plays.count == 1)
    }

    @Test("拔除時出聲 off: a detach is silent (rules too) with a verdict line, the jolt is noted and reported; attach still plays")
    func detachSwitchedOff() {
        let rig = HubRig { s in
            s.usb.playOnDetach = false
            s.usb.rules = [rule("我的隨身碟", { $0.vendorID = 0x0781; $0.productID = 0x5581 },
                                attach: .pack(id: "lid", key: EventKey.lidOpen), detach: .pack(id: "lid", key: EventKey.lidClose))]
        }
        rig.post(burst(.attached, [Self.stick], at: rig.clock.now + 3))
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("lid-open_"), "\(rig.sound.plays)")
        rig.post(burst(.detached, [Self.stick], at: rig.clock.now + 3))
        #expect(rig.sound.plays.count == 1, "the rule's detach sound must not play: \(rig.sound.plays)")
        let detach = rig.log.lines(containing: "usb burst detach").last ?? ""
        #expect(detach.contains("verdict=off (USB attach/detach sound off)"), "\(detach)")
        #expect(rig.hub.arbiter.impactSuppression(at: rig.clock.now + 0.3) == ArbiterReason.plugJolt)
        #expect(rig.usbReports.all.count == 2 && rig.usbReports.all.last?.verdict.contains("verdict=off") == true)
        // An unlisted device (default sound) is silent on detach too, and plays on attach.
        let other = device(0x1234, 0x5678, id: 31)
        rig.post(burst(.detached, [other], at: 0))
        #expect(rig.sound.plays.count == 1)
        rig.post(burst(.attached, [other], at: 0))
        #expect(rig.sound.plays.count == 2)
    }

    @Test("插入時出聲 off: attach is silent and logged, detach plays; both off: nothing plays")
    func attachSwitchedOff() {
        let rig = HubRig { s in s.usb.playOnAttach = false }
        rig.post(burst(.attached, [Self.stick], at: rig.clock.now + 3))
        #expect(rig.sound.plays.isEmpty)
        #expect(rig.log.lines(containing: "usb burst attach").last?.contains("verdict=off (USB attach/detach sound off)") == true)
        rig.post(burst(.detached, [Self.stick], at: 0))
        #expect(rig.sound.plays.count == 1)
        let both = HubRig { s in s.usb.playOnAttach = false; s.usb.playOnDetach = false }
        both.post(burst(.attached, [Self.stick], at: both.clock.now + 3))
        both.post(burst(.detached, [Self.stick], at: 0))
        #expect(both.sound.plays.isEmpty && both.log.lines(containing: "verdict=off (USB attach/detach sound off)").count == 2)
    }

    @Test("muted runs decide and log everything but never call the engine")
    func muted() {
        let rig = HubRig(muted: true)
        rig.post(burst(.attached, [Self.stick], at: rig.clock.now + 3))
        rig.post(.lid(.closed, angle: 25, via: .angle))
        rig.post(.power(.connected, PowerAdapterInfo(watts: 96)))
        #expect(rig.sound.calls.isEmpty)
        #expect(rig.log.lines(containing: "verdict=play output=muted").count == 3)
    }
}

// MARK: - Lid and power

@Suite("EventHub: open/close sounds and charger", .serialized)
struct EventHubLidPowerTests {
    @Test("close plays lid.close, ducks a running creak and sets the WillSleep hold; open plays lid.open")
    func closeAndOpen() {
        let rig = HubRig { s in s.lid.creakEnabled = true }
        rig.sound.durations = Dictionary(uniqueKeysWithValues: (1...6).map { ("lid-close_0\($0).caf", 0.8) })
        rig.post(.lid(.closed, angle: 28, via: .angle))
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("lid-close_"))
        #expect(rig.sound.calls.contains(.duck(.creak, factor: EventHub.creakDuckFactor)))
        let hold = rig.hub.lidSoundRemaining()
        #expect(hold > 0.7 && hold < 0.9, "hold \(hold)")
        rig.clock.advance(0.5)
        #expect(abs(rig.hub.lidSoundRemaining() - (hold - 0.5)) < 1e-9)
        rig.post(.lid(.opened, angle: 40, via: .angle))
        #expect(rig.sound.plays.count == 2 && rig.sound.plays[1].hasPrefix("lid-open_"))
        #expect(rig.log.lines(containing: "lid opened").last?.contains("priority=lidDiscrete") == true)
    }

    @Test("no duck when the creak is off or ducking is off; nothing at all when open/close sounds are off")
    func switches() {
        let noCreak = HubRig()
        noCreak.post(.lid(.closed, angle: 28, via: .angle))
        #expect(!noCreak.sound.calls.contains { if case .duck = $0 { true } else { false } })
        let off = HubRig { s in s.lid.openCloseEnabled = false; s.lid.creakEnabled = true }
        off.post(.lid(.closed, angle: 28, via: .angle))
        #expect(off.sound.calls.isEmpty)
        #expect(off.log.lines(containing: "lid closed").last?.contains("verdict=off") == true)
    }

    @Test("dark-wake filter: an open with the hinge below 8° or a phantom clamshell open is suppressed")
    func darkWake() {
        #expect(LidOpenFilter.suppression(capabilities: 0x09, clamshellClosed: false, angle: 100, via: .angle) != nil)
        #expect(LidOpenFilter.suppression(capabilities: 0x0F, clamshellClosed: false, angle: 100, via: .angle) == nil)
        #expect(LidOpenFilter.suppression(capabilities: nil, clamshellClosed: nil, angle: 3, via: .clamshell) != nil)
        #expect(LidOpenFilter.suppression(capabilities: nil, clamshellClosed: true, angle: nil, via: .clamshell) != nil)
        // The clamshell sensor may still read closed while the hinge already opened past the trigger angle.
        #expect(LidOpenFilter.suppression(capabilities: nil, clamshellClosed: true, angle: 25, via: .angle) == nil)
        let rig = HubRig()
        rig.post(.lid(.opened, angle: 2, via: .clamshell))
        #expect(rig.sound.plays.isEmpty)
        #expect(rig.log.lines(containing: "lid opened").last?.contains("dark wake") == true)
    }

    @Test("charger rules: first enabled match wins, a .none slot is silent, .packDefault is the mode's sound")
    func charger() {
        let rig = HubRig { s in
            var big = ChargerRule()
            big.name = "大充電器"
            big.match.minWatts = 90
            big.connect = .pack(id: "lid", key: EventKey.lidOpen)
            var small = ChargerRule()
            small.name = "小充電器"
            small.match.maxWatts = 30
            small.connect = .none
            s.power.chargerRules = [big, small]
        }
        rig.post(.power(.connected, PowerAdapterInfo(watts: 96)))
        #expect(rig.log.lines(containing: "power connected").last?.contains("rule=\"大充電器\"") == true)
        #expect(rig.sound.plays.last?.hasPrefix("lid-open_") == true)
        rig.post(.power(.connected, PowerAdapterInfo(watts: 20)))
        #expect(rig.log.lines(containing: "power connected").last?.contains("sound=none verdict=silent") == true)
        rig.post(.power(.disconnected, PowerAdapterInfo(watts: 96)))         // big rule: disconnect .packDefault
        #expect(rig.sound.plays.last?.hasPrefix("power-disconnect_") == true)
        rig.post(.power(.connected, PowerAdapterInfo(watts: 65)))
        #expect(rig.log.lines(containing: "power connected").last?.contains("rule=default") == true)
        #expect(rig.sound.plays.count == 3)
        // Charger sounds off: noted for the plug jolt only.
        let off = HubRig { s in s.power.enabled = false }
        off.post(.power(.connected, nil))
        #expect(off.sound.plays.isEmpty)
        #expect(off.hub.arbiter.impactSuppression(at: off.clock.now + 0.5) == ArbiterReason.plugJolt)
    }

    @Test("previews: mode volume × master, priority preview, loop files play once")
    func previews() {
        let rig = HubRig { s in s.lid.creakVolume = 0.5 }
        rig.hub.preview(.pack(id: "creak", key: EventKey.lidCreak), defaultKey: EventKey.lidCreak, modePackID: "creak")
        rig.hub.queue.sync {}
        #expect(rig.sound.loopStarts.isEmpty)
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("lid-creak_"))
        if case .play(_, let v)? = rig.sound.calls.first { #expect(abs(v - 0.4) < 1e-6) }     // 0.5 × 0.8
        #expect(rig.log.lines(containing: "preview slot").last?.contains("(loop file, played once)") == true)
        rig.hub.preview(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat")
        rig.hub.queue.sync {}
        // goat has no usb.* group: voice clips (usb.useVoiceClips) stand in.
        #expect(rig.log.lines(containing: "preview slot key=usb.attach").last?.contains("sound=goat/") == true)
    }
}

// MARK: - Anti-Theft cues

@Suite("EventHub: arm/disarm cues", .serialized)
struct EventHubCueTests {
    private static func cueGain() -> Float {
        let r = EventSlot.alarmCue(EventKey.alarmArmed, settings: AntiTheftSettings()).resolve(TestPacks.resolver)
        return Float(max(0, r?.group.gain ?? 1))
    }

    private func cue(_ rig: HubRig, _ key: String = EventKey.alarmArmed) {
        rig.clock.advance(3)
        rig.hub.playAlarmCue(key)
        rig.hub.queue.sync {}
    }

    @Test("the cue follows the master volume (it used to be a fixed 1)")
    func masterVolume() {
        let gain = Self.cueGain()
        for master in [0.8, 0.5, 1.0] {
            let rig = HubRig { s in s.antiTheft.enabled = true; s.general.masterVolume = master }
            cue(rig)
            #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("alarm-armed"), "\(rig.sound.plays)")
            if case .play(_, let v)? = rig.sound.calls.first {
                #expect(abs(v - min(1, gain * Float(master))) < 1e-5, "master \(master): \(v)")
            }
        }
    }

    @Test("master 0 %: the cue's volume is 0 (nothing reaches the engine); the siren keeps its own 0.70")
    func masterZero() {
        let rig = HubRig { s in s.antiTheft.enabled = true; s.general.masterVolume = 0 }
        cue(rig, EventKey.alarmDisarmed)
        #expect(rig.sound.calls.isEmpty)
        let line = rig.log.lines(containing: "anti-theft cue key=alarm.disarmed").last ?? ""
        #expect(line.contains("volume=0.00") && line.contains("output=volume 0"), "\(line)")
        #expect(SirenPlayer.gain(level: 1, groupGain: 1) == Float(0.7))
    }

    @Test("開始／解除警戒時播提示音 off: no cue, one verdict=off line; the demand leaves the cue files out")
    func switchedOff() {
        let rig = HubRig { s in s.antiTheft.enabled = true; s.antiTheft.playArmCues = false }
        cue(rig, EventKey.alarmArmed)
        cue(rig, EventKey.alarmDisarmed)
        #expect(rig.sound.calls.isEmpty)
        let lines = rig.log.lines(containing: "anti-theft cue")
        #expect(lines.count == 2 && lines.allSatisfy { $0.contains("verdict=off (arm/disarm cues off)") }, "\(lines)")
        var s = SlapperSettings()
        s.antiTheft.enabled = true
        s.antiTheft.playArmCues = false
        #expect(EventSoundDemand.slots(s).map(\.defaultKey) == [EventKey.alarmSiren(1)])
    }
}

// MARK: - Pure helpers

@Suite("Event sounds: slots, demand, clip picking")
struct EventSoundsTests {
    @Test("the enabled modes' slots (and nothing for modes that are off)")
    func demand() {
        var s = SlapperSettings()
        #expect(EventSoundDemand.slots(s).isEmpty)
        s.usb.enabled = true
        s.usb.followSlapPack = false                 // the built-in USB chimes (phase C default: the slap pack)
        s.lid.creakEnabled = true
        let slots = EventSoundDemand.slots(s)
        #expect(slots.map(\.defaultKey) == [EventKey.usbAttach, EventKey.usbDetach, EventKey.lidCreak])
        let urls = EventSoundDemand.urls(s, resolver: TestPacks.resolver)
        #expect(urls.contains { $0.lastPathComponent.hasPrefix("usb-attach_") })
        #expect(urls.contains { $0.lastPathComponent.hasPrefix("lid-creak_") })
        s.usb.playForUnlistedDevices = false
        #expect(!EventSoundDemand.slots(s).contains { $0.ref == .packDefault && $0.defaultKey.hasPrefix("usb.") })
    }

    @Test("a USB direction switched off is not decoded ahead (rules included)")
    func demandDirections() {
        var s = SlapperSettings()
        s.usb.enabled = true
        s.usb.followSlapPack = false
        var r = USBDeviceRule()
        r.match.vendorID = 0x0781
        r.attach = .pack(id: "lid", key: EventKey.lidOpen)
        r.detach = .pack(id: "lid", key: EventKey.lidClose)
        s.usb.rules = [r]
        #expect(Set(EventSoundDemand.slots(s).map(\.defaultKey)) == [EventKey.usbAttach, EventKey.usbDetach])
        s.usb.playOnDetach = false
        #expect(EventSoundDemand.slots(s).allSatisfy { $0.defaultKey == EventKey.usbAttach })
        #expect(EventSoundDemand.slots(s).count == 2)                     // default + the rule's attach
        s.usb.playOnAttach = false
        #expect(EventSoundDemand.slots(s).isEmpty)
    }

    @Test("a shuffle bag never repeats the previous clip and plays every clip once per round")
    func bag() {
        var picker = EventClipPicker(seed: 7)
        let r = TestPacks.resolver.resolve(.pack(id: "usb", key: EventKey.usbAttach), defaultKey: EventKey.usbAttach,
                                           modePackID: "usb", allowVoiceClips: false)!
        var files: [String] = []
        for _ in 0..<(r.urls.count * 3) {
            files.append(picker.sound(for: r, slotVolume: 1, masterVolume: 1)!.file)
        }
        #expect(zip(files, files.dropFirst()).allSatisfy { $0 != $1 })
        #expect(Set(files.prefix(r.urls.count)).count == r.urls.count)
        // Volume: slot × gain × master, clamped.
        let s = picker.sound(for: r, slotVolume: 2, masterVolume: 0.5)!
        #expect(s.request.volume == 0.5)
    }

    @Test("preview voice rules follow the UI's SoundSlot: USB uses usb.useVoiceClips, loops never")
    func previewSlots() {
        var s = SlapperSettings()
        s.usb.useVoiceClips = false
        #expect(!EventSlot.preview(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat", settings: s).allowVoiceClips)
        #expect(EventSlot.preview(.packDefault, defaultKey: EventKey.lidOpen, modePackID: "lid", settings: s).allowVoiceClips)
        #expect(!EventSlot.preview(.packDefault, defaultKey: EventKey.lidCreak, modePackID: "creak", settings: s).allowVoiceClips)
        #expect(EventSlot.previewVolume(defaultKey: EventKey.powerConnect, settings: s) == s.power.volume)
    }
}
