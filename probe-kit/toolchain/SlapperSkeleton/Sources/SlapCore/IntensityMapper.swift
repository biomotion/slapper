import Foundation

/// Maps a normalised impact strength t in [0, 1] to a perceived-loudness gain in [0, 1].
///
///     loudness(t) = log(1 + 99 t) / log(100)
///
/// The curve is 0 at t = 0, 1 at t = 1, and rises steeply at first so light taps are still
/// audible while hard slaps saturate. Optionally a raw magnitude (e.g. peak |a| in g above
/// gravity) is first normalised linearly between `floor` and `ceiling`.
public struct IntensityMapper: Sendable, Equatable {
    /// Raw magnitude that maps to t = 0 (anything at or below is silent).
    public var floor: Double
    /// Raw magnitude that maps to t = 1 (anything at or above is full volume).
    public var ceiling: Double
    /// Lowest gain ever returned for a non-zero hit, so the quietest accepted hit is still audible.
    public var minimumGain: Double

    public init(floor: Double = 0.0, ceiling: Double = 1.0, minimumGain: Double = 0.0) {
        precondition(ceiling > floor, "ceiling must be greater than floor")
        precondition((0...1).contains(minimumGain), "minimumGain must be in 0...1")
        self.floor = floor
        self.ceiling = ceiling
        self.minimumGain = minimumGain
    }

    /// The pure curve on t in [0, 1]; inputs outside the range are clamped, NaN maps to 0.
    @inlinable
    public static func loudness(_ t: Double) -> Double {
        guard t.isFinite else { return t == .infinity ? 1 : 0 }
        let c = min(max(t, 0), 1)
        return log(1 + 99 * c) / log(100)
    }

    /// Linear normalisation of a raw magnitude into t in [0, 1].
    public func normalised(_ raw: Double) -> Double {
        guard raw.isFinite else { return raw == .infinity ? 1 : 0 }
        return min(max((raw - floor) / (ceiling - floor), 0), 1)
    }

    /// Gain for a raw magnitude: normalise, apply the log curve, then lift to `minimumGain`.
    public func gain(forRaw raw: Double) -> Double {
        let t = normalised(raw)
        guard t > 0 else { return 0 }
        return max(Self.loudness(t), minimumGain)
    }
}
