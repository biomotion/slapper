// PhaseBFixTests.swift — regressions for the phase B review fixes, at the coordinator level (fakes only: no
// IOKit registration, nothing played, no window): opens held back BEFORE the detector commits them (dark wake,
// hinge below 8°) so the open still plays later; clamshell edges seen while asleep reach the lid detector after
// didWake; causesSleep updates with the lid staying closed; the las start → stop race; trailing-edge charger
// edges (a dropout plays nothing) with the plug jolt noted at once; the menu-bar angle hysteresis.
import Foundation
import Testing
import IOKit
@testable import Slapper
import SlapCore
@testable import SlapHardware
@testable import SlapAudio

private final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

/// Hub + lid + power coordinators over scripted input (the lid's registry inputs are a settable fake).
private final class FixRig {
    let clock = TestClock(5000)
    let sound = RecordingSound()
    let log = TestLog("fix")
    let updates = Sink<PowerUpdate>()
    let wake = Box(LidWakeState(capabilities: 0xF, clamshellClosed: false))
    let registry = Box<ClamshellState?>(nil)
    let hub: EventHub
    let lid: LidCoordinator
    let power: PowerCoordinator

    init(_ configure: (inout SlapperSettings) -> Void = { _ in }) {
        var s = SlapperSettings()
        s.lid.openCloseEnabled = true
        s.power.enabled = true
        configure(&s)
        let arbiter = SharedArbiter(config: ArbiterConfig(settings: s.advanced), launchedAt: 0)
        hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(), arbiter: arbiter, ids: EventIDs(),
                       log: log.logger, muted: false, readsRegistry: false, clock: clock.closure, onUSB: { _ in })
        let wake = self.wake
        lid = LidCoordinator(service: nil, queue: DispatchQueue(label: "fix.lid"), hub: hub, sound: sound,
                             resolvers: TestPacks.box(), motion: LidMotionMailbox(), settings: s, log: log.logger,
                             muted: false, clock: clock.closure, simulatedPolling: false,
                             wakeState: { wake.value }, onLive: { _ in }, onState: { _ in })
        let usb = USBCoordinator(monitor: nil, hub: hub, log: log.logger, clock: clock.closure)
        let registry = self.registry
        power = PowerCoordinator(sensors: false, hub: hub, lid: lid, usb: usb, log: log.logger, clock: clock.closure,
                                 readClamshell: { registry.value }, onUpdate: updates.closure)
        lid.setRequirement(running: true, pollHz: 30)
    }

    func settle() {
        for _ in 0..<2 {
            power.queue.sync {}
            lid.sync()
            hub.queue.sync {}
        }
    }

    /// The las refreshes every 0.1 s, polled at 30 Hz (scripted readings: the registry is never read for them).
    func hold(_ angle: Double, for seconds: Double) {
        for _ in 0..<max(1, Int((seconds * 30).rounded())) {
            clock.advance(1.0 / 30)
            lid.injectAngle(angle)
        }
        settle()
    }

    func move(from a0: Double, to a1: Double, degreesPerSecond rate: Double) {
        let steps = max(1, Int((abs(a1 - a0) / (rate * 0.1)).rounded()))
        for i in 0...steps { hold(a0 + (a1 - a0) * Double(i) / Double(steps), for: 0.1) }
    }

    var opens: [String] { log.lines.filter { $0.hasPrefix("lid opened #") } }
    var playedOpens: [String] { opens.filter { $0.contains("verdict=play") } }
    var held: [String] { log.lines.filter { $0.hasPrefix("lid open held") } }
}

