// SecurityFixtures.swift — helpers for the Anti-Theft tests: machine phases at known times, a timer-driven
// script runner (the controller's tick at nextDeadline), synthetic accelerometer motions on top of M1's Synth
// (read-only helper), and 10 Hz lid readings with the measured ±0.05° noise. Names carry a `sec` prefix so
// they never collide with other packages' test helpers in this target.
import Foundation
import Testing
@testable import SlapCore

// MARK: - Machine

/// Actions without the log lines (the decisions the controller performs).
func secEffects(_ actions: [AntiTheftAction]) -> [AntiTheftAction] {
    actions.filter { if case .log = $0 { false } else { true } }
}

func secLogs(_ actions: [AntiTheftAction]) -> [String] {
    actions.compactMap { if case .log(let s) = $0 { s } else { nil } }
}

/// Default settings with every optional change switched on (wallpaper, keep-awake, volume, selfies), so each
/// conditional action shows up. Trigger sources keep their defaults (lid on, charger and USB off).
func secFullConfig(_ edit: (inout AntiTheftConfig) -> Void = { _ in }) -> AntiTheftConfig {
    var s = AntiTheftSettings()
    s.enabled = true
    s.swapWallpaper = true
    s.selfieEnabled = true
    s.overrideSystemVolume = true
    s.keepAwakeLidClosed = true
    var c = AntiTheftConfig(settings: s)
    edit(&c)
    return c
}

/// Known timeline of `secMachine(in:)`: locked at 100, armed at 110 (settled from 112), alarm at 120.
enum SecTimeline {
    static let lock = 100.0
    static let armed = 110.0
    static let alarm = 120.0
    /// Probe time per phase: before the arming deadline, after the settle window, 5 s into the alarm.
    static func probe(_ phase: AntiTheftPhase) -> Double {
        switch phase {
        case .disabled, .idle: 100
        case .arming: 105
        case .armed, .alarming: 125
        }
    }
}

/// A machine driven to `phase` along SecTimeline.
func secMachine(in phase: AntiTheftPhase, config: AntiTheftConfig = secFullConfig()) -> AntiTheftMachine {
    var m = AntiTheftMachine(config: config, enabled: phase != .disabled)
    if phase == .disabled || phase == .idle { return m }
    _ = m.handle(.screenLocked, at: SecTimeline.lock)
    if phase == .arming { return m }
    _ = m.handle(.tick, at: SecTimeline.armed)
    if phase == .armed { return m }
    _ = m.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 0)), at: SecTimeline.alarm)
    return m
}

/// One step of a script run: what was sent at which time, what came back and the phase after it.
struct SecStep {
    var t: Double
    var input: AntiTheftInput
    var actions: [AntiTheftAction]
    var phase: AntiTheftPhase
    var level: Int
}

/// Runs scripted inputs the way AntiTheftController would: before each input (and up to `until`) it sends the
/// `.tick` the timer would have fired at `nextDeadline`.
func secRun(_ machine: inout AntiTheftMachine, _ script: [(Double, AntiTheftInput)], until end: Double? = nil) -> [SecStep] {
    var steps: [SecStep] = []
    func ticks(upTo t: Double) {
        var guardCount = 0
        while let due = machine.nextDeadline, due <= t, guardCount < 100 {
            let a = machine.handle(.tick, at: due)
            steps.append(SecStep(t: due, input: .tick, actions: a, phase: machine.phase, level: machine.level))
            guardCount += 1
        }
    }
    for (t, input) in script {
        ticks(upTo: t)
        let a = machine.handle(input, at: t)
        steps.append(SecStep(t: t, input: input, actions: a, phase: machine.phase, level: machine.level))
    }
    if let end { ticks(upTo: end) }
    return steps
}

// MARK: - Accelerometer traces

/// Horizontal push: a full sine of acceleration then deceleration (the Mac slides ≈1.4 cm at 0.1 g, 0.3 s).
struct SecPush {
    var t0: Double
    var amplitude: Double
    var duration: Double = 0.3
    var direction = SIMD3<Double>(0.6, 0.8, 0)

