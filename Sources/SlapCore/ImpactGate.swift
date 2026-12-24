// ImpactGate.swift — accept/reject a detected impact given typing and our own playback.
import Foundation

public struct GateConfig: Sendable, Equatable, Codable {
    /// A hit within this many seconds of keyboard/trackpad input counts as "typing".
    public var typingWindow: Double = 0.08
    /// While typing, only hits with peakG ≥ this are accepted.
    public var typingOverrideG: Double = 0.5
    /// While our own sound plays, peakG must be ≥ factor × the detector's ampThreshold.
    public var playbackFactor: Double = 2.0
    /// v2: while the lid is moving (DetectorContext.lidMoving), only hits with peakG ≥ this are accepted.
    public var lidOverrideG: Double = 1.5
    public init() {}
}

/// Accept/reject a detected impact given what else is happening (typing, our own playback).
///
/// Rules, in order:
///   1. typing:       secondsSinceHIDInput ≤ typingWindow and peakG < typingOverrideG  → reject("typing")
///   2. own playback: ownPlaybackActive and peakG < playbackFactor × ampThreshold      → reject("own playback")
///   3. lid moving:   lidMoving and peakG < lidOverrideG                                  → reject("lid moving")
///   4. otherwise accept.
///
/// `secondsSinceHIDInput` is best measured relative to the impact (`event.time`), not to the moment the
/// event is emitted (≈ peakHold later): HIDIdleTime − (now − event.time). A negative value (input right
/// after the trigger, e.g. the key press registering after its chassis knock) also counts as typing.
public struct ImpactGate: Sendable {
    public var config: GateConfig
    public init(config: GateConfig = GateConfig()) { self.config = config }

    public func evaluate(_ event: ImpactEvent, context: DetectorContext, detector: DetectorConfig) -> GateDecision {
        if let idle = context.secondsSinceHIDInput, idle <= config.typingWindow, event.peakG < config.typingOverrideG {
            return .reject("typing")
        }
        if context.ownPlaybackActive, event.peakG < config.playbackFactor * detector.ampThreshold {
            return .reject("own playback")
        }
        if context.lidMoving, event.peakG < config.lidOverrideG {
            return .reject("lid moving")
        }
        return .accept
    }
}

extension GateDecision {
    public var isAccepted: Bool { self == .accept }

    /// "accept" or "reject: <reason>" (for logs and the replay tool).
    public var label: String {
        switch self {
        case .accept: "accept"
        case .reject(let why): "reject: \(why)"
        }
    }
}
