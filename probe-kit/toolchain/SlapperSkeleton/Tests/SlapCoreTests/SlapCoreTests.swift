import Foundation
import Testing
@testable import SlapCore

@Suite("IntensityMapper")
struct IntensityMapperTests {
    @Test("curve endpoints are 0 and 1")
    func endpoints() {
        #expect(IntensityMapper.loudness(0) == 0)
        #expect(abs(IntensityMapper.loudness(1) - 1) < 1e-12)
    }

    @Test("curve matches log(1+99t)/log(100)", arguments: [0.01, 0.1, 0.25, 0.5, 0.75, 0.9])
    func formula(t: Double) {
        let expected = log(1 + 99 * t) / log(100)
        #expect(abs(IntensityMapper.loudness(t) - expected) < 1e-12)
    }

    @Test("curve is monotonic and concave-ish: half strength is well above half loudness")
    func monotonic() {
        var previous = -1.0
        for i in 0...1000 {
            let v = IntensityMapper.loudness(Double(i) / 1000)
            #expect(v >= previous)
            previous = v
        }
        #expect(IntensityMapper.loudness(0.5) > 0.8)   // ~0.852
        #expect(IntensityMapper.loudness(0.1) > 0.5)   // ~0.524
    }

    @Test("out-of-range and non-finite inputs are clamped")
    func clamping() {
        #expect(IntensityMapper.loudness(-3) == 0)
        #expect(abs(IntensityMapper.loudness(42) - 1) < 1e-12)
        #expect(IntensityMapper.loudness(.nan) == 0)
        #expect(IntensityMapper.loudness(.infinity) == 1)
    }

    @Test("raw magnitudes are normalised between floor and ceiling, with minimum gain")
    func rawMapping() {
        let m = IntensityMapper(floor: 0.05, ceiling: 2.0, minimumGain: 0.2)
        #expect(m.gain(forRaw: 0.0) == 0)
        #expect(m.gain(forRaw: 0.05) == 0)
        #expect(abs(m.gain(forRaw: 2.0) - 1) < 1e-12)
        #expect(abs(m.gain(forRaw: 10.0) - 1) < 1e-12)
        #expect(m.gain(forRaw: 0.0501) >= 0.2)          // tiny hit lifted to the floor gain
        let mid = m.gain(forRaw: 1.025)                  // t = 0.5
        #expect(abs(mid - IntensityMapper.loudness(0.5)) < 1e-12)
    }
}

/// `#expect(c.tryFire(at:))` does not compile: Swift Testing expands a member call inside #expect
/// into a closure whose `$0` is immutable, so mutating methods must be called outside the macro.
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
        c.reset()
        #expect(c.isReady(at: 5.1))
    }

    @Test("a clock that goes backwards re-arms instead of blocking")
    func backwardsClock() {
        var c = Cooldown(interval: 5)
        #expect(fire(&c, 100))
        #expect(fire(&c, 1))
    }

    @Test("zero interval never blocks")
    func zeroInterval() {
        var c = Cooldown(interval: 0)
        #expect(fire(&c, 1))
        #expect(fire(&c, 1))
    }
}
