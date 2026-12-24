// SensorTapsTests.swift — (C-app) the phase C sensor taps: TamperPipeline (one lock for the accelerometer and las
// queues; gated by monitoring; the siren raises only the linear threshold), MotionSampleTap (1/60 s means, batched to
// main), LidAngleMailbox and the scripted accelerometer. Synthetic samples only; nothing touches hardware.
import Foundation
import Testing
import SlapCore
@testable import Slapper

/// 100 Hz samples at `reading` for `seconds` from `t0`.
func samples(from t0: Double, seconds: Double, rate: Double = 100, _ reading: (x: Double, y: Double, z: Double)) -> [IMUSample] {
    let n = Int((seconds * rate).rounded())
    return (0..<n).map { i in IMUSample(t: t0 + Double(i) / rate, x: reading.x, y: reading.y, z: reading.z, seq: UInt16(truncatingIfNeeded: i)) }
}

@Suite("Phase C sensor taps")
struct SensorTapsTests {
    @Test("TamperPipeline: nothing while not monitoring; a push after the settle window is one motion reason")
    func tamperMotion() {
        let hits = Sink<TamperReason>()
        let tamper = TamperPipeline(config: TamperConfig(sensitivity: 0.5), onTamper: { reason, _ in hits.closure(reason) })
        for s in samples(from: 0, seconds: 3, (0.5, 0, -1)) { tamper.ingest(s) }
        #expect(hits.all.isEmpty && tamper.counts.samples == 0)
        tamper.setMonitoring(true, at: 10)
        for s in samples(from: 10, seconds: 4, (0, 0, -1)) { tamper.ingest(s) }          // settle + rest
        #expect(hits.all.isEmpty)
        for s in samples(from: 14, seconds: 0.3, (0.3, 0, -1)) { tamper.ingest(s) }      // a 0.3 g push
        #expect(hits.all.count == 1)
        if case .motion(let g, _)? = hits.all.first { #expect(g > 0.07) } else { Issue.record("not motion: \(hits.all)") }
        #expect(tamper.counts.samples == 430)
        tamper.setMonitoring(false, at: 15)
        for s in samples(from: 15, seconds: 1, (0.6, 0, -1)) { tamper.ingest(s) }
        #expect(hits.all.count == 1)
    }

    @Test("TamperPipeline: the hinge trigger (≥ 5°) through ingestLid; the lid switch off ignores it")
    func tamperLid() {
        let hits = Sink<TamperReason>()
        let tamper = TamperPipeline(config: TamperConfig(sensitivity: 0.5), onTamper: { reason, _ in hits.closure(reason) })
        tamper.setMonitoring(true, at: 0)
        tamper.ingestLid(LidReading(t: 1, angle: 110, velocity: 0))
        tamper.ingestLid(LidReading(t: 2.5, angle: 106, velocity: 0))                    // 4°: nothing
        #expect(hits.all.isEmpty)
        tamper.ingestLid(LidReading(t: 3, angle: 103.5, velocity: -5))                   // 6.5°
        #expect(hits.all == [.lidMoved(degrees: -6.5)])
        var off = TamperConfig(sensitivity: 0.5)
        off.lidEnabled = false
        tamper.setConfig(off)
        tamper.ingestLid(LidReading(t: 5, angle: 60, velocity: -30))
        #expect(hits.all.count == 1 && tamper.counts.lidReadings == 4)
    }

    @Test("TamperPipeline: while the siren sounds the linear threshold is ×3, tilt is unchanged")
    func sirenFactor() {
        let tamper = TamperPipeline(config: TamperConfig(sensitivity: 0.5), onTamper: { _, _ in })
        let base = TamperConfig(sensitivity: 0.5)
        tamper.setSirenActive(true)
        #expect(abs(tamper.currentConfig.linearG - base.linearG * TamperPipeline.sirenLinearFactor) < 1e-12)
        #expect(tamper.currentConfig.tiltDegrees == base.tiltDegrees)
        tamper.setMonitoring(true, at: 0)                                                // a new session keeps it
        #expect(abs(tamper.currentConfig.linearG - base.linearG * 3) < 1e-12)
        tamper.setSirenActive(false)
        #expect(tamper.currentConfig.linearG == base.linearG)
        // A push that would trigger at rest does not while the siren sounds.
        let hits = Sink<TamperReason>()
        let t2 = TamperPipeline(config: base, onTamper: { r, _ in hits.closure(r) })
        t2.setSirenActive(true)
        t2.setMonitoring(true, at: 0)
        for s in samples(from: 0, seconds: 3, (0, 0, -1)) { t2.ingest(s) }
        for s in samples(from: 3, seconds: 0.2, (0.15, 0, -1)) { t2.ingest(s) }          // 2× the base, < 3×
        #expect(hits.all.isEmpty)
    }

    @Test("MotionSampleTap: inactive drops everything; active hands 1/60 s means to the main queue in batches")
    @MainActor
    func motionTap() async {
        let batches = Sink<[IMUSample]>()
        let onMain = Sink<Bool>()
        let tap = MotionSampleTap(onBatch: { batch in
            onMain.closure(Thread.isMainThread)
            batches.closure(batch)
        })
        for s in samples(from: 0, seconds: 0.5, rate: 800, (0, 0, -1)) { tap.ingest(s) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(batches.all.isEmpty)
        tap.setActive(true)
        let input = samples(from: 1, seconds: 1, rate: 800, (0.1, -0.2, -1))
        DispatchQueue.global().sync { for s in input { tap.ingest(s) } }
        let end = Date().addingTimeInterval(20)              // the main actor may be busy with other suites' views
        while batches.all.flatMap({ $0 }).count < 58, Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        let all = batches.all.flatMap { $0 }
        #expect(onMain.all.allSatisfy { $0 } && !onMain.all.isEmpty)
        #expect((58...60).contains(all.count), "\(all.count) buckets")
        #expect(all.allSatisfy { abs($0.x - 0.1) < 1e-9 && abs($0.y + 0.2) < 1e-9 && abs($0.z + 1) < 1e-9 })
        #expect(zip(all, all.dropFirst()).allSatisfy { $1.t > $0.t })
        tap.setActive(false)
        #expect(!tap.isActive)
    }

    @Test("LidAngleMailbox keeps the latest finite reading")
    func lidMailbox() {
        let box = LidAngleMailbox()
        #expect(box.latest == nil)
        box.update(LidReading(t: 1, angle: 90, velocity: 0))
        box.update(LidReading(t: 2, angle: .nan, velocity: 0))
        #expect(box.latest?.angle == 90)
        box.clear()
        #expect(box.latest == nil)
    }

    @Test("ScriptedAccelerometer: 100 Hz from the first item; a held reading returns to rest")
    func scriptedAccel() {
        let queue = DispatchQueue(label: "test.scripted-accel")
        let got = Sink<IMUSample>()
        let accel = ScriptedAccelerometer(queue: queue, log: nil) { s in got.closure(s) }
        queue.async { accel.apply(x: 0, y: 0, z: -1, hold: nil) }
        queue.asyncAfter(deadline: .now() + 0.2) { accel.apply(x: 0.4, y: 0, z: -1, hold: 0.1) }
        Thread.sleep(forTimeInterval: 0.6)
        accel.stop()
        let all = got.all
        #expect((40...65).contains(all.count), "\(all.count) samples in 0.6 s")
        let pushed = all.filter { $0.x == 0.4 }
        #expect((6...14).contains(pushed.count), "\(pushed.count) held samples")
        #expect(all.last?.x == 0 && all.last?.z == -1)
        #expect(Set(all.map(\.seq)).count == all.count)
    }
}