@Suite("Phase B fixes: held opens, wake order, causesSleep", .serialized)
struct PhaseBLidWakeFixTests {
    @Test("open trigger 5° (UI minimum): the open below 8° is held, not lost — the next reading plays it once")
    func openTriggerBelowFilterAngle() {
        let rig = FixRig { s in s.lid.openTriggerAngle = 5 }
        rig.hold(0, for: 0.5)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: true)
        rig.settle()
        rig.clock.advance(3)
        rig.move(from: 0, to: 100, degreesPerSecond: 30)
        rig.lid.clamshell(closed: false, at: rig.clock.now, scriptedInput: true)
        rig.settle()
        rig.hold(100, for: 1)
        #expect(rig.playedOpens.count == 1 && rig.opens.count == 1, "\(rig.opens)")
        #expect(rig.held.first?.contains("angle 6.") == true, "\(rig.held)")
        if let line = rig.playedOpens.first, let r = line.range(of: "angle="),
           let a = Double(line[r.upperBound...].prefix(while: { $0 != "°" })) {
            #expect(a >= 8 && a < 12, "played at \(a)°")
        }
    }

    @Test("clamshell open while the las (fresh) still reads 6°: held; the rest of the opening plays via the angle")
    func clamshellOpenBelow8() {
        let rig = FixRig()
        rig.hold(0, for: 0.5)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: true)
        rig.settle()
        rig.clock.advance(3)
        rig.move(from: 0, to: 6, degreesPerSecond: 15)
        rig.lid.clamshell(closed: false, at: rig.clock.now, scriptedInput: true)
        rig.settle()
        rig.move(from: 6, to: 100, degreesPerSecond: 40)
        rig.hold(100, for: 1)
        #expect(rig.playedOpens.count == 1 && rig.opens.count == 1, "\(rig.opens)")
        #expect(rig.playedOpens.first?.contains("via=angle") == true)
        // The held clamshell edge counts as seen: the next close is still reported by the clamshell fallback.
        rig.move(from: 100, to: 2, degreesPerSecond: 5)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: true)
        rig.settle()
        #expect(rig.log.lines.filter { $0.hasPrefix("lid closed #") && $0.contains("via=clamshell") }.count == 1)
    }

    @Test("lid-open wake: a clamshell open before HasPoweredOn reaches the lid after didWake and plays once")
    func clamshellOpenBeforeDidWake() {
        let rig = FixRig()
        rig.hold(100, for: 0.5)
        for a in [70.0, 35, 2] { rig.hold(a, for: 0.1) }        // fast close (close sound)
        rig.hold(0, for: 0.5)
        rig.power.injectSystem(.clamshell(closed: true, causesSleep: true))
        rig.settle()
        rig.clock.advance(5)
        rig.power.injectSystem(.willSleep)
        rig.settle()
        rig.lid.setRequirement(running: false, pollHz: 10)      // EnergyPolicy: asleep → las off
        rig.settle()
        // Opening the lid wakes the Mac: SystemPowerMonitor reports the clamshell at WillPowerOn, before HasPoweredOn.
        rig.power.injectSystem(.clamshell(closed: false, causesSleep: true))
        rig.settle()
        #expect(rig.opens.isEmpty, "\(rig.opens)")
        #expect(rig.log.lines(containing: "while asleep: to the lid detector after didWake").count == 1)
        rig.power.injectSystem(.hasPoweredOn)
        rig.settle()
        rig.lid.setRequirement(running: true, pollHz: 10)
        rig.clock.advance(0.5)
        rig.hold(110, for: 1)                                    // las back: the lid is up, no second open
        #expect(rig.playedOpens.count == 1 && rig.opens.count == 1, "\(rig.opens)")
        #expect(rig.playedOpens.first?.contains("via=clamshell") == true)
    }

    @Test("dark wake: a hardware clamshell open is held, then plays when the capabilities reach full wake")
    func darkWakeClamshellRetry() {
        let rig = FixRig()
        rig.hold(0, for: 0.5)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: false)
        rig.settle()
        rig.clock.advance(10)                                    // the las was off: its angle is stale
        rig.wake.value = LidWakeState(capabilities: 0x1, clamshellClosed: false)
        rig.lid.clamshell(closed: false, at: rig.clock.now, scriptedInput: false)
        rig.settle()
        #expect(rig.opens.isEmpty)
        #expect(rig.held.first?.contains("System Capabilities 0x1") == true, "\(rig.held)")
        rig.power.injectSystem(.capabilities(0x1))               // still dark: nothing
        rig.settle()
        #expect(rig.opens.isEmpty)
        rig.wake.value = LidWakeState(capabilities: 0xF, clamshellClosed: false)
        rig.power.injectSystem(.capabilities(0xF))
        rig.settle()
        #expect(rig.playedOpens.count == 1 && rig.playedOpens.first?.contains("via=clamshell") == true, "\(rig.opens)")
        #expect(rig.log.lines(containing: "held clamshell open released (full wake)").count == 1)
        rig.power.injectSystem(.hasPoweredOn)                    // a later retry finds nothing held
        rig.settle()
        #expect(rig.opens.count == 1)
    }

    @Test("a held clamshell open is dropped when the lid closes again before it may play")
    func heldThenClosed() {
        let rig = FixRig()
        rig.hold(0, for: 0.5)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: false)
        rig.clock.advance(5)
        rig.wake.value = LidWakeState(capabilities: 0x1, clamshellClosed: false)
        rig.lid.clamshell(closed: false, at: rig.clock.now, scriptedInput: false)
        rig.lid.clamshell(closed: true, at: rig.clock.now + 1, scriptedInput: false)
        rig.settle()
        rig.wake.value = LidWakeState(capabilities: 0xF, clamshellClosed: true)
        rig.lid.retryHeldOpen(why: "test")
        rig.settle()
        #expect(rig.opens.isEmpty && rig.log.lines.filter { $0.hasPrefix("lid closed #") }.isEmpty, "\(rig.log.lines)")
    }

    @Test("causesSleep follows the registry after a wake with the lid still closed (dock display attached)")
    func causesSleepAfterWake() {
        let rig = FixRig()
        rig.registry.value = ClamshellState(closed: true, causesSleep: true)
        rig.power.injectSystem(.clamshell(closed: true, causesSleep: true))
        rig.power.injectSystem(.willSleep)
        rig.settle()
        rig.registry.value = ClamshellState(closed: true, causesSleep: false)   // display attached while asleep
        rig.power.injectSystem(.hasPoweredOn)
        rig.settle()
        #expect(rig.updates.all.contains(.clamshellSleeps(false)), "\(rig.updates.all)")
        #expect(rig.log.lines(containing: "power: clamshell causesSleep=false (wake)").count == 1)
        // No repeat while it stays; the display detached later (seen on a capability change) flips it back.
        rig.power.injectSystem(.capabilities(0xF))
        rig.settle()
        #expect(rig.updates.all.filter { $0 == .clamshellSleeps(false) }.count == 1)
        rig.registry.value = ClamshellState(closed: true, causesSleep: true)
        rig.power.injectSystem(.capabilities(0x7))
        rig.settle()
        #expect(rig.updates.all.last == .clamshellSleeps(true))
    }
}

