// LidGateTests.swift — the v2 "lid moving" gate rule (inert unless DetectorContext.lidMoving is set).
import Foundation
import Testing
import SlapCore

@Suite("ImpactGate — lid moving (v2)")
struct LidGateTests {
    private let high = DetectorConfig.preset(.high)
    private func hit(_ g: Double) -> ImpactEvent { ImpactEvent(time: 0, peakG: g, peakJerk: 100, tier: .slap, intensity: 0.5) }

    @Test("default context never triggers the lid rule (M1 behaviour unchanged)")
    func inertByDefault() {
        #expect(DetectorContext().lidMoving == false)
        #expect(ImpactGate().evaluate(hit(0.3), context: DetectorContext(), detector: high) == .accept)
    }

    @Test("while the lid moves only hard hits pass")
    func lidMoving() {
        var moving = DetectorContext()
        moving.lidMoving = true
        let gate = ImpactGate()
        #expect(gate.evaluate(hit(0.8), context: moving, detector: high) == .reject("lid moving"))
        #expect(gate.evaluate(hit(1.5), context: moving, detector: high) == .accept)
        var strict = GateConfig()
        strict.lidOverrideG = 3
        #expect(ImpactGate(config: strict).evaluate(hit(2), context: moving, detector: high) == .reject("lid moving"))
    }

    @Test("typing and own playback still take precedence")
    func order() {
        var ctx = DetectorContext(secondsSinceHIDInput: 0.01, ownPlaybackActive: true)
        ctx.lidMoving = true
        #expect(ImpactGate().evaluate(hit(0.3), context: ctx, detector: high) == .reject("typing"))
    }
}
