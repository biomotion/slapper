// MotionCueModelTests.swift — Vehicle Motion Cues physics: settling and Recenter, the τ = 100 ms follower,
// direction mapping (accelerate → down, brake → up, turn → sideways), reverse switches, sensitivity multipliers,
// band layout and edge fades, determinism for a seed. Synthetic readings use Apple's sign convention
// (reading = gravity − acceleration, a resting flat Mac reads (0, 0, −1) g).
import Foundation
import Testing
@testable import SlapCore

private typealias V3 = SIMD3<Double>
private let flat = V3(0, 0, -1)

/// Feeds `reading(t)` at `hz` for `seconds`, stepping the display at 60 Hz in between; returns the last frame.
@discardableResult
private func run(_ m: inout MotionCueModel, from t0: inout Double, seconds: Double, hz: Double = 100,
                 reading: (Double) -> V3) -> MotionCueFrame? {
    let n = Int((seconds * hz).rounded())
    var last: MotionCueFrame?
    var sinceStep = 0.0
    for i in 0..<n {
        let t = t0 + Double(i) / hz
        let r = reading(t)
        m.ingest(IMUSample(t: t, x: r.x, y: r.y, z: r.z))
        sinceStep += 1 / hz
        if sinceStep >= 1.0 / 60 - 1e-9 {
            last = m.step(dt: sinceStep)
            sinceStep = 0
        }
    }
    t0 += Double(n) / hz
    return last
}

private func run(_ m: inout MotionCueModel, from t0: inout Double, seconds: Double, hz: Double = 100,
                 constant r: V3) {
    run(&m, from: &t0, seconds: seconds, hz: hz) { _ in r }
}

/// A model that has settled flat on a desk (1.2 s of a resting reading).
private func settled(_ settings: MotionCuesSettings = MotionCuesSettings(), seed: UInt64 = 7, hz: Double = 100,
                     t0: inout Double) -> MotionCueModel {
    var m = MotionCueModel(settings: settings, seed: seed)
    run(&m, from: &t0, seconds: 1.2, hz: hz, constant: flat)
    return m
}

/// Reading for a horizontal vehicle acceleration on a flat Mac: lateral (+ = right), forward (+ = towards hinge).
private func vehicle(lateral: Double = 0, forward: Double = 0) -> V3 {
    flat - V3(lateral, forward, 0)
}

/// Wrapped displacement in (−0.5, 0.5].
private func delta(_ a: Double, _ b: Double) -> Double {
    var d = b - a
    while d > 0.5 { d -= 1 }
    while d <= -0.5 { d += 1 }
    return d
}

private func positions(_ f: MotionCueFrame) -> [(MotionCueSide, Double, Double)] { f.dots.map { ($0.side, $0.x, $0.y) } }

private func samePositions(_ a: MotionCueFrame, _ b: MotionCueFrame) -> Bool {
    a.dots.count == b.dots.count && zip(a.dots, b.dots).allSatisfy { $0.x == $1.x && $0.y == $1.y && $0.side == $1.side }
}

private func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }

