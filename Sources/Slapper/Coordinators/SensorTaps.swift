// SensorTaps.swift — the phase C consumers of the continuous sensor streams (docs/ARCHITECTURE.md §3, §13): the
// accelerometer and hinge readings never go through the EventHub; each source hands them to these lock-protected
// taps on its own queue, and only decisions (a tamper reason, ≤ 60 Hz Motion Cues samples) reach the main actor.
//   TamperPipeline        Anti-Theft's TamperDetector, fed by the accelerometer queue (samples) and the las queue
//                         (hinge readings); a value type that needs one serial feeder, so both go through its lock.
//   MotionSampleTap       Motion Cues' share of the accelerometer: averaged into 1/60 s buckets, batched to main.
//   LidAngleMailbox       the latest hinge reading for Lid Effects (main reads it at its render rate).
//   ScriptedAccelerometer SLAPPER_DEBUG_EVENTS accel=…: a synthetic 100 Hz stream on the pipeline queue, so the
//                         slap detector, the tamper detector and Motion Cues see it exactly like sensor samples.
// No raw sample is ever logged.
import Foundation
import os
import SlapCore

/// Anti-Theft's motion / hinge detector between arming and disarming.
final class TamperPipeline: Sendable {
    /// While the siren sounds, motion needs this many times the linear threshold: the speakers shake the chassis,
    /// and a siren that re-triggers itself would never time out (maxAlarmSeconds runs from the last trigger).
    /// Tilt and hinge thresholds stay as they are.
    static let sirenLinearFactor = 3.0

    private struct State {
        var base: TamperConfig
        var detector: TamperDetector
        var monitoring = false
        var siren = false
        var samples = 0
        var lidReadings = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    /// Called on the feeding queue (outside the lock) with the reason and the sample time.
    private let onTamper: @Sendable (TamperReason, Double) -> Void

    init(config: TamperConfig, onTamper: @escaping @Sendable (TamperReason, Double) -> Void) {
        state = OSAllocatedUnfairLock(initialState: State(base: config, detector: TamperDetector(config: config)))
        self.onTamper = onTamper
    }

    /// The effective detector config: the siren raises the linear threshold.
    static func effective(_ base: TamperConfig, siren: Bool) -> TamperConfig {
        var c = base
        if siren { c.linearG = base.linearG * sirenLinearFactor }
        return c
    }

    /// Sensitivity / lid switch changed (keeps the running session's baselines).
    func setConfig(_ config: TamperConfig) {
        state.withLock { s in
            s.base = config
            s.detector.config = Self.effective(config, siren: s.siren)
        }
    }

    /// monitorTamper(true): a fresh session whose settle window starts at `t`; false: stop (counts are kept for
    /// the log until the next session).
    func setMonitoring(_ on: Bool, at t: Double) {
        state.withLock { s in
            if on {
                s.detector = TamperDetector(config: Self.effective(s.base, siren: s.siren))
                s.detector.rebaseline(at: t)
                s.samples = 0
                s.lidReadings = 0
            }
            s.monitoring = on
        }
    }

    func setSirenActive(_ on: Bool) {
        state.withLock { s in
            guard s.siren != on else { return }
            s.siren = on
            s.detector.config = Self.effective(s.base, siren: on)
        }
    }

    var isMonitoring: Bool { state.withLock { $0.monitoring } }

    /// Samples and hinge readings seen in the current (or last) session.
    var counts: (samples: Int, lidReadings: Int) { state.withLock { ($0.samples, $0.lidReadings) } }

    var currentConfig: TamperConfig { state.withLock { $0.detector.config } }

    /// Accelerometer queue.
    func ingest(_ sample: IMUSample) {
        let reason: TamperReason? = state.withLock { s in
            guard s.monitoring else { return nil }
            s.samples += 1
            return s.detector.ingest(sample)
        }
        if let reason { onTamper(reason, sample.t) }
    }

    /// las queue.
    func ingestLid(_ reading: LidReading) {
        let reason: TamperReason? = state.withLock { s in
            guard s.monitoring else { return nil }
            s.lidReadings += 1
            return s.detector.ingestLid(reading)
        }
        if let reason { onTamper(reason, reading.t) }
    }
}

/// Motion Cues' accelerometer share: 1/60 s bucket means (the model follows with τ = 100 ms, so nothing it uses is
/// lost), handed to the main actor in batches with at most one main hop pending.
final class MotionSampleTap: Sendable {
    static let bucketSeconds = 1.0 / 60
    /// A batch never holds more than this many buckets (main stalled: the oldest are dropped).
    static let maxPending = 120

    private struct State {
        var active = false
        var start: Double?
        var last: Double = 0
        var sum = (x: 0.0, y: 0.0, z: 0.0)
        var count = 0
        var pending: [IMUSample] = []
        var drainScheduled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Runs on the main queue with the samples gathered since the last batch.
    private let onBatch: @Sendable ([IMUSample]) -> Void

