// USBPowerCoordinatorTests.swift — the USB and power coordinators without hardware: scripted raw USB edges
// through the coalescer (real 450 ms quiet window), the plug jolt noted at once, replug suppression; power
// snapshots through the PowerEdgeDetector (baseline, bounce), sleep/wake and clamshell routing.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware
@testable import SlapAudio

private func scripted(_ vid: Int, _ pid: Int, serial: String? = nil, cls: Int = 0, index: UInt64, port: UInt32? = nil,
                      interfaces: [USBInterfaceTriple] = []) -> USBDeviceInfo {
    USBDeviceInfo(entryID: DebugEventScript.debugEntryIDBase + index, vendorID: vid, productID: pid, serial: serial,
                  locationID: port.map { $0 << 24 | UInt32(0x10_0000 + index) }, deviceClass: cls, interfaces: interfaces)
}

@Suite("USBCoordinator (scripted edges, real coalescer timing)", .serialized)
struct USBCoordinatorTests {
    private func rig() -> (EventHub, USBCoordinator, Sink<USBBurstReport>, TestLog) {
        var s = SlapperSettings()
        s.usb.enabled = true
        let log = TestLog("usb")
        let reports = Sink<USBBurstReport>()
        let hub = EventHub(settings: s, sound: RecordingSound(), resolvers: TestPacks.box(),
                           arbiter: SharedArbiter(config: ArbiterConfig(), launchedAt: 0), ids: EventIDs(), log: log.logger,
                           muted: true, readsRegistry: false, onUSB: reports.closure)
        return (hub, USBCoordinator(monitor: nil, hub: hub, log: log.logger), reports, log)
    }

    @Test("a raw attach is a plug jolt at once; members on one port within 450 ms are one burst (billboard dropped)")
    func coalesce() {
        let (hub, usb, reports, _) = rig()
        let t = MonotonicClock.now()
        usb.injectRaw(.attached, scripted(0x05E3, 0x0610, cls: 0x09, index: 1, port: 1), at: t)
        usb.queue.sync {}
        #expect(hub.arbiter.impactSuppression(at: t + 0.05) == ArbiterReason.plugJolt)
        usb.injectRaw(.attached, scripted(0x0BDA, 0x8153, index: 2, port: 1, interfaces: [USBInterfaceTriple(0xFF, 0xFF, 0)]), at: t + 0.1)
        usb.injectRaw(.attached, scripted(0x05AC, 0x1234, cls: 0x11, index: 3, port: 1), at: t + 0.2)
        usb.injectRaw(.attached, scripted(0x0781, 0x5581, index: 4, port: 0), at: t + 0.2)   // other port: own burst
        #expect(waitUntil(timeout: 3) { reports.all.count == 2 })
        let bursts = reports.all.map(\.burst)
        let dock = bursts.first { $0.portGroup == 1 }
        #expect(dock?.devices.map(\.vendorID) == [0x05E3, 0x0BDA])
        #expect(dock?.devices.allSatisfy { $0.category != nil } == true)        // categorised before routing
        #expect(bursts.first { $0.portGroup == 0 }?.devices.count == 1)
    }

    @Test("detach + attach of the same identity within 1.5 s is a replug: no attach burst")
    func replug() {
        let (_, usb, reports, log) = rig()
        let t = MonotonicClock.now()
        usb.injectRaw(.detached, scripted(0x0781, 0x5581, serial: "AA11BB22CC33", index: 5), at: t)
        usb.injectRaw(.attached, scripted(0x0781, 0x5581, serial: "AA11BB22CC33", index: 6), at: t + 0.2)
        Thread.sleep(forTimeInterval: 0.8)
        usb.queue.sync {}
        #expect(reports.all.isEmpty, "\(reports.all.map(\.burst.edge))")
        #expect(log.lines(containing: "usb replug suppressed").first?.contains("pending detach was withdrawn") == true)
    }
}

@Suite("PowerCoordinator (no monitors)", .serialized)
struct PowerCoordinatorTests {
    private final class Rig {
        let log = TestLog("power")
        let sound = RecordingSound()
        let updates = Sink<PowerUpdate>()
        let hub: EventHub
        let lid: LidCoordinator
        let power: PowerCoordinator

        init() {
            var s = SlapperSettings()
            s.power.enabled = true
            s.lid.openCloseEnabled = true
            hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(),
                           arbiter: SharedArbiter(config: ArbiterConfig(), launchedAt: 0), ids: EventIDs(), log: log.logger,
                           muted: false, readsRegistry: false, onUSB: { _ in })
            lid = LidCoordinator(service: nil, queue: DispatchQueue(label: "test.lid.p"), hub: hub, sound: sound,
                                 resolvers: TestPacks.box(), motion: LidMotionMailbox(), settings: s, log: log.logger,
                                 muted: false, simulatedPolling: false, onLive: { _ in }, onState: { _ in })
            let usb = USBCoordinator(monitor: nil, hub: hub, log: log.logger)
            power = PowerCoordinator(sensors: false, hub: hub, lid: lid, usb: usb, log: log.logger, onUpdate: updates.closure)
        }

