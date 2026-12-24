// AntiTheftPipelineTests.swift — TamperDetector and AntiTheftMachine together, wired the way the app does it
// (a fake controller: ticks at nextDeadline, monitorTamper(true) rebaselines the detector, reasons become
// .tamper inputs). Synthetic 100 Hz accelerometer and 10 Hz hinge streams: a push while arming and while settling
// are ignored, a later push alarms, handling escalates to level 4, quiet time re-arms, the hinge alarms again,
// unlocking restores everything; a long quiet night never alarms; the owner closing the lid right after arming
// does not alarm.
import Foundation
import Testing
@testable import SlapCore

private let t0 = 1000.0

/// The app's wiring without any system side effect.
private struct Rig {
    var machine: AntiTheftMachine
    var detector: TamperDetector
    var monitoring = false
    var record: [(t: Double, actions: [AntiTheftAction])] = []
    var phases: [(t: Double, phase: AntiTheftPhase, level: Int)] = []

    init(config: AntiTheftConfig, sensitivity: Double) {
        machine = AntiTheftMachine(config: config, enabled: true)
        detector = TamperDetector(config: TamperConfig(sensitivity: sensitivity))
    }

    mutating func send(_ input: AntiTheftInput, at t: Double) {
        ticks(upTo: t)
        apply(machine.handle(input, at: t), at: t)
    }

    mutating func ticks(upTo t: Double) {
        while let due = machine.nextDeadline, due <= t { apply(machine.handle(.tick, at: due), at: due) }
    }

    mutating func apply(_ actions: [AntiTheftAction], at t: Double) {
        for case .monitorTamper(let on) in actions {
            monitoring = on
            if on { detector.rebaseline(at: t) }
        }
        if !actions.isEmpty { record.append((t, actions)) }
        if phases.last.map({ $0.phase != machine.phase || $0.level != machine.level }) ?? true {
            phases.append((t, machine.phase, machine.level))
        }
    }

    mutating func feed(_ sample: IMUSample) {
        ticks(upTo: sample.t)
        // The app keeps feeding while the accelerometer runs; only reasons while monitoring reach the machine.
        if let r = detector.ingest(sample), monitoring { send(.tamper(r), at: sample.t) }
    }

    mutating func feed(_ reading: LidReading) {
        ticks(upTo: reading.t)
        if let r = detector.ingestLid(reading), monitoring { send(.tamper(r), at: reading.t) }
    }

    /// Merges both streams by time and the scripted inputs before samples at the same time.
    mutating func run(imu: [IMUSample], lid: [LidReading], script: [(Double, AntiTheftInput)]) {
        enum Item { case imu(IMUSample), lid(LidReading), input(AntiTheftInput) }
        var items: [(t: Double, order: Int, item: Item)] = []
        items += script.map { ($0.0, 0, .input($0.1)) }
        items += lid.map { ($0.t, 1, .lid($0)) }
        items += imu.map { ($0.t, 2, .imu($0)) }
        items.sort { $0.t != $1.t ? $0.t < $1.t : $0.order < $1.order }
        for x in items {
            switch x.item {
            case .imu(let s): feed(s)
            case .lid(let r): feed(r)
            case .input(let i): send(i, at: x.t)
            }
        }
    }

    func phaseNames() -> [String] {
        phases.map { $0.phase == .alarming ? "alarming\($0.level)" : $0.phase.rawValue }
    }
}

