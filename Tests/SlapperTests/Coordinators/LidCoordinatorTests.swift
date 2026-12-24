// LidCoordinatorTests.swift — the hinge path without a sensor: scripted readings (every poll fed explicitly, 10 Hz
// las refresh polled at 30 Hz) → estimator → detector → .lid events → the EventHub; CreakModel → the creak loop;
// isMoving → the slap gate's mailbox; clamshell fallback.
import Foundation
import Testing
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware
@testable import SlapAudio

private final class LidRig {
    let clock = TestClock(2000)
    let sound = RecordingSound()
    let log = TestLog("lid")
    let motion = LidMotionMailbox()
    let live = Sink<LidLiveUpdate>()
    let hub: EventHub
    let lid: LidCoordinator

    init(muted: Bool = false, _ configure: (inout SlapperSettings) -> Void = { _ in }) {
        var s = SlapperSettings()
        s.lid.creakEnabled = true
        s.lid.openCloseEnabled = true
        configure(&s)
        let arbiter = SharedArbiter(config: ArbiterConfig(settings: s.advanced), launchedAt: 0)
        hub = EventHub(settings: s, sound: sound, resolvers: TestPacks.box(), arbiter: arbiter, ids: EventIDs(),
                       log: log.logger, muted: muted, readsRegistry: false, clock: clock.closure, onUSB: { _ in })
        lid = LidCoordinator(service: nil, queue: DispatchQueue(label: "test.lid"), hub: hub, sound: sound,
                             resolvers: TestPacks.box(), motion: motion, settings: s, log: log.logger, muted: muted,
                             clock: clock.closure, simulatedPolling: false, onLive: live.closure, onState: { _ in })
        lid.setRequirement(running: true, pollHz: 30)
    }

    /// The las refreshes every 0.1 s; polled at 30 Hz: each value is seen three times.
    func move(from a0: Double, to a1: Double, degreesPerSecond rate: Double) {
        let steps = max(1, Int((abs(a1 - a0) / (rate * 0.1)).rounded()))
        for i in 0...steps {
            let a = a0 + (a1 - a0) * Double(i) / Double(steps)
            hold(a, for: 0.1)
        }
    }

    func hold(_ angle: Double, for seconds: Double) {
        for _ in 0..<max(1, Int((seconds * 30).rounded())) {
            clock.advance(1.0 / 30)
            lid.injectAngle(angle)
        }
        lid.sync()
        hub.queue.sync {}
    }

    var lidLines: [String] { log.lines.filter { $0.hasPrefix("lid closed #") || $0.hasPrefix("lid opened #") } }
}

@Suite("LidCoordinator", .serialized)
struct LidCoordinatorTests {
    @Test("slow close: creak loop starts loud at ~25°/s, close fires via the angle near 30°, the loop stops when still")
    func slowClose() {
        let rig = LidRig()
        rig.hold(110, for: 0.3)
        rig.move(from: 110, to: 3, degreesPerSecond: 25)
        #expect(rig.lidLines.count == 1)
        let line = rig.lidLines.first ?? ""
        #expect(line.hasPrefix("lid closed #") && line.contains("via=angle"), "\(line)")
        if let r = line.range(of: "angle="), let v = Double(line[r.upperBound...].prefix(while: { $0 != "°" })) {
            #expect(v <= 33 && v > 25, "fired at \(v)°")
        }
        #expect(rig.sound.plays.contains { $0.hasPrefix("lid-close_") })
        guard case .startLoop(.creak, let file, let gain, let rate)? = rig.sound.loopStarts.first else {
            Issue.record("no creak loop: \(rig.sound.calls.prefix(5))")
            return
        }
        #expect(file.hasPrefix("lid-creak_"))
        #expect(gain > 0.3 && gain <= 0.72 + 1e-3, "start gain \(gain)")         // ≤ 1 × 0.9 creak × 0.8 master
        #expect(rate >= 0.8 && rate < 0.9, "rate \(rate)")
        #expect(rig.sound.loopUpdates.count > 30)
        #expect(rig.sound.loopStops == 0)
        rig.hold(3, for: 1.5)        // still: velocity expires (0.3 s), gain decays (τ 50 ms), then 0.5 s silent → stop
        #expect(rig.sound.loopStops == 1)
        #expect(rig.log.lines(containing: "creak loop stop (silent 0.5 s)").count == 1)
        // A closing lid below 70° warmed the engine up for the close sound.
        #expect(rig.sound.calls.contains(.warmUp))
    }