@Suite("MotionCueModel: settling and Recenter")
struct MotionCueSettlingTests {
    @Test("unsettled until one steady second; then still at rest")
    func settlesAfterOneSecond() {
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 3)
        #expect(!m.isSettled && !m.isActive)
        var t = 0.0
        run(&m, from: &t, seconds: 0.8, constant: flat)
        #expect(!m.isSettled)
        run(&m, from: &t, seconds: 0.3, constant: flat)
        #expect(m.isSettled)
        let a = m.step(dt: 1.0 / 60)
        run(&m, from: &t, seconds: 2, constant: flat)
        let b = m.step(dt: 1.0 / 60)
        #expect(samePositions(a, b))
        #expect(b.speed == 0 && !m.isActive)
    }

    @Test("dots never move while settling, whatever the readings")
    func holdsWhileSettling() {
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 3)
        let first = m.step(dt: 0)
        var t = 0.0
        let f = run(&m, from: &t, seconds: 0.9) { t in V3(0.3 * sin(t * 9), 0.2, -1) }
        #expect(!m.isSettled)
        #expect(samePositions(first, f!))
        #expect(f!.speed == 0)
    }

    @Test("a bumpy start still settles after at most 3 s")
    func settlesWhenNeverSteady() {
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 3)
        var t = 0.0
        run(&m, from: &t, seconds: 2.5) { t in V3(0.08 * sin(t * 40), 0.08 * cos(t * 33), -1) }
        #expect(!m.isSettled)
        run(&m, from: &t, seconds: 0.7) { t in V3(0.08 * sin(t * 40), 0.08 * cos(t * 33), -1) }
        #expect(m.isSettled)
        // The noisy baseline averages to about the true gravity.
        #expect(MotionCueModel.length(m.baseline! - flat) < 0.02)
    }

    @Test("Recenter after a re-tilt: still again, immediately when the last second was steady")
    func recenterStops() {
        var t = 0.0
        var m = settled(t0: &t)
        let tilt = 10.0 * .pi / 180
        let tilted = V3(0, sin(tilt), -cos(tilt))
        run(&m, from: &t, seconds: 1.2, constant: tilted)
        #expect(m.isSettled)                                        // 10° is not a re-orientation
        let moving = m.step(dt: 1.0 / 60)
        #expect(moving.speed > 0.1)                                 // the old baseline reads the tilt as braking
        m.recenter()
        #expect(m.isSettled)                                        // the last second was steady
        let a = m.step(dt: 1.0 / 60)
        #expect(a.speed == 0)
        run(&m, from: &t, seconds: 2, constant: tilted)
        let b = m.step(dt: 1.0 / 60)
        #expect(samePositions(a, b) && b.speed == 0 && !m.isActive)
    }

    @Test("Recenter while moving waits for the next steady second")
    func recenterWhileMoving() {
        var t = 0.0
        var m = settled(t0: &t)
        run(&m, from: &t, seconds: 1) { t in V3(0.15 * sin(t * 20), 0, -1) }
        m.recenter()
        #expect(!m.isSettled && !m.isActive)
        #expect(m.step(dt: 1.0 / 60).speed == 0)
        run(&m, from: &t, seconds: 0.5, constant: flat)
        #expect(!m.isSettled)
        run(&m, from: &t, seconds: 0.6, constant: flat)
        #expect(m.isSettled)
        #expect(MotionCueModel.length(m.baseline! - flat) < 1e-9)
    }

    @Test("Recenter before any sample just waits for the first steady second")
    func recenterWithoutData() {
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 1)
        m.recenter()
        #expect(!m.isSettled)
        var t = 5.0
        run(&m, from: &t, seconds: 1.1, constant: flat)
        #expect(m.isSettled)
    }

    @Test("a sustained 45° re-tilt with unchanged |g| re-settles on its own; a 0.6 g acceleration does not")
    func reorientation() {
        var t = 0.0
        var m = settled(t0: &t)
        let tilt = 45.0 * .pi / 180
        let tilted = V3(sin(tilt), 0, -cos(tilt))
        run(&m, from: &t, seconds: 0.5, constant: tilted)
        #expect(m.step(dt: 1.0 / 60).speed > 1)                    // streams until the re-settle …
        run(&m, from: &t, seconds: 3.5, constant: tilted)
        #expect(m.isSettled)                                        // … which took the steady last second
        #expect(MotionCueModel.length(m.baseline! - tilted) < 0.01)
        let a = m.step(dt: 1.0 / 60)
        run(&m, from: &t, seconds: 1, constant: tilted)
        #expect(samePositions(a, m.step(dt: 1.0 / 60)))

        var n = settled(t0: &t)
        for _ in 0..<30 {
            run(&n, from: &t, seconds: 0.1, constant: vehicle(forward: 0.6))   // |reading| ≈ 1.17 g
            #expect(n.isSettled)
        }
        #expect(n.step(dt: 1.0 / 60).speed > 0.5)
    }

    @Test("slow baseline follower: a constant 0.05 g offset (road grade) fades out within a minute")
    func slowAdaptation() {
        var t = 0.0
        var m = settled(t0: &t)
        let grade = vehicle(forward: 0.05)
        run(&m, from: &t, seconds: 1, constant: grade)
        #expect(m.step(dt: 1.0 / 60).speed > 0.05)
        run(&m, from: &t, seconds: 60, hz: 50, constant: grade)
        #expect(m.step(dt: 1.0 / 60).speed == 0)
    }
}

