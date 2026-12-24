// VisualCoordinatorTests.swift — (C-app) Motion Cues and Lid Effects driven by synthetic samples and hinge angles,
// with both overlays in their dry runs (SLAPPER_MOTIONCUES_DRY_RUN, SLAPPER_LIDFX_DRY_RUN: off-screen layers and a
// synthetic desktop — no window, no capture, no Screen Recording check). Mutual exclusion and the pauses (screen
// locked, Low Power Mode) are decisions in the log.
import Foundation
import Testing
import SlapCore
@testable import Slapper

@MainActor
final class VisualRig {
    let log = TestLog("visual")
    let model: SlapperModel
    let tap: MotionSampleTap
    let angles = LidAngleMailbox()
    let visual: VisualCoordinator

    init(_ configure: (inout SlapperSettings) -> Void) {
        model = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: log.logger.fileURL)
        model.update(configure)
        let env = AppEnvironment(["SLAPPER_MOTIONCUES_DRY_RUN": "1", "SLAPPER_LIDFX_DRY_RUN": "1", "SLAPPER_SAFE_MODE": "1",
                                  "SLAPPER_MUTE": "1", "SLAPPER_NO_SENSORS": "1"])
        tap = MotionSampleTap(onBatch: { _ in })               // the tests hand batches to motionSamples directly
        visual = VisualCoordinator(environment: env, model: model, log: log.logger, motionTap: tap, lidAngles: angles,
                                   previewCreak: {})
    }

    func update(_ context: SystemContext = SystemContext(), reason: String = "test") {
        visual.update(settings: model.settings, context: context, reason: reason)
    }

    func wait(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    /// Waits for `count` log lines containing `text`. The timeouts are generous: the render timer runs on the main
    /// queue, which other main-actor suites (offscreen view renders) may hold for seconds in a full `make test`.
    func waitFor(_ text: String, count: Int = 1, timeout: Double = 15) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while log.lines(containing: text).count < count, Date() < end { await wait(0.02) }
        return log.lines(containing: text).count >= count
    }
}

@MainActor
@Suite("VisualCoordinator dry runs (phase C)", .serialized)
struct VisualCoordinatorTests {
    @Test("Motion Cues: settles at rest, flows down when accelerating, 0 fps at rest; paused while locked")
    func motionCues() async {
        let rig = VisualRig { $0.motionCues.enabled = true }
        defer { rig.visual.shutdown() }
        rig.update()
        #expect(!rig.log.lines(containing: "motion cues on look=lava").isEmpty, "\(rig.log.lines)")
        #expect(!rig.log.lines(containing: "(dry run: off-screen layers, no window)").isEmpty)
        #expect(rig.tap.isActive)
        let t0 = MonotonicClock.now()
        rig.visual.motionSamples(samples(from: t0, seconds: 1.5, rate: 60, (0, 0, -1)))
        #expect(await rig.waitFor("gravity baseline settled"))
        // Accelerating forward: the reading moves against the motion (reading = gravity − acceleration).
        rig.visual.motionSamples(samples(from: t0 + 1.5, seconds: 0.8, rate: 60, (0, -0.25, -1)))
        #expect(await rig.waitFor("motion cues moving"), "\(rig.log.lines)")
        let moving = rig.log.lines(containing: "motion cues moving").first ?? ""
        #expect(moving.contains("down: accelerating"), "\(moving)")
        rig.visual.motionSamples(samples(from: t0 + 2.3, seconds: 3, rate: 60, (0, 0, -1)))
        #expect(await rig.waitFor("motion cues at rest", timeout: 15), "\(rig.log.lines)")
        var locked = SystemContext()
        locked.screenLocked = true
        rig.update(locked, reason: "screen locked")
        #expect(!rig.log.lines(containing: "motion cues paused (screen locked)").isEmpty)
        #expect(!rig.log.lines(containing: "motion cues overlay stopped").isEmpty)
        #expect(!rig.tap.isActive)
    }

    @Test("Lid Effects: the fold follows the hinge (dry-run pipeline), unfolds above engageAngle")
    func lidEffects() async {
        let rig = VisualRig { s in
            s.lidEffects.enabled = true
            s.lidEffects.style = .dusk
        }
        defer { rig.visual.shutdown() }
        rig.update()
        #expect(!rig.log.lines(containing: "lid effects on style=dusk").isEmpty, "\(rig.log.lines)")
        #expect(await rig.waitFor("lid effects prepared"), "\(rig.log.lines)")
        func peak(_ line: String) -> Double? {
            line.range(of: #"peak progress ([0-9.]+)"#, options: .regularExpression)
                .flatMap { Double(line[$0].split(separator: " ").last ?? "") }
        }
        // At 40° the target is smoothstep((90 − 40) / 87) ≈ 0.61; the follower gets there only as fast as the main
        // queue renders (other suites share it), so only the range is checked, and a fold starved of frames by
        // another suite is tried again (up to 4 folds).
        var over = ""
        for attempt in 1...4 {
            // Fresh 40° readings at 10 Hz, as the lid service sends them, until the fold shows (a reading that went
            // stale before the first frame unfolds it again).
            for _ in 0..<300 where rig.log.lines(containing: "lid effects fold starts").count < attempt {
                rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 40, velocity: -30))
                rig.visual.lidMoved()
                await rig.wait(0.05)
            }
            #expect(rig.log.lines(containing: "lid effects fold starts").count >= attempt, "\(rig.log.lines)")
            for _ in 0..<25 {                                               // keep the reading fresh
                rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 40, velocity: 0))
                rig.visual.lidMoved()
                await rig.wait(0.05)
            }
            rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 120, velocity: 40))
            for _ in 0..<400 where rig.log.lines(containing: "lid effects fold over").count < attempt {
                rig.angles.update(LidReading(t: MonotonicClock.now(), angle: 120, velocity: 0))
                await rig.wait(0.05)
            }
            over = rig.log.lines(containing: "lid effects fold over").last ?? ""
            if let p = peak(over), p > 0.15 { break }
        }
        #expect(peak(over).map { $0 > 0.15 && $0 <= 0.62 } == true, "\(over)")
    }

    @Test("both on: Lid Effects pauses for Motion Cues; Low Power Mode pauses both")
    func exclusion() async {
        let rig = VisualRig { s in
            s.lidEffects.enabled = true
            s.motionCues.enabled = true
        }
        defer { rig.visual.shutdown() }
        rig.update()
        #expect(!rig.log.lines(containing: "lid effects paused (motion cues)").isEmpty, "\(rig.log.lines)")
        #expect(!rig.log.lines(containing: "motion cues on").isEmpty)
        var low = SystemContext()
        low.lowPowerMode = true
        rig.update(low, reason: "low power")
        #expect(!rig.log.lines(containing: "motion cues paused (Low Power Mode)").isEmpty)
        rig.model.update { $0.motionCues.enabled = false }
        rig.update(low, reason: "motion cues off")
        #expect(!rig.log.lines(containing: "lid effects paused (Low Power Mode)").isEmpty)
        rig.update(SystemContext(), reason: "on AC")
        #expect(!rig.log.lines(containing: "lid effects on style=drift").isEmpty)
        rig.visual.requestScreenRecording()
        #expect(!rig.log.lines(containing: "screen recording: not requested").isEmpty)   // never prompts here
    }
}
