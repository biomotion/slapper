import Foundation
import Testing
@testable import SlapCore

@Suite("SensitivityScale — anchors, interpolation, g readout")
struct SensitivityScaleTests {
    /// 0…1 in 2000 steps plus every anchor exactly.
    static let grid: [Double] = (0...2000).map { Double($0) / 2000 }

    @Test("the five anchors reproduce the M1 presets exactly", arguments: SensitivityPreset.allCases)
    func anchorsEqualPresets(preset: SensitivityPreset) {
        let s = preset.sliderPosition
        #expect(SensitivityScale.detectorConfig(slider: s) == DetectorConfig.preset(preset))
        #expect(SensitivityScale.thresholdG(slider: s, engine: .jerk) == DetectorConfig.preset(preset).ampThreshold)
        #expect(SensitivityScale.nearestPreset(slider: s) == preset)
    }

    @Test("anchor positions are 0, 0.25, 0.5, 0.75, 1 from most to least sensitive")
    func anchorOrder() {
        #expect(SensitivityScale.anchors == [.veryHigh, .high, .medium, .low, .veryLow])
        #expect(SensitivityScale.anchors.map(\.sliderPosition) == [0, 0.25, 0.5, 0.75, 1])
        #expect(SensitivityScale.range == 0...1)
    }

    @Test("between anchors the three thresholds are geometric (log-linear)")
    func geometricInterpolation() {
        let pairs: [(SensitivityPreset, SensitivityPreset)] = [(.veryHigh, .high), (.high, .medium), (.medium, .low), (.low, .veryLow)]
        for (a, b) in pairs {
            let ca = DetectorConfig.preset(a), cb = DetectorConfig.preset(b)
            let mid = (a.sliderPosition + b.sliderPosition) / 2
            let c = SensitivityScale.detectorConfig(slider: mid)
            #expect(abs(c.ampThreshold - (ca.ampThreshold * cb.ampThreshold).squareRoot()) < 1e-12)
            #expect(abs(c.jerkThreshold - (ca.jerkThreshold * cb.jerkThreshold).squareRoot()) < 1e-9)
            #expect(abs(c.hardThreshold - (ca.hardThreshold * cb.hardThreshold).squareRoot()) < 1e-12)
            // A quarter of the way: a·(b/a)^0.25.
            let q = a.sliderPosition + (b.sliderPosition - a.sliderPosition) / 4
            let cq = SensitivityScale.detectorConfig(slider: q)
            #expect(abs(cq.ampThreshold - ca.ampThreshold * pow(cb.ampThreshold / ca.ampThreshold, 0.25)) < 1e-12)
        }
        // Example from the UI: 0.125 → √(0.15·0.25) ≈ 0.194 g.
        #expect(abs(SensitivityScale.thresholdG(slider: 0.125, engine: .jerk) - 0.193_649) < 1e-6)
    }

    @Test("every other DetectorConfig field keeps its default between anchors")
    func otherFieldsDefault() {
        for s in [0.01, 0.1, 0.37, 0.5001, 0.66, 0.9, 0.999] {
            let c = SensitivityScale.detectorConfig(slider: s)
            #expect(c == DetectorConfig(ampThreshold: c.ampThreshold, jerkThreshold: c.jerkThreshold, hardThreshold: c.hardThreshold))
        }
    }

    @Test("thresholds are monotonic in the slider: strictly increasing, continuous at the anchors")
    func monotonic() {
        var prev = SensitivityScale.detectorConfig(slider: 0)
        var prevVote = SensitivityScale.thresholdG(slider: 0, engine: .vote)
        for s in Self.grid.dropFirst() {
            let c = SensitivityScale.detectorConfig(slider: s)
            #expect(c.ampThreshold > prev.ampThreshold)
            #expect(c.jerkThreshold > prev.jerkThreshold)
            #expect(c.hardThreshold > prev.hardThreshold)
            let v = SensitivityScale.thresholdG(slider: s, engine: .vote)
            #expect(v > prevVote)
            prev = c
            prevVote = v
        }
        for p in SensitivityPreset.allCases {
            let at = DetectorConfig.preset(p)
            for d in [-1e-9, 1e-9] {
                let s = p.sliderPosition + d
                guard SensitivityScale.range.contains(s) else { continue }
                let c = SensitivityScale.detectorConfig(slider: s)
                #expect(abs(c.ampThreshold / at.ampThreshold - 1) < 1e-6)
                #expect(abs(c.jerkThreshold / at.jerkThreshold - 1) < 1e-6)
                #expect(abs(c.hardThreshold / at.hardThreshold - 1) < 1e-6)
            }
        }
    }