@Suite("MotionCueModel: motion")
struct MotionCueMotionTests {
    @Test("accelerate → dots flow down, brake → up, heading follows")
    func longitudinal() {
        var t = 0.0
        var m = settled(t0: &t)
        let before = m.step(dt: 0)
        run(&m, from: &t, seconds: 0.5, constant: vehicle(forward: 0.2))
        let accel = m.step(dt: 0)
        for (b, a) in zip(before.dots, accel.dots) {
            #expect(delta(b.y, a.y) > 0.05)                         // down
            #expect(abs(delta(b.x, a.x)) < 1e-9)                    // no sideways drift
        }
        #expect(m.velocityY > 0 && near(m.velocityX, 0, 1e-12))
        #expect(near(accel.heading, .pi / 2, 1e-9))

        var n = settled(t0: &t)
        let b0 = n.step(dt: 0)
        run(&n, from: &t, seconds: 0.5, constant: vehicle(forward: -0.2))
        let brake = n.step(dt: 0)
        for (b, a) in zip(b0.dots, brake.dots) { #expect(delta(b.y, a.y) < -0.05) }   // up
        #expect(near(brake.heading, -.pi / 2, 1e-9))
    }

    @Test("turning left → dots flow right: left band x grows, right band x shrinks; heading 0")
    func lateral() {
        var t = 0.0
        var m = settled(t0: &t)
        let before = m.step(dt: 0)
        // Centripetal acceleration of a left turn points left (lateral −).
        run(&m, from: &t, seconds: 0.5, constant: vehicle(lateral: -0.05))
        let after = m.step(dt: 0)
        for (b, a) in zip(before.dots, after.dots) {
            if b.side == .left { #expect(delta(b.x, a.x) > 0.05) } else { #expect(delta(b.x, a.x) < -0.05) }
            #expect(abs(delta(b.y, a.y)) < 1e-9)
        }
        #expect(near(after.heading, 0, 1e-9))
        #expect(m.velocityX > 0)
    }

    @Test("reverse switches invert either axis")
    func reverse() {
        var settings = MotionCuesSettings()
        let plain = MotionCueModel.velocity(lateral: -0.2, forward: 0.2, settings: settings)
        #expect(plain.x > 0 && plain.y > 0)
        settings.reverseHorizontal = true
        let h = MotionCueModel.velocity(lateral: -0.2, forward: 0.2, settings: settings)
        #expect(near(h.x, -plain.x, 1e-12) && near(h.y, plain.y, 1e-12))
        settings.reverseHorizontal = false
        settings.reverseVertical = true
        let v = MotionCueModel.velocity(lateral: -0.2, forward: 0.2, settings: settings)
        #expect(near(v.x, plain.x, 1e-12) && near(v.y, -plain.y, 1e-12))

        // Through the model as well.
        var t = 0.0
        var rev = MotionCuesSettings()
        rev.reverseVertical = true
        var m = settled(rev, t0: &t)
        let before = m.step(dt: 0)
        run(&m, from: &t, seconds: 0.5, constant: vehicle(forward: 0.2))
        for (b, a) in zip(before.dots, m.step(dt: 0).dots) { #expect(delta(b.y, a.y) < -0.05) }
    }

    @Test("sensitivity multipliers 1.0 / 1.7 / 3.0 scale the speed")
    func multipliers() {
        var s = MotionCuesSettings()
        var speeds: [Double] = []
        for level in MotionCueSensitivity.allCases {
            s.sensitivity = level
            let v = MotionCueModel.velocity(lateral: 0, forward: 0.1, settings: s)
            speeds.append(v.y)
        }
        #expect(near(speeds[1] / speeds[0], 1.7, 1e-12))
        #expect(near(speeds[2] / speeds[0], 3.0, 1e-12))
        #expect(near(speeds[0], (0.1 - MotionCueModel.deadband) * MotionCueModel.gain, 1e-12))

        // The model's speed follows the same ratios.
        var measured: [Double] = []
        for level in MotionCueSensitivity.allCases {
            var t = 0.0
            s.sensitivity = level
            var m = settled(s, t0: &t)
            run(&m, from: &t, seconds: 1.5, constant: vehicle(forward: 0.1))
            measured.append(m.step(dt: 0).speed)
        }
        #expect(near(measured[1] / measured[0], 1.7, 1e-6))
        #expect(near(measured[2] / measured[0], 3.0, 1e-6))
    }

    @Test("τ = 100 ms follower, independent of the sample rate")
    func follower() {
        var at100ms: [Double] = []
        for hz in [100.0, 800.0] {
            var t = 0.0
            var m = settled(hz: hz, t0: &t)
            run(&m, from: &t, seconds: 0.1, hz: hz, constant: vehicle(forward: 0.3))
            // 63 % after one τ (the 20 s baseline follower takes < 0.3 % of the step meanwhile).
            #expect(near(m.filteredForward, 0.3 * (1 - exp(-1)), 0.004), "hz=\(hz) got \(m.filteredForward)")
            at100ms.append(m.filteredForward)
            run(&m, from: &t, seconds: 0.4, hz: hz, constant: vehicle(forward: 0.3))
            #expect(near(m.filteredForward, 0.3 * (1 - exp(-5)), 0.012))
            #expect(near(m.filteredLateral, 0, 1e-12))
        }
        #expect(near(at100ms[0], at100ms[1], 0.001))
    }

    @Test("deadband: 0.01 g does not move the dots, 0.03 g does; speed is capped")
    func deadbandAndCap() {
        var t = 0.0
        var m = settled(t0: &t)
        let a = m.step(dt: 0)
        run(&m, from: &t, seconds: 1, constant: vehicle(forward: 0.01))
        #expect(samePositions(a, m.step(dt: 0)) && !m.isActive)
        run(&m, from: &t, seconds: 1, constant: vehicle(forward: 0.03))
        #expect(m.step(dt: 1.0 / 60).speed > 0 && m.isActive)

        var s = MotionCuesSettings()
        s.sensitivity = .responsive
        let v = MotionCueModel.velocity(lateral: 1.2, forward: -1.5, settings: s)
        #expect(near(hypot(v.x, v.y), MotionCueModel.maxSpeed, 1e-12))
        let bad = MotionCueModel.velocity(lateral: .nan, forward: 1, settings: s)
        #expect(bad.x == 0 && bad.y == 0)
    }

    @Test("vertical bumps alone do not move the dots")
    func verticalBumps() {
        var t = 0.0
        var m = settled(t0: &t)
        let a = m.step(dt: 0)
        run(&m, from: &t, seconds: 2) { t in V3(0, 0, -1 + 0.3 * sin(t * 30)) }
        #expect(samePositions(a, m.step(dt: 1.0 / 60)))
        #expect(m.isSettled)
    }

    @Test("a tilted Mac (20° on a lap) still maps forward acceleration to forward")
    func tiltedMac() {
        let th = 20.0 * .pi / 180
        // Device axes in the world: x right, y forward tilted up by θ, z its normal.
        let yd = V3(0, cos(th), sin(th)), zd = V3(0, -sin(th), cos(th))
        func reading(_ a: Double) -> V3 {
            let w = V3(0, -a, -1)                                   // gravity − acceleration (world)
            return V3(w.x, MotionCueModel.dot(w, yd), MotionCueModel.dot(w, zd))
        }
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 2)
        var t = 0.0
        run(&m, from: &t, seconds: 1.2, constant: reading(0))
        #expect(m.isSettled)
        run(&m, from: &t, seconds: 1, constant: reading(0.2))
        #expect(m.filteredForward > 0.17 && m.filteredForward <= 0.2)
        #expect(near(m.filteredLateral, 0, 1e-9))
        #expect(m.step(dt: 0).heading > 1.5)                        // down
        // Same as the same acceleration on a flat Mac.
        var t2 = 0.0
        var f = settled(t0: &t2)
        run(&f, from: &t2, seconds: 1, constant: vehicle(forward: 0.2))
        #expect(near(m.filteredForward, f.filteredForward, 1e-3))
    }

    @Test("isActive turns on with the sample that asks for motion, off once the input goes stale")
    func activeAndStale() {
        var t = 0.0
        var m = settled(t0: &t)
        #expect(!m.isActive)
        for i in 0..<5 {
            let r = vehicle(forward: 0.3)
            m.ingest(IMUSample(t: t + Double(i) * 0.01, x: r.x, y: r.y, z: r.z))
        }
        t += 0.05
        #expect(m.isActive)                                         // before any step
        run(&m, from: &t, seconds: 0.5, constant: vehicle(forward: 0.3))
        #expect(m.step(dt: 1.0 / 60).speed > 0.3)
        // Samples stop: the follower runs out after staleAfter.
        var last = m.step(dt: 1.0 / 60)
        for _ in 0..<90 { last = m.step(dt: 1.0 / 60) }
        #expect(last.speed == 0 && !m.isActive)
        let heading = last.heading
        #expect(near(heading, .pi / 2, 1e-9))                       // keeps the last direction at rest
    }
}

@Suite("MotionCueModel: dots, bands, determinism")
struct MotionCueLayoutTests {
    @Test("2 × dotsPerSide dots, half per side, inside the bands, opacity ≤ visibility")
    func dots() {
        for n in [2, 8, 16] {
            var s = MotionCuesSettings()
            s.dotsPerSide = n
            s.visibility = 0.6
            var m = MotionCueModel(settings: s, seed: 11)
            let f = m.step(dt: 1.0 / 60)
            #expect(f.dots.count == 2 * n)
            #expect(f.dots.filter { $0.side == .left }.count == n)
            #expect(f.dots.filter { $0.side == .right }.count == n)
            for d in f.dots {
                #expect(d.x >= 0 && d.x < 1 && d.y >= 0 && d.y < 1)
                #expect(d.opacity >= 0 && d.opacity <= 0.6 + 1e-12)
                #expect(near(d.opacity, 0.6 * MotionCueModel.edgeFade(x: d.x, y: d.y), 1e-12))
            }
            // Rows are spread over the height: one dot per 1/n slice (with jitter ≤ 0.35 of a slice).
            let ys = f.dots.filter { $0.side == .left }.map(\.y)
            for (i, y) in ys.enumerated() {
                #expect(abs(y - (Double(i) + 0.5) / Double(n)) <= 0.35 / Double(n) + 1e-12)
            }
        }
    }

    @Test("dot count follows settings (clamped 2...16); visibility applies on the next frame")
    func settingsChanges() {
        var m = MotionCueModel(settings: MotionCuesSettings(), seed: 5)
        #expect(m.step(dt: 0).dots.count == 16)
        m.settings.dotsPerSide = 12
        #expect(m.step(dt: 0).dots.count == 24)
        m.settings.dotsPerSide = 1
        #expect(m.step(dt: 0).dots.count == 4)
        m.settings.dotsPerSide = 40
        #expect(m.step(dt: 0).dots.count == 32)
        m.settings.visibility = 0
        #expect(m.step(dt: 0).dots.allSatisfy { $0.opacity == 0 })
        m.settings.visibility = .nan
        #expect(m.step(dt: 0).dots.contains { $0.opacity > 0.5 })   // default visibility 0.8
    }

    @Test("band layout: 1.2 %…15 % at spread 0.5, scaled ×0.5…×1.5, usable height 3.5 %…96.5 %")
    func bands() {
        let d = MotionCueBandLayout.forSpread(0.5)
        #expect(near(d.edge, 0.012, 1e-12) && near(d.inner, 0.15, 1e-12))
        #expect(near(d.top, 0.035, 1e-12) && near(d.bottom, 0.965, 1e-12))
        #expect(near(MotionCueBandLayout.forSpread(0).inner, 0.081, 1e-12))
        #expect(near(MotionCueBandLayout.forSpread(1).inner, 0.219, 1e-12))
        #expect(MotionCueBandLayout.forSpread(-3) == MotionCueBandLayout.forSpread(0))
        #expect(MotionCueBandLayout.forSpread(.nan) == d)
        var last = 0.0
        for s in stride(from: 0.0, through: 1.0, by: 0.05) {
            let w = MotionCueBandLayout.forSpread(s).width
            #expect(w > last)
            last = w
        }
    }

    @Test("edge fade: 1 in the middle, 0 at every band edge, symmetric")
    func fades() {
        #expect(MotionCueModel.edgeFade(x: 0.5, y: 0.5) == 1)
        #expect(MotionCueModel.edgeFade(x: 0, y: 0.5) == 0)
        #expect(MotionCueModel.edgeFade(x: 1, y: 0.5) == 0)
        #expect(MotionCueModel.edgeFade(x: 0.5, y: 0) == 0)
        #expect(MotionCueModel.edgeFade(x: 0.5, y: 1) == 0)
        let mid = MotionCueModel.edgeFade(x: 0.09, y: 0.5)
        #expect(mid > 0 && mid < 1)
        #expect(near(mid, MotionCueModel.edgeFade(x: 0.91, y: 0.5), 1e-12))
        #expect(near(MotionCueModel.edgeFade(x: 0.5, y: 0.03), MotionCueModel.edgeFade(x: 0.5, y: 0.97), 1e-12))
        #expect(MotionCueModel.edgeFade(x: .nan, y: 0.5) == 0)
    }

    @Test("same seed and samples → identical frames; another seed → another layout")
    func determinism() {
        func trace(seed: UInt64) -> [MotionCueFrame] {
            var m = MotionCueModel(settings: MotionCuesSettings(), seed: seed)
            var frames: [MotionCueFrame] = []
            for i in 0..<400 {
                let t = Double(i) / 100
                let a = t > 1.5 ? 0.2 * sin(t * 2) : 0
                let r = vehicle(lateral: a * 0.5, forward: a)
                m.ingest(IMUSample(t: t, x: r.x, y: r.y, z: r.z))
                if i % 2 == 0 { frames.append(m.step(dt: 0.02)) }
            }
            return frames
        }
        let a = trace(seed: 42), b = trace(seed: 42), c = trace(seed: 43)
        #expect(a == b)
        #expect(positions(a[0]).map(\.1) != positions(c[0]).map(\.1))
        #expect(a.last!.dots != a.first!.dots)                      // it did move
    }

    @Test("bad input: NaN samples and time jumps are ignored, bad dt moves nothing")
    func badInput() {
        var t = 0.0
        var m = settled(t0: &t)
        let a = m.step(dt: 0)
        m.ingest(IMUSample(t: t, x: .nan, y: 0, z: -1))
        m.ingest(IMUSample(t: .infinity, x: 0, y: 0, z: -1))
        #expect(m.isSettled)
        run(&m, from: &t, seconds: 0.5, constant: vehicle(forward: 0.3))
        let moving = m.step(dt: 0)
        #expect(!samePositions(a, moving))
        #expect(samePositions(moving, m.step(dt: .nan)))
        #expect(samePositions(moving, m.step(dt: -1)))
        // A huge dt is clamped to one 0.1 s step.
        let big = m.step(dt: 1000)
        let speed = big.speed
        for (p, q) in zip(moving.dots, big.dots) { #expect(abs(delta(p.y, q.y)) <= speed * 0.1 + 1e-9) }
        // The clock jumps backwards (sensor restart): still works, no huge integration.
        var back = 0.5
        run(&m, from: &back, seconds: 0.5, constant: vehicle(forward: 0.3))
        #expect(m.isSettled && m.step(dt: 0).speed > 0.3)
    }

    @Test("screen aspect converts sideways speed into band widths")
    func aspect() {
        func sideways(aspect: Double) -> Double {
            var t = 0.0
            var m = settled(t0: &t)
            m.screenAspect = aspect
            run(&m, from: &t, seconds: 1, constant: vehicle(lateral: -0.05))
            let before = m.step(dt: 0)
            let after = m.step(dt: 0.05)                             // same velocity, no new samples
            return delta(before.dots[0].x, after.dots[0].x)
        }
        // Same physical speed: a wider screen means a wider band, so fewer band widths per second.
        let narrow = sideways(aspect: 1.0), wide = sideways(aspect: 2.0)
        #expect(narrow > 0 && wide > 0)
        #expect(near(narrow / wide, 2, 1e-6))
    }
}
