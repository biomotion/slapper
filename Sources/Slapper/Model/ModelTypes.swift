// ModelTypes.swift — value types the pipeline hands to the main actor (moved from M1's AppModel.swift).
import Foundation
import SlapCore

/// A reaction the pipeline accepted (it may still have been silent: no pack, muted run, or volume 0).
struct ImpactSummary: Sendable, Equatable {
    var peakG: Double
    var peakJerk: Double
    var tier: ImpactTier
    var intensity: Double
    var volume: Float
    var soundFile: String?
    var date: Date
}

/// An impact that was detected but rejected by the gate or the cooldown.
struct RejectSummary: Sendable, Equatable {
    var peakG: Double
    var tier: ImpactTier
    var reason: String
    var date: Date
}

/// Live stream statistics computed on the accelerometer queue (kernel timestamps, sequence gaps).
struct SensorStats: Sendable, Equatable {
    var rateHz: Double = 0
    var samples: Int = 0
    var drops: Int = 0
    var gaps: Int = 0          // discontinuities (> gap threshold): stalls, restarts
}

/// Slap-mode state shown in the menu (combo counter, escalation heat).
struct SlapModeState: Sendable, Equatable {
    var comboCount = 0
    var comboTier = 0
    var escalationHeat: Double? = nil
}

enum PipelineOutcome: Sendable, Equatable {
    /// Gate and cooldown passed with Slap Mode on: counted (lifetime and session).
    case accepted(ImpactSummary, SlapModeState)
    case rejected(RejectSummary)
    case stats(SensorStats)
    /// Combo chain ended / planner replaced: new menu state without a slap.
    case modeState(SlapModeState)
    /// Onboarding slap test: a hit passed gate and cooldown (counted by the test, with or without Slap Mode).
    case slapTestHit(peakG: Double)
    /// Onboarding slap test meter: max gravity-removed |a| over the last ≈50 ms.
    case slapTestLevel(g: Double)
}