    @Test("fast close with 3 readings fires predictively; fast reopen opens; both are too fast to creak")
    func fastCloseAndReopen() {
        let rig = LidRig()
        rig.hold(105, for: 0.5)
        for a in [70.0, 35, 2] { rig.hold(a, for: 0.1) }
        rig.hold(2, for: 1.0)
        rig.move(from: 2, to: 105, degreesPerSecond: 100)
        rig.hold(105, for: 1.2)
        #expect(rig.lidLines.count == 2, "\(rig.lidLines)")
        #expect(rig.lidLines.first?.contains("lid closed") == true && rig.lidLines.first?.contains("angle=35.0°") == true)
        #expect(rig.lidLines.last?.contains("lid opened") == true)
        // The creak (if it started at all on the slow ends) never got loud.
        for case .startLoop(_, _, let gain, _) in rig.sound.loopStarts { #expect(gain < 0.4, "gain \(gain)") }
    }

    @Test("aborted close above 30° is silent; jitter around 30° at low speed never fires")
    func abortedAndJitter() {
        let rig = LidRig()
        rig.hold(105, for: 0.3)
        rig.move(from: 105, to: 40, degreesPerSecond: 60)
        rig.move(from: 40, to: 105, degreesPerSecond: 60)
        rig.move(from: 105, to: 31, degreesPerSecond: 5)
        for i in 0..<12 { rig.hold(i % 2 == 0 ? 29.6 : 30.4, for: 0.1) }
        #expect(rig.lidLines.isEmpty, "\(rig.lidLines)")
    }

    @Test("clamshell fallback: a slow close is reported by the clamshell message; duplicates are ignored")
    func clamshellFallback() {
        let rig = LidRig()
        rig.hold(100, for: 0.3)
        rig.move(from: 100, to: 2, degreesPerSecond: 5)          // too slow for the angle path
        #expect(rig.lidLines.isEmpty)
        rig.lid.clamshell(closed: true, at: rig.clock.now, scriptedInput: true)
        rig.lid.clamshell(closed: true, at: rig.clock.now + 0.5, scriptedInput: true)
        rig.lid.sync()
        rig.hub.queue.sync {}
        #expect(rig.lidLines.count == 1 && rig.lidLines[0].contains("via=clamshell"))
        rig.move(from: 2, to: 10, degreesPerSecond: 4)
        rig.clock.advance(2)
        rig.lid.clamshell(closed: false, at: rig.clock.now, scriptedInput: true)
        rig.lid.sync()
        rig.hub.queue.sync {}
        #expect(rig.lidLines.count == 2 && rig.lidLines[1].contains("lid opened") && rig.lidLines[1].contains("via=clamshell"))
        #expect(rig.log.lines(containing: "no transition").count == 1)
    }

    @Test("moving lid → the slap gate's mailbox (with lead and hold); live updates reach the main actor")
    func motionMailbox() {
        let rig = LidRig()
        rig.hold(105, for: 0.5)
        let before = rig.clock.now
        #expect(!rig.motion.isMoving(at: before))
        rig.move(from: 105, to: 80, degreesPerSecond: 20)
        let during = rig.clock.now
        #expect(rig.motion.isMoving(at: during))
        #expect(rig.motion.isMoving(at: before + 0.15))          // lead: the jolt right before motion registered
        rig.hold(80, for: 1.5)
        #expect(!rig.motion.isMoving(at: rig.clock.now))
        let updates = rig.live.all
        #expect(updates.contains { $0.moving } && updates.last?.moving == false)
        #expect(updates.last?.angle == 80)
    }

    @Test("muted: creak decisions are logged, the engine is never called; creak off: no loop at all")
    func mutedAndOff() {
        let muted = LidRig(muted: true)
        muted.hold(110, for: 0.3)
        muted.move(from: 110, to: 60, degreesPerSecond: 20)
        muted.hold(60, for: 1)
        #expect(muted.sound.calls.isEmpty)
        #expect(muted.log.lines(containing: "creak loop start").first?.contains("output=muted") == true)
        let off = LidRig { s in s.lid.creakEnabled = false }
        off.hold(110, for: 0.3)
        off.move(from: 110, to: 60, degreesPerSecond: 20)
        #expect(off.sound.loopStarts.isEmpty)
    }

    @Test("a closed lid that reads 0.00 / 359.99° (wrap-around) stays closed: no open, angle 0, not moving")
    func wrapAround() {
        #expect(LidCoordinator.hingeAngle(359.99) == 0)
        #expect(LidCoordinator.hingeAngle(360) == 0)
        #expect(LidCoordinator.hingeAngle(250) == 250)
        #expect(LidCoordinator.hingeAngle(0.03) == 0.03)
        let rig = LidRig()
        for i in 0..<30 { rig.hold(i % 3 == 0 ? 359.99 : (i % 3 == 1 ? 0 : 0.01), for: 0.1) }
        #expect(rig.lidLines.isEmpty, "\(rig.lidLines)")
        #expect(rig.live.all.last?.angle == 0 || rig.live.all.last?.angle == 0.01)
        #expect(rig.live.all.allSatisfy { ($0.angle ?? 0) < 1 })
        #expect(!rig.motion.isMoving(at: rig.clock.now))
        #expect(rig.log.lines(containing: "closed lid wraps below 0°").count == 1)
        #expect(rig.sound.loopStarts.isEmpty)
    }
}
