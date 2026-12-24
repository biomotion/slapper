import Foundation
import Testing
@testable import SlapCore

private func hit(_ g: Double) -> ImpactEvent {
    ImpactEvent(time: 10, peakG: g, peakJerk: 200, tier: g < 0.5 ? .tap : .slap, intensity: 0.5)
}

@Suite("ImpactGate")
struct ImpactGateTests {
    let gate = ImpactGate()
    let high = DetectorConfig.preset(.high)          // ampThreshold 0.25 → playback needs ≥ 0.5 g

    @Test("typing within the window rejects hits below the override")
    func typing() {
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: 0.03), detector: high) == .reject("typing"))
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: 0.08), detector: high) == .reject("typing"))
        // Input registered just after the trigger (negative) is still typing.
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: -0.02), detector: high) == .reject("typing"))
    }

    @Test("typing override, stale input and unknown idle time accept")
    func typingAccepts() {
        #expect(gate.evaluate(hit(0.5), context: DetectorContext(secondsSinceHIDInput: 0.01), detector: high) == .accept)
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: 0.081), detector: high) == .accept)
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: nil), detector: high) == .accept)
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(), detector: high) == .accept)
    }

    @Test("own playback requires playbackFactor × ampThreshold")
    func playback() {
        let playing = DetectorContext(secondsSinceHIDInput: 5, ownPlaybackActive: true)
        #expect(gate.evaluate(hit(0.49), context: playing, detector: high) == .reject("own playback"))
        #expect(gate.evaluate(hit(0.50), context: playing, detector: high) == .accept)
        let veryLow = DetectorConfig.preset(.veryLow)   // 2 × 1.1 = 2.2 g
        #expect(gate.evaluate(hit(2.0), context: playing, detector: veryLow) == .reject("own playback"))
        #expect(gate.evaluate(hit(0.3), context: DetectorContext(ownPlaybackActive: false), detector: high) == .accept)
    }

    @Test("typing is checked before own playback; config is respected")
    func orderAndConfig() {
        let both = DetectorContext(secondsSinceHIDInput: 0, ownPlaybackActive: true)
        #expect(gate.evaluate(hit(0.3), context: both, detector: high) == .reject("typing"))
        var c = GateConfig()
        c.typingWindow = 0.2
        c.typingOverrideG = 0.25
        c.playbackFactor = 1
        let g2 = ImpactGate(config: c)
        #expect(g2.evaluate(hit(0.2), context: DetectorContext(secondsSinceHIDInput: 0.15), detector: high) == .reject("typing"))
        #expect(g2.evaluate(hit(0.3), context: DetectorContext(secondsSinceHIDInput: 0.15), detector: high) == .accept)
        #expect(g2.evaluate(hit(0.26), context: DetectorContext(ownPlaybackActive: true), detector: high) == .accept)
    }

    @Test("decision labels")
    func labels() {
        #expect(GateDecision.accept.label == "accept")
        #expect(GateDecision.reject("typing").label == "reject: typing")
        #expect(GateDecision.accept.isAccepted && !GateDecision.reject("x").isAccepted)
    }
}

/// `#expect(c.tryFire(at:))` does not compile (mutating call inside the macro), hence this helper.
private func fire(_ c: inout Cooldown, _ t: Double) -> Bool { c.tryFire(at: t) }

@Suite("Cooldown")
struct CooldownTests {
    @Test("first event fires, events inside the interval are dropped")
    func basic() {
        var c = Cooldown(interval: 0.75)
        #expect(fire(&c, 10.0))
        #expect(!fire(&c, 10.5))
        #expect(!fire(&c, 10.749))
        #expect(fire(&c, 10.75))
        #expect(c.lastFired == 10.75)
    }

    @Test("dropped events do not extend the cooldown")
    func noExtension() {
        var c = Cooldown(interval: 1.0)
        #expect(fire(&c, 0))
        for t in stride(from: 0.1, to: 1.0, by: 0.1) { #expect(!fire(&c, t)) }
        #expect(fire(&c, 1.0))
    }

    @Test("remaining time and reset")
    func remainingAndReset() {
        var c = Cooldown(interval: 2)
        #expect(c.remaining(at: 0) == 0)
        c.tryFire(at: 5)
        #expect(abs(c.remaining(at: 6.5) - 0.5) < 1e-12)
        #expect(c.remaining(at: 8) == 0)
        #expect(!c.isReady(at: 6))
        c.reset()
        #expect(c.lastFired == nil)
        #expect(c.isReady(at: 5.1))
    }

    @Test("a clock that goes backwards re-arms; zero/negative interval never blocks")
    func edges() {
        var c = Cooldown(interval: 5)
        #expect(fire(&c, 100))
        #expect(fire(&c, 1))
        var z = Cooldown(interval: 0)
        #expect(fire(&z, 1))
        #expect(fire(&z, 1))
        var n = Cooldown(interval: -1)
        #expect(fire(&n, 1))
        #expect(fire(&n, 1))
    }
}

@Suite("Loudness")
struct LoudnessTests {
    @Test("endpoints: minimum at 0, 1 at 1")
    func endpoints() {
        #expect(Loudness.volume(intensity: 0) == 0.125)
        #expect(abs(Loudness.volume(intensity: 1) - 1) < 1e-12)
        #expect(Loudness.volume(intensity: 0, minimum: 0) == 0)
        #expect(abs(Loudness.volume(intensity: 1, minimum: 0.4) - 1) < 1e-12)
        #expect(Loudness.volume(intensity: 0, minimum: 0.4) == 0.4)
    }

    @Test("curve matches log(1+99t)/log(100) mapped to [minimum, 1]", arguments: [0.01, 0.1, 0.25, 0.5, 0.75, 0.9])
    func formula(t: Double) {
        let curve = log(1 + 99 * t) / log(100)
        #expect(abs(Loudness.volume(intensity: t, minimum: 0) - curve) < 1e-12)
        #expect(abs(Loudness.volume(intensity: t) - (0.125 + 0.875 * curve)) < 1e-12)
    }

    @Test("monotonic, steep at first")
    func shape() {
        var previous = -1.0
        for i in 0...1000 {
            let v = Loudness.volume(intensity: Double(i) / 1000)
            #expect(v >= previous)
            previous = v
        }
        #expect(Loudness.curve(0.5) > 0.85)
        #expect(Loudness.curve(0.1) > 0.51)          // ≈0.519
    }

    @Test("clamping and non-finite input")
    func clamping() {
        #expect(Loudness.volume(intensity: -3) == 0.125)
        #expect(abs(Loudness.volume(intensity: 42) - 1) < 1e-12)
        #expect(Loudness.volume(intensity: .nan) == 0.125)
        #expect(abs(Loudness.volume(intensity: .infinity) - 1) < 1e-12)
        #expect(Loudness.volume(intensity: 0, minimum: -1) == 0)
        #expect(Loudness.volume(intensity: 0, minimum: 3) == 1)
    }
}