    func value(at t: Double) -> SIMD3<Double> {
        let d = t - t0
        guard d >= 0, d <= duration else { return SIMD3(0, 0, 0) }
        return direction * (amplitude * sin(2 * .pi * d / duration))
    }
}

/// Shaking: a 3 Hz back-and-forth of `amplitude` g between t0 and t1 (someone handling the Mac).
struct SecShake {
    var t0: Double
    var t1: Double
    var amplitude: Double
    var frequency = 3.0

    func value(at t: Double) -> SIMD3<Double> {
        guard t >= t0, t <= t1 else { return SIMD3(0, 0, 0) }
        let s = amplitude * sin(2 * .pi * frequency * (t - t0))
        return SIMD3(s, 0.5 * s, 0.2 * s)
    }
}

/// Seeded accelerometer trace at `rate` Hz (gravity + extra + 1 mg noise by default), starting at `start`.
func secTrace(duration: Double, rate: Double = 100, noise: Double = 0.001, seed: UInt64 = 7, start: Double = 1000,
              gravity: @escaping (Double) -> SIMD3<Double> = { _ in restGravity },
              extra: @escaping (Double) -> SIMD3<Double> = { _ in SIMD3(0, 0, 0) }) -> [IMUSample] {
    var s = Synth(seed: seed)
    s.rate = rate
    s.noise = noise
    s.start = start
    return s.trace(duration: duration, gravity: gravity, extra: extra)
}

/// Feeds samples, returns every reason with the sample time that produced it.
func secDetect(_ detector: inout TamperDetector, _ samples: [IMUSample]) -> [(t: Double, reason: TamperReason)] {
    var out: [(t: Double, reason: TamperReason)] = []
    for s in samples {
        if let r = detector.ingest(s) { out.append((s.t, r)) }
    }
    return out
}

/// Fresh detector rebaselined at the trace start.
func secDetector(sensitivity: Double, at t0: Double = 1000) -> TamperDetector {
    var d = TamperDetector(config: TamperConfig(sensitivity: sensitivity))
    d.rebaseline(at: t0)
    return d
}

extension TamperReason {
    var secLinearG: Double? { if case .motion(let g, _) = self { g } else { nil } }
    var secTilt: Double? { if case .motion(_, let tilt) = self { tilt } else { nil } }
    var secLidDegrees: Double? { if case .lidMoved(let d) = self { d } else { nil } }
}

// MARK: - Lid readings

/// Las readings at `hz` along `angle(t)` (t relative to `start`), with uniform ±0.05° noise and 0.01° steps.
func secLidReadings(from t0: Double, to t1: Double, hz: Double = 10, start: Double = 1000, seed: UInt64 = 3,
                    angle: (Double) -> Double) -> [LidReading] {
    var rng = SplitMix64(seed: seed)
    var out: [LidReading] = []
    let n = Int(((t1 - t0) * hz).rounded())
    for k in 0...n {
        let rel = t0 + Double(k) / hz
        let u = Double(rng.next() >> 11) * 0x1.0p-53
        let a = ((angle(rel) + (u - 0.5) * 0.1) * 100).rounded() / 100
        out.append(LidReading(t: start + rel, angle: a, velocity: 0))
    }
    return out
}

/// Piecewise-linear keyframes (relative seconds, degrees) as a closure.
func secKeys(_ keys: [(Double, Double)]) -> (Double) -> Double {
    { t in
        guard let first = keys.first, let last = keys.last else { return 0 }
        if t <= first.0 { return first.1 }
        if t >= last.0 { return last.1 }
        for i in 1..<keys.count where t <= keys[i].0 {
            let a = keys[i - 1], b = keys[i]
            return a.1 + (b.1 - a.1) * (t - a.0) / (b.0 - a.0)
        }
        return last.1
    }
}
