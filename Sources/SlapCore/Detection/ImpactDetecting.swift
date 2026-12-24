// ImpactDetecting.swift — the detector seam shared by the M1 jerk detector and the v2 voting detector.
import Foundation

/// A single-queue impact detector (feed it from the accelerometer queue only).
public protocol ImpactDetecting: AnyObject {
    /// Feed samples in timestamp order; returns an event when one is complete.
    func process(_ sample: IMUSample) -> ImpactEvent?
    /// Forget all state and restart warm-up.
    func reset()
    /// Close a pending event now (end of a recorded trace).
    func flush() -> ImpactEvent?
    /// Most recent gravity-removed |a| in g (live meter, onboarding slap test).
    var lastLinearG: Double { get }
    /// True while no trigger is possible after start/reset.
    var isWarmingUp: Bool { get }
}

extension ImpactDetector: ImpactDetecting {}
