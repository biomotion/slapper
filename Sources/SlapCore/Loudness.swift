// Loudness.swift — impact intensity → playback volume (spank / MacSlapApp log curve).
import Foundation

public enum Loudness {
    /// Perceptual loudness curve log(1+99t)/log(100), mapped to [minimum, 1]. t is clamped to 0...1.
    ///
    ///     volume = minimum + (1 − minimum) · log(1 + 99t) / log(100)
    ///
    /// The curve rises steeply, so light taps stay audible and hard slaps saturate; `minimum` keeps the
    /// quietest accepted hit audible. NaN intensity counts as 0; `minimum` is clamped to 0...1.
    public static func volume(intensity t: Double, minimum: Double = 0.125) -> Double {
        let lo = minimum.isNaN ? 0 : min(max(minimum, 0), 1)
        return lo + (1 - lo) * curve(t)
    }

    /// The bare curve log(1+99t)/log(100) on t clamped to 0...1 (0 → 0, 1 → 1).
    public static func curve(_ t: Double) -> Double {
        guard !t.isNaN else { return 0 }
        let c = min(max(t, 0), 1)
        return log(1 + 99 * c) / log(100)
    }
}
