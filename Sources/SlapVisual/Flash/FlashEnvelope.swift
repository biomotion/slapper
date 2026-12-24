// FlashEnvelope.swift — opacity envelope of one combo flash (pure value type; docs/ARCHITECTURE.md §5.6).
// Normal flash: 40 ms rise, 180 ms fall. Reduce Motion: one slow, low-opacity fade instead of a flash.
import Foundation

public struct FlashEnvelope: Sendable, Equatable {
    public enum Shape: String, Sendable {
        /// Linear rise, ease-out fall (a quick white blink).
        case flash
        /// Ease-in-out on both halves (no sharp edge; Reduce Motion).
        case fade
    }

    /// Seconds from 0 to the peak.
    public var attack: Double
    /// Seconds from the peak back to 0.
    public var release: Double
    public var shape: Shape

    public init(attack: Double, release: Double, shape: Shape) {
        self.attack = attack; self.release = release; self.shape = shape
    }

    public var duration: Double { attack + release }

    public static let flash = FlashEnvelope(attack: 0.040, release: 0.180, shape: .flash)
    public static let reduceMotionFade = FlashEnvelope(attack: 0.150, release: 0.450, shape: .fade)

    /// Pure: opacity `t` seconds after the start for a flash peaking at `peak` (0 before and after the envelope).
    /// Piecewise linear; the Core Animation curve differs only in easing and never exceeds the peak either.
    public func opacity(at t: Double, peak: Double) -> Double {
        guard t.isFinite, peak.isFinite, peak > 0, t >= 0, t <= duration else { return 0 }
        if t < attack { return attack > 0 ? peak * t / attack : peak }
        guard release > 0 else { return t == attack ? peak : 0 }
        return peak * max(0, 1 - (t - attack) / release)
    }
}