    @Test("g readout ranges: jerk 0.15–1.10 g, vote 0.02–1.0 g; the vote default ≈ spank's 0.05 g")
    func readoutRanges() {
        #expect(SensitivityScale.thresholdG(slider: 0, engine: .jerk) == 0.15)
        #expect(SensitivityScale.thresholdG(slider: 1, engine: .jerk) == 1.10)
        #expect(SensitivityScale.thresholdG(slider: 0, engine: .vote) == 0.02)
        #expect(SensitivityScale.thresholdG(slider: 1, engine: .vote) == 1.0)
        for s in Self.grid {
            #expect((0.15...1.10).contains(SensitivityScale.thresholdG(slider: s, engine: .jerk)))
            #expect((0.02...1.0).contains(SensitivityScale.thresholdG(slider: s, engine: .vote)))
        }
        // Geometric 0.02 … 1.0 g: midpoint 0.02·√50.
        #expect(abs(SensitivityScale.thresholdG(slider: 0.5, engine: .vote) - 0.02 * 50.0.squareRoot()) < 1e-12)
        // The v2 default slider position (0.25) gives ≈ 0.053 g (spank 0.05 g, SlapMac web demo 0.051 g).
        let def = SensitivityScale.thresholdG(slider: SlapModeSettings().sensitivity, engine: .vote)
        #expect(abs(def - 0.02 * pow(50, 0.25)) < 1e-12)
        #expect(abs(def - 0.05) < 0.005)
    }

    @Test("votingConfig only changes minAmplitude")
    func votingConfigFields() {
        for s in [0.0, 0.2, 0.25, 0.5, 0.8, 1.0] {
            var c = SensitivityScale.votingConfig(slider: s)
            #expect(c.minAmplitude == SensitivityScale.thresholdG(slider: s, engine: .vote))
            c.minAmplitude = VotingConfig().minAmplitude
            #expect(c == VotingConfig())
        }
    }

    @Test("out-of-range sliders clamp; non-finite means the default position")
    func clamping() {
        #expect(SensitivityScale.detectorConfig(slider: -3) == .preset(.veryHigh))
        #expect(SensitivityScale.detectorConfig(slider: 7) == .preset(.veryLow))
        #expect(SensitivityScale.votingConfig(slider: -1).minAmplitude == 0.02)
        #expect(SensitivityScale.votingConfig(slider: 2).minAmplitude == 1.0)
        let def = SlapModeSettings().sensitivity
        for bad in [Double.nan, .infinity, -.infinity] {
            #expect(SensitivityScale.detectorConfig(slider: bad) == SensitivityScale.detectorConfig(slider: def))
            #expect(SensitivityScale.votingConfig(slider: bad) == SensitivityScale.votingConfig(slider: def))
            #expect(SensitivityScale.thresholdG(slider: bad, engine: .vote) == SensitivityScale.thresholdG(slider: def, engine: .vote))
            #expect(SensitivityScale.nearestPreset(slider: bad) == .high)
        }
    }

    @Test("nearestPreset rounds to the closest anchor; halfway goes to the less sensitive one")
    func nearest() {
        let cases: [(Double, SensitivityPreset)] = [
            (0, .veryHigh), (0.1, .veryHigh), (0.124, .veryHigh), (0.125, .high), (0.2, .high), (0.374, .high),
            (0.376, .medium), (0.6, .medium), (0.63, .low), (0.874, .low), (0.875, .veryLow), (1, .veryLow),
            (-0.5, .veryHigh), (3, .veryLow),
        ]
        for (s, p) in cases { #expect(SensitivityScale.nearestPreset(slider: s) == p, "slider \(s)") }
    }

    @Test("v1 → v2 migration anchors: the preset's slider position shows the preset's threshold")
    func migrationAnchors() {
        for p in SensitivityPreset.allCases {
            #expect(SensitivityScale.thresholdG(slider: p.sliderPosition, engine: .jerk) == DetectorConfig.preset(p).ampThreshold)
            #expect(SensitivityScale.nearestPreset(slider: SensitivityScale.clamped(p.sliderPosition)) == p)
        }
    }
}
