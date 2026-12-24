// SensitivityScale.swift — the v2 continuous sensitivity slider (docs/ARCHITECTURE.md §5.2).
import Foundation

/// Maps the 0...1 sensitivity slider (left = most sensitive) to detector parameters and to the g value shown
/// next to it ("觸發門檻 0.25 g").
///
/// Jerk engine: at the M1 anchor positions (SensitivityPreset.sliderPosition: 0, 0.25, 0.5, 0.75, 1) the result
/// equals DetectorConfig.preset(p) exactly; between anchors ampThreshold, jerkThreshold and hardThreshold are
/// interpolated geometrically (log-linear), every other field keeps the DetectorConfig default.
/// Vote engine: minAmplitude = 0.02 g · (1.0/0.02)^s (geometric 0.02 … 1.0 g), other fields default.
///
/// Slider values outside 0...1 are clamped; a non-finite value means the default slider position
/// (SlapModeSettings().sensitivity). Every threshold is non-decreasing in s.
public enum SensitivityScale {
    public static let range: ClosedRange<Double> = 0...1

    /// Vote engine minAmplitude at the two ends of the slider (g).
    static let voteMinG = 0.02
    static let voteMaxG = 1.0

    /// The M1 presets ordered by slider position (veryHigh at 0 … veryLow at 1).
    static let anchors: [SensitivityPreset] = SensitivityPreset.allCases.sorted { $0.sliderPosition < $1.sliderPosition }

    public static func detectorConfig(slider s: Double) -> DetectorConfig {
        let s = clamped(s)
        if let exact = anchors.first(where: { $0.sliderPosition == s }) { return .preset(exact) }
        // Strictly between two anchors (0 and 1 are anchors, so both neighbours exist).
        let hi = anchors.firstIndex { $0.sliderPosition > s } ?? anchors.count - 1
        let lo = max(hi - 1, 0)
        let a = DetectorConfig.preset(anchors[lo]), b = DetectorConfig.preset(anchors[hi])
        let p0 = anchors[lo].sliderPosition, p1 = anchors[hi].sliderPosition
        let u = p1 > p0 ? (s - p0) / (p1 - p0) : 0
        return DetectorConfig(ampThreshold: geometric(a.ampThreshold, b.ampThreshold, u),
                              jerkThreshold: geometric(a.jerkThreshold, b.jerkThreshold, u),
                              hardThreshold: geometric(a.hardThreshold, b.hardThreshold, u))
    }

    public static func votingConfig(slider s: Double) -> VotingConfig {
        var c = VotingConfig()
        c.minAmplitude = geometric(voteMinG, voteMaxG, clamped(s))
        return c
    }

    /// The minimum-impact threshold in g that the UI shows for `s` with `engine`.
    public static func thresholdG(slider s: Double, engine: DetectorEngine) -> Double {
        switch engine {
        case .jerk: detectorConfig(slider: s).ampThreshold
        case .vote: votingConfig(slider: s).minAmplitude
        }
    }

    /// Nearest M1 preset (for logs and the replay tool). Halfway between two anchors goes to the less sensitive one.
    public static func nearestPreset(slider s: Double) -> SensitivityPreset {
        let s = clamped(s)
        var best = anchors[0]
        for p in anchors where abs(p.sliderPosition - s) <= abs(best.sliderPosition - s) { best = p }
        return best
    }

    // MARK: - Private

    static func clamped(_ s: Double) -> Double {
        guard s.isFinite else { return SlapModeSettings().sensitivity }
        return min(max(s, range.lowerBound), range.upperBound)
    }

    /// a·(b/a)^u for positive a, b; exact at u = 0 and u = 1 and clamped between a and b (no rounding overshoot,
    /// so the interpolation stays monotonic across anchors).
    static func geometric(_ a: Double, _ b: Double, _ u: Double) -> Double {
        if u <= 0 { return a }
        if u >= 1 { return b }
        let v = exp(log(a) + u * (log(b) - log(a)))
        return min(max(v, min(a, b)), max(a, b))
    }
}