// MARK: - The las start → stop race

private final class SlowLidBackend: LidBackend, @unchecked Sendable {
    let openDelay: Double
    let angle = Box(110.0)
    private let lock = NSLock()
    private var _polls = 0
    var polls: Int { lock.withLock { _polls } }
    init(openDelay: Double) { self.openDelay = openDelay }
    func isPresent() -> Bool { true }
    func openDevice() -> LidOpenResult {
        Thread.sleep(forTimeInterval: openDelay)            // IOHIDManagerCreate + CopyDevices + IOHIDDeviceOpen
        return .opened(SlowLidDevice(backend: self))
    }
    fileprivate func countPoll() { lock.withLock { _polls += 1 } }
}

private final class SlowLidDevice: LidDevice, @unchecked Sendable {
    private weak var backend: SlowLidBackend?
    private let closed = DispatchSemaphore(value: 0)
    private var queue: DispatchQueue?
    private var activated = false
    init(backend: SlowLidBackend) { self.backend = backend }
    func getFeatureReport(_ id: UInt8, _ buffer: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> (IOReturn, Int) {
        backend?.countPoll()
        let v = UInt32(((backend?.angle.value ?? 0) * 100).rounded())
        let bytes: [UInt8] = id == 7 ? [7, UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), 0, 0] : [1, UInt8(v / 100), 0]
        for (i, b) in bytes.enumerated() where i < capacity { buffer[i] = b }
        return (0, bytes.count)
    }
    func activate(queue: DispatchQueue, onInputReport: @escaping (IOReturn, UnsafePointer<UInt8>, Int) -> Void,
                  onRemoved: @escaping () -> Void) {
        self.queue = queue
        activated = true
    }
    func invalidate() {
        if activated, let queue { queue.async { self.closed.signal() } } else { closed.signal() }
    }
    func waitClosed(timeout: Double) -> Bool { closed.wait(timeout: .now() + timeout) == .success }
    func forceClose(_ why: String) {}
}