        func flush() {
            power.queue.sync {}
            lid.sync()
            hub.queue.sync {}
        }
    }

    @Test("the first snapshot is the baseline; a bounce inside 0.3 s is swallowed; an edge plays once it holds")
    func snapshots() {
        let rig = Rig()
        #expect(rig.power.start() == nil)                    // no monitors without sensors
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: true, adapter: PowerAdapterInfo(watts: 20)))
        rig.flush()
        #expect(rig.log.lines(containing: "power baseline").count == 1)
        #expect(rig.sound.plays.isEmpty)
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: false))
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: true))      // bounce (same instant): net nothing
        Thread.sleep(forTimeInterval: 0.5)
        rig.flush()
        #expect(rig.log.lines(containing: "power disconnected #").isEmpty && rig.log.lines(containing: "power connected #").isEmpty)
        #expect(rig.sound.plays.isEmpty)
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: false))
        #expect(waitUntil(timeout: 2) { rig.log.lines(containing: "power disconnected #").count == 1 })
        rig.flush()
        #expect(rig.log.lines(containing: "power connected #").isEmpty)
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("power-disconnect_"))
        #expect(rig.updates.all.filter { if case .snapshot = $0 { true } else { false } }.count == 4)
    }

    @Test("willSleep / hasPoweredOn reach the arbiter and the main actor; the clamshell reaches the lid detector")
    func system() {
        let rig = Rig()
        rig.power.injectSystem(.willSleep)
        rig.flush()
        #expect(rig.hub.arbiter.impactSuppression(at: MonotonicClock.now()) == ArbiterReason.asleep)
        rig.power.injectSystem(.hasPoweredOn)
        rig.power.injectSystem(.clamshell(closed: true, causesSleep: true))
        rig.flush()
        #expect(rig.hub.arbiter.impactSuppression(at: MonotonicClock.now()) == nil)
        #expect(rig.updates.all.contains(.sleep(asleep: true)) && rig.updates.all.contains(.sleep(asleep: false)))
        #expect(rig.updates.all.contains(.clamshell(closed: true, causesSleep: true)))
        // The detector reported the close via the clamshell; the wake grace absorbs lid closes right after didWake.
        #expect(rig.log.lines(containing: "lid closed #").first?.contains("via=clamshell") == true)
        #expect(rig.log.lines(containing: "lid closed #").first?.contains("wake grace") == true)
    }
}

@Suite("Debug actions and app helpers (phase B)")
struct PhaseBAppHelperTests {
    @Test("usb.learn / usb.learn.cancel / usb.learn.save / previewSlot parse; unknown slots are errors")
    func debugActions() {
        let (actions, errors) = DebugAction.parse("usb.learn@1,usb.learn.save@2,usb.learn.cancel@3,previewSlot=lid.close@4,previewSlot=lid.bogus@5,settings=power@6")
        #expect(actions.map(\.kind) == [.usbLearn(true), .usbLearnSave, .usbLearn(false), .previewSlot("lid.close"),
                                       .settings(.power)])
        #expect(errors.count == 1 && errors[0].contains("lid.bogus"))
    }

    @Test("learn mode captures the first device that is neither a hub nor a billboard")
    func learnCandidate() {
        let hub = USBDeviceInfo(entryID: 1, vendorID: 1, productID: 1, deviceClass: 0x09)
        let bb = USBDeviceInfo(entryID: 2, vendorID: 2, productID: 2, deviceClass: 0x11)
        let stick = USBDeviceInfo(entryID: 3, vendorID: 0x0781, productID: 0x5581, productName: "Ultra")
        #expect(AppController.learnCandidate([hub, bb, stick])?.entryID == 3)
        #expect(AppController.learnCandidate([hub])?.entryID == 1)
        #expect(AppController.learnCandidate([]) == nil)
    }

    @Test("the model's USB rule actions edit settings.usb.rules; ruleDraft is USBIdentity.learnedRule")
    @MainActor
    func ruleActions() {
        let m = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: URL(fileURLWithPath: "/tmp/x.log"))
        var r = USBDeviceRule()
        r.name = "A"
        m.addRule(r)
        m.addRule(r)                                            // same id: replaced, not duplicated
        #expect(m.settings.usb.rules.count == 1)
        r.name = "B"
        m.updateRule(r)
        #expect(m.settings.usb.rules.first?.name == "B")
        m.removeRule(id: r.id)
        #expect(m.settings.usb.rules.isEmpty)
        let d = USBDeviceInfo(entryID: 9, vendorID: 0x0781, productID: 0x5581, serial: "4C530001234567891234", productName: "Ultra")
        let draft = m.ruleDraft(for: RecentUSBDevice(device: d, edge: .attached, date: Date(), matchedRuleID: nil))
        #expect(draft.match == USBIdentity.learnedMatch(for: d))
        #expect(draft.name == "Ultra")
    }
}