@Suite("Anti-Theft pipeline (detector + machine)")
struct AntiTheftPipelineTests {
    @Test("café: pushes while arming/settling ignored; push alarms; handling → level 4; quiet re-arms; lid alarms; unlock restores")
    func cafe() {
        var c = secFullConfig { $0.maxAlarmSeconds = 10 }
        c.armingDelay = 10
        var rig = Rig(config: c, sensitivity: 0.5)
        let extra: (Double) -> SIMD3<Double> = { t in
            SecPush(t0: 10, amplitude: 0.3).value(at: t)              // arming (lock at 5, armed at 15)
                + SecPush(t0: 16, amplitude: 0.3).value(at: t)        // settling (until 17)
                + SecPush(t0: 30, amplitude: 0.15).value(at: t)       // alarm, level 1
                + SecShake(t0: 40, t1: 43.2, amplitude: 0.3).value(at: t)   // handling: levels 2…4
        }
        let imu = secTrace(duration: 130, seed: 201, start: t0, extra: extra)
        let lid = secLidReadings(from: 0, to: 130, seed: 202, angle: secKeys([(100, 110), (100.5, 130)]))
        rig.run(imu: imu, lid: lid, script: [(t0, .enable(true)), (t0 + 5, .screenLocked), (t0 + 110, .screenUnlocked)])

        #expect(rig.phaseNames() == ["idle", "arming", "armed", "alarming1", "alarming2", "alarming3", "alarming4",
                                     "armed", "alarming1", "idle"], "\(rig.phases.map { ($0.t - t0, $0.phase, $0.level) })")
        let at = { (name: String) in rig.phases.first { ($0.phase == .alarming ? "alarming\($0.level)" : $0.phase.rawValue) == name }?.t }
        #expect(at("armed") == t0 + 15)
        #expect(at("alarming1").map { $0 > t0 + 30 && $0 < t0 + 30.3 } == true, "\(String(describing: at("alarming1")))")
        // Handling for 3.2 s climbs one level per second.
        let l4 = at("alarming4") ?? 0
        #expect(l4 > t0 + 42 && l4 < t0 + 43.3, "\(l4 - t0)")
        // Re-armed maxAlarmSeconds after the last touch (the shaking stops at 43.2).
        let rearm = rig.phases.filter { $0.phase == .armed }.last?.t ?? 0
        #expect(rearm > t0 + 52.5 && rearm < t0 + 54, "\(rearm - t0)")
        // The hinge alarms the second time; unlocking restores everything and plays the disarm cue.
        let second = rig.phases.last { $0.phase == .alarming }?.t ?? 0
        #expect(second > t0 + 100 && second < t0 + 100.5, "\(second - t0)")
        let last = rig.record.last.map { secEffects($0.actions) } ?? []
        #expect(last == AntiTheftMachine.restoreActions + [.playCue(EventKey.alarmDisarmed)], "\(last)")
        #expect(!rig.monitoring)
        // Selfies once per alarm, the volume override once per alarm, the siren restored once per timeout.
        let all = rig.record.flatMap { secEffects($0.actions) }
        #expect(all.filter { if case .takeSelfies = $0 { true } else { false } }.count == 2)
        #expect(all.filter { $0 == .overrideSystemVolume }.count == 2)
        #expect(all.filter { $0 == .stopSiren }.count == 2)                // timeout + disarm
        #expect(all.filter { $0 == .monitorTamper(true) }.count == 1)
    }

    @Test("a quiet night: 10 minutes armed at the most sensitive setting never alarms")
    func quietNight() {
        var rig = Rig(config: secFullConfig(), sensitivity: 1)
        let imu = secTrace(duration: 620, seed: 211, start: t0)
        let lid = secLidReadings(from: 0, to: 620, seed: 212, angle: { _ in 112 })
        rig.run(imu: imu, lid: lid, script: [(t0 + 5, .screenLocked), (t0 + 615, .screenUnlocked)])
        #expect(rig.phaseNames() == ["arming", "armed", "idle"], "\(rig.phases.map { ($0.t - t0, $0.phase) })")
    }

    @Test("the owner closing the lid right after arming (inside the settle window) does not alarm; opening it later does")
    func ownerClosesTheLid() {
        var rig = Rig(config: secFullConfig { $0.armingDelay = 5 }, sensitivity: 0.5)
        // Lock at 10 → armed at 15; the lid closes 15.2 → 16.4 with a small bump as it shuts; opened at 200.
        let imu = secTrace(duration: 220, seed: 221, start: t0,
                           extra: { t in SecPush(t0: 16.35, amplitude: 0.2, duration: 0.15).value(at: t) })
        let lid = secLidReadings(from: 0, to: 220, seed: 222, angle: secKeys([(15.2, 110), (16.4, 0), (200, 0), (201, 60)]))
        rig.run(imu: imu, lid: lid, script: [(t0 + 10, .screenLocked)])
        // Opening on (60 °/s) keeps reporting 5° steps: level 2 one second after the alarm started.
        #expect(rig.phaseNames() == ["arming", "armed", "alarming1", "alarming2"],
                "\(rig.phases.map { ($0.t - t0, $0.phase, $0.level) })")
        let alarm = rig.phases.first { $0.phase == .alarming }?.t ?? 0
        #expect(alarm > t0 + 200 && alarm < t0 + 200.3, "\(alarm - t0)")
        if let r = rig.record.last(where: { $0.actions.contains(.startSiren(level: 1)) }) {
            #expect(secLogs(r.actions).first?.contains("lid +") == true, "\(r.actions)")
        }
    }
}