    init(onBatch: @escaping @Sendable ([IMUSample]) -> Void) {
        self.onBatch = onBatch
    }

    func setActive(_ on: Bool) {
        state.withLock { s in
            s.active = on
            if !on { s = State() }
        }
    }

    var isActive: Bool { state.withLock { $0.active } }

    /// Accelerometer queue.
    func ingest(_ sample: IMUSample) {
        guard sample.x.isFinite, sample.y.isFinite, sample.z.isFinite, sample.t.isFinite else { return }
        let schedule: Bool = state.withLock { s in
            guard s.active else { return false }
            if let start = s.start, sample.t >= start, sample.t - start < Self.bucketSeconds {
                s.sum.x += sample.x; s.sum.y += sample.y; s.sum.z += sample.z
                s.count += 1
                s.last = sample.t
            } else {
                Self.flush(&s)
                // Buckets stay on a 1/60 s grid (exactly 60 Hz out); a gap or a clock step re-anchors the grid.
                if let start = s.start, sample.t >= start, sample.t - start < 1 {
                    s.start = start + Self.bucketSeconds * ((sample.t - start) / Self.bucketSeconds).rounded(.down)
                } else {
                    s.start = sample.t
                }
                s.last = sample.t
                s.sum = (sample.x, sample.y, sample.z)
                s.count = 1
            }
            guard !s.pending.isEmpty, !s.drainScheduled else { return false }
            s.drainScheduled = true
            return true
        }
        if schedule {
            DispatchQueue.main.async { [self] in onBatch(take()) }
        }
    }

    private static func flush(_ s: inout State) {
        guard s.count > 0 else { return }
        let n = Double(s.count)
        s.pending.append(IMUSample(t: s.last, x: s.sum.x / n, y: s.sum.y / n, z: s.sum.z / n))
        if s.pending.count > maxPending { s.pending.removeFirst(s.pending.count - maxPending) }
        s.count = 0
    }

    private func take() -> [IMUSample] {
        state.withLock { s in
            let batch = s.pending
            s.pending.removeAll(keepingCapacity: true)
            s.drainScheduled = false
            return batch
        }
    }
}

/// The latest hinge reading (las queue writes, main reads).
final class LidAngleMailbox: Sendable {
    private let state = OSAllocatedUnfairLock<LidReading?>(initialState: nil)

    func update(_ reading: LidReading) {
        guard reading.angle.isFinite, reading.t.isFinite else { return }
        state.withLock { $0 = reading }
    }

    var latest: LidReading? { state.withLock { $0 } }

    func clear() { state.withLock { $0 = nil } }
}

/// SLAPPER_DEBUG_EVENTS accel=x:y:z[:seconds]: a synthetic accelerometer at 100 Hz on `queue` (the pipeline queue),
/// started by the first item. Only used with SLAPPER_NO_SENSORS (no real samples to mix with).
final class ScriptedAccelerometer: @unchecked Sendable {
    static let rateHz = 100.0
    /// Resting reading until the first item without a hold: flat on a desk.
    static let flat = (x: 0.0, y: 0.0, z: -1.0)

    let queue: DispatchQueue
    private let clock: @Sendable () -> Double
    private let sink: (IMUSample) -> Void
    private let log: LineLogger?

    // Queue-confined.
    private var rest = ScriptedAccelerometer.flat
    private var held: (x: Double, y: Double, z: Double, until: Double)?
    private var timer: DispatchSourceTimer?
    private var seq: UInt16 = 0
    private var produced = 0

    init(queue: DispatchQueue, log: LineLogger?, clock: @escaping @Sendable () -> Double = { MonotonicClock.now() },
         sink: @escaping (IMUSample) -> Void) {
        self.queue = queue
        self.log = log
        self.clock = clock
        self.sink = sink
    }

    /// From the debug timer (already on `queue`).
    func apply(x: Double, y: Double, z: Double, hold: Double?) {
        let now = clock()
        if let hold {
            held = (x, y, z, now + hold)
        } else {
            rest = (x, y, z)
            held = nil
        }
        if timer == nil {
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.setEventHandler { [weak self] in self?.tick() }
            t.schedule(deadline: .now(), repeating: 1 / Self.rateHz, leeway: .milliseconds(1))
            t.resume()
            timer = t
            log?.log("accel: scripted accelerometer stream started (\(Int(Self.rateHz)) Hz, same path as sensor samples)")
        }
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let now = clock()
        var v = rest
        if let h = held {
            if now < h.until { v = (h.x, h.y, h.z) } else { held = nil }
        }
        seq &+= 1
        produced += 1
        sink(IMUSample(t: now, x: v.x, y: v.y, z: v.z, seq: seq))
    }
}
