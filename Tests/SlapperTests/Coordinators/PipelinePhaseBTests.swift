// PipelinePhaseBTests.swift — the slap hot path with the shared arbiter (plug jolt, sleep, upgrade), the lid-motion
// gate (also for scripted impacts) and the impactLookahead hold.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware
@testable import SlapAudio

private final class PipeRig {
    let clock = TestClock(3000)
    let sound = RecordingSound()
    let log = TestLog("pipe")
    let outcomes = Sink<PipelineOutcome>()
    let arbiter = SharedArbiter(config: ArbiterConfig(), launchedAt: 0)
    let motion = LidMotionMailbox()
    let queue = DispatchQueue(label: "test.pipeline")
    let pipeline: SlapPipeline

    init(_ configure: (inout SlapperSettings) -> Void = { _ in }) {
        var s = SlapperSettings()
        s.slap.cooldown = 0.1
        configure(&s)
        let lib = PackLibrary(roots: [PackRoot(url: TestPaths.builtInPacks, source: .builtIn)])
        let pack = try! lib.pack(id: "whiny")
        pipeline = SlapPipeline(queue: queue, sound: sound, config: PipelineConfig(settings: s, muted: false), log: log.logger,
                                arbiter: arbiter, lidMotion: motion, hidIdle: { 10 }, clock: clock.closure,
                                onOutcome: outcomes.closure, onFlash: { _ in })
        pipeline.setPlanner(pack: pack, packID: "whiny", options: SlapPlannerOptions(settings: s, packID: "whiny", pack: pack))
        queue.sync {}
    }

    func inject(_ intensity: Double, at t: Double) {
        pipeline.inject(DebugEventScript.syntheticImpact(intensity: intensity, at: t))
        queue.sync {}
    }

    var accepted: Int { outcomes.all.filter { if case .accepted = $0 { true } else { false } }.count }
    var rejects: [String] { outcomes.all.compactMap { if case .rejected(let r) = $0 { r.reason } else { nil } } }
}

private func plug(_ t: Double) -> SlapEvent {
    SlapEvent(id: 1, time: t, source: .debug,
              kind: .usb(USBBurst(edge: .attached, devices: [USBDeviceInfo(entryID: 1, vendorID: 1, productID: 1)],
                                  portGroup: nil, start: t, end: t)))
}

@Suite("SlapPipeline with the shared arbiter (phase B)", .serialized)
struct PipelinePhaseBTests {
    @Test("a slap right after a plug is its jolt; asleep suppresses; an accepted slap is recorded (impact window)")
    func arbiter() {
        let rig = PipeRig()
        let t = rig.clock.now
        rig.arbiter.note(plug(t), now: t)
        rig.inject(0.8, at: t + 0.5)
        #expect(rig.rejects == [ArbiterReason.plugJolt])
        rig.inject(0.8, at: t + 2.5)
        #expect(rig.accepted == 1)
        #expect(rig.sound.plays.count == 1)
        // The slap holds back a lower-priority sound (portGeneric) but not a USB default sound.
        let usbDefault = SlapEvent(id: 2, time: t + 2.7, source: .debug, kind: .usb(USBBurst(edge: .attached, devices: [], portGroup: nil, start: t + 2.7, end: t + 2.7)))
        #expect(rig.arbiter.admit(usbDefault, priority: .usbDefault, now: t + 2.7) == .play)
        rig.arbiter.note(SlapEvent(id: 3, time: t + 10, source: .debug, kind: .sleep(.willSleep)), now: t + 10)
        rig.inject(0.8, at: t + 11)
        #expect(rig.rejects.last == ArbiterReason.asleep)
    }

    @Test("lid moving: weak hits are rejected (scripted ones too), hard hits ≥ 1.5 g still play; the guard can be off")
    func lidGate() {
        let rig = PipeRig()
        let t = rig.clock.now
        rig.motion.update(moving: true, at: t)
        rig.inject(0.3, at: t + 0.1)                   // 0.715 g
        #expect(rig.rejects == ["lid moving"])
        rig.inject(1.0, at: t + 0.2)                   // 1.8 g
        #expect(rig.accepted == 1)
        #expect(rig.log.lines(containing: "lidMoving=true").count == 2)
        let off = PipeRig { s in s.advanced.lidMotionGuard = false }
        off.motion.update(moving: true, at: off.clock.now)
        off.inject(0.3, at: off.clock.now + 0.1)
        #expect(off.accepted == 1)
    }

    @Test("impactLookahead: the hit waits; a plug noted meanwhile makes it a plug jolt, otherwise it plays")
    func lookahead() {
        let rig = PipeRig { s in s.advanced.impactLookahead = 0.2 }
        let t = rig.clock.now
        rig.inject(0.8, at: t)
        #expect(rig.log.lines(containing: "impact held").count == 1)
        rig.arbiter.note(plug(t + 0.1), now: t + 0.1)        // enumerates during the hold
        #expect(waitUntil { rig.rejects.count == 1 })
        #expect(rig.rejects == [ArbiterReason.plugJolt])
        #expect(rig.sound.plays.isEmpty)
        rig.clock.advance(5)
        rig.inject(0.8, at: rig.clock.now)
        #expect(waitUntil { rig.accepted == 1 })
        #expect(rig.sound.plays.count == 1)
    }
}