@Suite("Phase B fixes: las polling (fake backend, real time)", .serialized)
struct PhaseBLasFixTests {
    private func coordinator(_ service: LidAngleService, log: TestLog? = nil, sound: RecordingSound = RecordingSound(),
                             wake: (@Sendable () -> LidWakeState)? = nil) -> (LidCoordinator, EventHub) {
        var s = SlapperSettings()
        s.lid.openCloseEnabled = true
        let hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(),
                           arbiter: SharedArbiter(config: ArbiterConfig(), launchedAt: 0), ids: EventIDs(), log: log?.logger,
                           muted: false, readsRegistry: false, onUSB: { _ in })
        let lid = LidCoordinator(service: service, queue: service.queue, hub: hub, sound: sound,
                                 resolvers: TestPacks.box(), motion: LidMotionMailbox(), settings: s, log: log?.logger,
                                 muted: false, wakeState: wake, onLive: { _ in }, onState: { _ in })
        return (lid, hub)
    }

    @Test("setRequirement(running: true) then (running: false) at once: the las ends up stopped")
    func startThenStop() {
        let backend = SlowLidBackend(openDelay: 0.05)
        let service = LidAngleService(backend: backend, timing: LidAngleService.Timing())
        let (lid, _) = coordinator(service)
        lid.setRequirement(running: true, pollHz: 10)
        lid.setRequirement(running: false, pollHz: 10)
        Thread.sleep(forTimeInterval: 0.6)
        let polls = backend.polls
        #expect(service.state == .stopped, "las \(service.state) after the stop request; \(polls) GetReports")
        #expect(polls <= 1, "\(polls) GetReports")
        service.stop()
    }

    @Test("dark wake with the lid opened: las readings are held, the first reading after full wake plays the open")
    func darkWakeLasReadings() {
        let backend = SlowLidBackend(openDelay: 0)
        backend.angle.value = 0
        let service = LidAngleService(backend: backend, timing: LidAngleService.Timing())
        let caps = Box<UInt32?>(0x1)
        let log = TestLog("fix-las")
        let sound = RecordingSound()
        let (lid, hub) = coordinator(service, log: log, sound: sound,
                                     wake: { LidWakeState(capabilities: caps.value, clamshellClosed: false) })
        lid.setRequirement(running: true, pollHz: 30)
        Thread.sleep(forTimeInterval: 0.4)                      // closed: the detector starts .closed
        for i in 1...25 {                                       // 0 → 100° in 0.5 s
            backend.angle.value = Double(i) * 4
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.5)
        lid.sync()
        hub.queue.sync {}
        let opensWhileDark = log.lines.filter { $0.hasPrefix("lid opened #") }
        let heldLines = log.lines.filter { $0.hasPrefix("lid open held") }
        caps.value = 0xF                                        // full wake
        Thread.sleep(forTimeInterval: 0.3)
        lid.sync()
        hub.queue.sync {}
        lid.setRequirement(running: false, pollHz: 30)
        let opens = log.lines.filter { $0.hasPrefix("lid opened #") }
        #expect(opensWhileDark.isEmpty, "\(opensWhileDark)")
        #expect(!heldLines.isEmpty && heldLines.count <= 2, "\(heldLines)")     // rate-limited
        #expect(opens.count == 1 && opens.first?.contains("verdict=play") == true, "\(opens)")
        #expect(sound.plays.filter { $0.hasPrefix("lid-open_") }.count == 1)
        service.stop()
    }
}

// MARK: - Charger edges (trailing-edge debounce in the coordinator)

@Suite("Phase B fixes: charger edges", .serialized)
struct PhaseBPowerFixTests {
    private final class Rig {
        let log = TestLog("fix-power")
        let sound = RecordingSound()
        let hub: EventHub
        let power: PowerCoordinator
        init() {
            var s = SlapperSettings()
            s.power.enabled = true
            hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(),
                           arbiter: SharedArbiter(config: ArbiterConfig(), launchedAt: 0), ids: EventIDs(), log: log.logger,
                           muted: false, readsRegistry: false, onUSB: { _ in })
            let lid = LidCoordinator(service: nil, queue: DispatchQueue(label: "fix.power.lid"), hub: hub, sound: sound,
                                     resolvers: TestPacks.box(), motion: LidMotionMailbox(), settings: s, log: nil,
                                     muted: false, simulatedPolling: false, onLive: { _ in }, onState: { _ in })
            power = PowerCoordinator(sensors: false, hub: hub, lid: lid,
                                     usb: USBCoordinator(monitor: nil, hub: hub, log: nil), log: log.logger, onUpdate: { _ in })
        }
        func flush() {
            power.queue.sync {}
            hub.queue.sync {}
        }
    }

    @Test("a dropout while charging (AC → battery → AC within 0.1 s) plays nothing; a real unplug plays after 0.3 s")
    func dropout() {
        let rig = Rig()
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: true, adapter: PowerAdapterInfo(watts: 70)))
        rig.flush()
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: false))
        rig.flush()
        // The cable moved: a slap now is its jolt, before any edge settles.
        #expect(rig.hub.arbiter.impactSuppression(at: MonotonicClock.now()) == ArbiterReason.plugJolt)
        Thread.sleep(forTimeInterval: 0.1)
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: true, adapter: PowerAdapterInfo(watts: 70)))
        Thread.sleep(forTimeInterval: 0.6)
        rig.flush()
        #expect(rig.log.lines(containing: "power disconnected #").isEmpty && rig.log.lines(containing: "power connected #").isEmpty,
                "\(rig.log.lines)")
        #expect(rig.sound.plays.isEmpty)
        let t0 = MonotonicClock.now()
        rig.power.injectSnapshot(PowerSourceSnapshot(onExternalPower: false))
        rig.flush()
        #expect(rig.log.lines(containing: "power disconnected #").isEmpty)        // not before it held 0.3 s
        #expect(waitUntil(timeout: 2) { !rig.log.lines(containing: "power disconnected #").isEmpty })
        let dt = MonotonicClock.now() - t0
        #expect(dt >= 0.29 && dt < 1.0, "\(dt) s")
        #expect(rig.log.lines(containing: "power disconnected #").first?.contains("adapter={70 W}") == true)
        rig.flush()
        #expect(rig.sound.plays.count == 1 && rig.sound.plays[0].hasPrefix("power-disconnect_"))
        rig.power.stop()
    }
}

// MARK: - Menu-bar angle

@Suite("Phase B fixes: menu-bar angle display")
struct PhaseBAngleDisplayTests {
    @Test("hysteresis: whole degrees, a change only ≥ 0.75° away from the shown value")
    func rule() {
        let d = AppController.displayedLidAngle
        #expect(d(nil, 104.4) == 104 && d(nil, 104.5) == 105 && d(104, nil) == nil && d(nil, .nan) == nil)
        #expect(d(104, 104.5) == 104 && d(104, 104.74) == 104 && d(104, 104.75) == 105)
        #expect(d(105, 104.3) == 105 && d(105, 104.25) == 104)
        #expect(d(104.4, 104.4) == 104)                         // a non-integer shown value is replaced
        #expect(d(90, 100) == 100)
    }

    /// Review finding (phase B): a lid at rest at 104.45° made the menu bar flip 104°/105° 47 times in 10 s.
    @MainActor
    @Test("a lid at rest at 104.45° (±0.05°) shows one number for 10 s; a moving lid still follows every degree")
    func noFlickerAtRest() {
        let clock = TestClock(5000)
        let live = Sink<LidLiveUpdate>()
        var s = SlapperSettings()
        s.general.menuBarDisplay = .lidAngle
        let hub = EventHub(settings: s, sound: RecordingSound(), resolvers: TestPacks.box(),
                           arbiter: SharedArbiter(config: ArbiterConfig(), launchedAt: 0), ids: EventIDs(), log: nil,
                           muted: true, readsRegistry: false, clock: clock.closure, onUSB: { _ in })
        let lid = LidCoordinator(service: nil, queue: DispatchQueue(label: "fix.angle"), hub: hub, sound: RecordingSound(),
                                 resolvers: TestPacks.box(), motion: LidMotionMailbox(), settings: s, log: nil, muted: true,
                                 clock: clock.closure, simulatedPolling: false, onLive: live.closure, onState: { _ in })
        lid.setRequirement(running: true, pollHz: 10)
        var rng = SplitMix64(seed: 3)
        for _ in 0..<100 {
            clock.advance(0.1)
            let noise = (Double(rng.next() % 10_001) / 10_000 * 2 - 1) * 0.05
            lid.injectAngle(((104.45 + noise) * 100).rounded() / 100)
            lid.sync()
        }
        for i in 1...40 {                                        // then 104.45 → 84.45 at 5 °/s
            clock.advance(0.1)
            lid.injectAngle(104.45 - 0.5 * Double(i))
            lid.sync()
        }
        let m = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: URL(fileURLWithPath: "/tmp/fix.log"))
        m.update { $0.general.menuBarDisplay = .lidAngle }
        var texts: [String] = []
        var restTexts = Set<String>()
        for u in live.all {
            let reading = u.angle.map { ($0 * 10).rounded() / 10 }        // AppController.handleLidLive
            m.live.lidAngle = AppController.displayedLidAngle(shown: m.live.lidAngle, reading: reading)
            guard let t = m.menuBarText else { continue }
            if (u.angle ?? 0) >= 104.3 { restTexts.insert(t) }              // the lid at rest (before the descent)
            if texts.last != t { texts.append(t) }
        }
        #expect(restTexts.count == 1, "at rest: \(restTexts.sorted())")
        #expect(texts.last == "85°" || texts.last == "84°", "\(texts.suffix(3))")
        #expect(texts.count >= 19, "moving: \(texts.count) values")      // ~20 whole degrees on the way down
    }
}
