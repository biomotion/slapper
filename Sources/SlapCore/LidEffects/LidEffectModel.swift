// LidEffectModel.swift — Lid Effects (Drift / Dusk / Mist) as numbers:
// hinge angle → fold progress → tilt, blur and shade. SlapVisual renders them over the captured desktop.
// Constants are the slapmac.com/lid-effects demo's (the closest public approximation). docs/ARCHITECTURE.md §5.9.
import Foundation

/// Built-in look of one style (demo: blurStrength / maxShade / maxTilt).
public struct LidEffectStyleParams: Sendable, Equatable {
    public var blurStrength: Double
    public var maxShade: Double
    public var maxTiltDegrees: Double

    public init(blurStrength: Double, maxShade: Double, maxTiltDegrees: Double) {
        self.blurStrength = blurStrength; self.maxShade = maxShade; self.maxTiltDegrees = maxTiltDegrees
    }

    /// Drift 0.85/0.45/72°, Dusk 0.70/0.95/78°, Mist 1.30/0.50/68° (display opacity capped at 1); nil for .none.
    public static func builtIn(_ style: LidEffectStyle) -> LidEffectStyleParams? {
        switch style {
        case .none: nil
        case .drift: LidEffectStyleParams(blurStrength: 0.85, maxShade: 0.45, maxTiltDegrees: 72)
        case .dusk: LidEffectStyleParams(blurStrength: 0.70, maxShade: 0.95, maxTiltDegrees: 78)
        case .mist: LidEffectStyleParams(blurStrength: 1.30, maxShade: 0.50, maxTiltDegrees: 68)
        }
    }
}

/// One blur layer: radius as a fraction of the screen width, visible between mask stops (fractions from the top).
public struct LidBlurLayer: Sendable, Equatable {
    public var radiusFraction: Double
    public var maskStart: Double
    public var maskEnd: Double
    public init(radiusFraction: Double, maskStart: Double, maskEnd: Double) {
        self.radiusFraction = radiusFraction; self.maskStart = maskStart; self.maskEnd = maskEnd
    }
}

public struct LidEffectFrame: Sendable, Equatable {
    /// Smoothed fold progress i, 0 = open (overlay hidden), 1 = closed.
    public var progress: Double
    /// rotateX around the bottom edge (perspective 1400 px).
    public var tiltDegrees: Double
    /// Top-edge feather mask 0 → 22 %·i.
    public var featherFraction: Double
    /// Overall blur opacity min(1, i·blurStrength) and the three layers (0.7 %/1.8 %/3.8 % of the width).
    public var blurOpacity: Double
    public var blurLayers: [LidBlurLayer]
    /// Corner/top darkening opacity i·maxShade.
    public var shadeOpacity: Double

    public init(progress: Double, tiltDegrees: Double, featherFraction: Double, blurOpacity: Double,
                blurLayers: [LidBlurLayer], shadeOpacity: Double) {
        self.progress = progress; self.tiltDegrees = tiltDegrees; self.featherFraction = featherFraction
        self.blurOpacity = blurOpacity; self.blurLayers = blurLayers; self.shadeOpacity = shadeOpacity
    }

    public static let hidden = LidEffectFrame(progress: 0, tiltDegrees: 0, featherFraction: 0, blurOpacity: 0,
                                              blurLayers: [], shadeOpacity: 0)
}

/// p = clamp((engageAngle − angle)/(engageAngle − closedAngle), 0, 1); m = p²(3 − 2p) (smoothstep);
/// i += (m − i)·(1 − 0.915^(dt/16.67 ms)) (τ ≈ 190 ms); tilt = i·maxTilt·custom.tilt, etc.
/// Custom mode multiplies tilt/blur/shade by LidEffectParams.
///
/// The follower is an exact exponential (the demo's per-16.67 ms factor raised to dt/16.67 ms), so the result
/// does not depend on how the time is sliced (10 Hz, 30 Hz or 60 Hz updates give the same curve).
/// Opacities are capped at 1 and the tilt at `maxRenderedTilt` (Custom × 2 would otherwise turn the plane
/// edge-on). Value type, no clock: the caller passes `dt` (las queue or a display link).
///
/// Resting: a lid that stays within `restTolerance` of one angle for `restSeconds` while the fold is slight
/// (target < `restMaxProgress`, i.e. above ≈ 73° with the default engage angle) is a Mac in use at a low angle, not
/// a closing lid: the fold fades out and stays hidden (no overlay, no capture) until the hinge moves again.
public struct LidEffectModel: Sendable {
    public var style: LidEffectStyle
    public var params: LidEffectParams
    public var engageAngle: Double
    public var closedAngle: Double

    /// The follower i (smoothed progress), 0...1.
    public private(set) var smoothedProgress: Double = 0
    /// The target m = smoothstep(p) of the last finite angle, 0...1.
    public private(set) var targetProgress: Double = 0
    /// The lid rests at a slight fold (see the type comment): hidden until it moves again.
    public private(set) var isResting = false
    /// Where the current rest started and how long the lid has stayed within restTolerance of it.
    private var restAnchor: Double?
    private var restElapsed: Double = 0

    // MARK: Constants (demo values)

    /// Default hinge angle (°) treated as fully closed.
    public static let defaultClosedAngle: Double = 3
    /// A lid that stays within this many degrees…
    public static let restTolerance: Double = 1
    /// …for this long…
    public static let restSeconds: Double = 1.5
    /// …while the target fold is below this rests hidden.
    public static let restMaxProgress: Double = 0.1
    /// The overlay stays up while max(i, m) is above this.
    public static let visibilityThreshold: Double = 0.005
    /// Follower: the remaining distance shrinks to `followRetention` per `followReferenceInterval` (1 frame at 60 Hz).
    public static let followRetention: Double = 0.915
    public static let followReferenceInterval: Double = 1.0 / 60
    /// Top-edge feather at i = 1 (fraction of the height).
    public static let maxFeatherFraction: Double = 0.22
    /// CSS perspective(1400px) of the demo, in points of the screen the effect covers.
    public static let perspectivePoints: Double = 1400
    /// Tilt cap (°): Custom × 2 of Dusk's 78° would pass 90° and fold the desktop edge-on.
    public static let maxRenderedTilt: Double = 85
    /// The demo's three blur layers: 0.7 % of the width masked 20→80 % from the top, 1.8 % masked 12→56 %,
    /// 3.8 % masked 4→36 % — fully visible above maskStart, fading out at maskEnd, so the top is blurriest.
    public static let blurLayers: [LidBlurLayer] = [
        LidBlurLayer(radiusFraction: 0.007, maskStart: 0.20, maskEnd: 0.80),
        LidBlurLayer(radiusFraction: 0.018, maskStart: 0.12, maskEnd: 0.56),
        LidBlurLayer(radiusFraction: 0.038, maskStart: 0.04, maskEnd: 0.36),
    ]

    /// Time constant of the follower: −16.67 ms / ln(0.915) ≈ 188 ms.
    public static var followTimeConstant: Double { -followReferenceInterval / log(followRetention) }

    // MARK: Init

    public init(settings: LidEffectsSettings, closedAngle: Double = 3) {
        style = settings.style
        params = Self.effectiveParams(settings)
        engageAngle = Self.sanitizedEngageAngle(settings.engageAngle)
        self.closedAngle = closedAngle.isFinite ? closedAngle : Self.defaultClosedAngle
    }

    /// Takes new settings (style, Custom multipliers, engage angle) without resetting the follower.
    public mutating func apply(_ settings: LidEffectsSettings) {
        style = settings.style
        params = Self.effectiveParams(settings)
        engageAngle = Self.sanitizedEngageAngle(settings.engageAngle)
    }

    // MARK: Pure helpers

    public static func progress(angle: Double, engageAngle: Double, closedAngle: Double) -> Double {
        guard angle.isFinite, engageAngle.isFinite, closedAngle.isFinite else { return 0 }
        let span = engageAngle - closedAngle
        guard span > 0 else { return angle <= closedAngle ? 1 : 0 }
        return min(max((engageAngle - angle) / span, 0), 1)
    }

    /// p²(3 − 2p), p clamped to 0...1.
    public static func smoothstep(_ p: Double) -> Double {
        guard p.isFinite else { return 0 }
        let x = min(max(p, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// Fraction of the remaining distance the follower covers in `dt` seconds: 1 − 0.915^(dt / 16.67 ms).
    public static func followFactor(dt: Double) -> Double {
        guard dt.isFinite, dt > 0 else { return 0 }
        return 1 - pow(followRetention, dt / followReferenceInterval)
    }

    /// The frame for a smoothed progress `i` (also used by the settings preview). Hidden for .none or i ≤ 0.
    public static func frame(progress i: Double, style: LidEffectStyle, params: LidEffectParams) -> LidEffectFrame {
        guard let base = LidEffectStyleParams.builtIn(style), i.isFinite, i > 0 else { return .hidden }
        let i = min(i, 1)
        let p = sanitized(params)
        let blurOpacity = min(1, i * base.blurStrength * p.blur)
        return LidEffectFrame(progress: i,
                              tiltDegrees: min(maxRenderedTilt, i * base.maxTiltDegrees * p.tilt),
                              featherFraction: maxFeatherFraction * i,
                              blurOpacity: blurOpacity,
                              blurLayers: blurOpacity > 0 ? blurLayers : [],
                              shadeOpacity: min(1, i * base.maxShade * p.shade))
    }

    /// Custom multipliers clamped to SettingsLimits.lidEffectsMultiplier (non-finite → 1).
    public static func sanitized(_ params: LidEffectParams) -> LidEffectParams {
        let range = SettingsLimits.lidEffectsMultiplier
        var p = params
        p.tilt = SettingsLimits.clamp(p.tilt, range, fallback: 1)
        p.blur = SettingsLimits.clamp(p.blur, range, fallback: 1)
        p.shade = SettingsLimits.clamp(p.shade, range, fallback: 1)
        return p
    }

    /// Defaults mode → the style's own look (all multipliers 1); Custom → the user's multipliers.
    static func effectiveParams(_ settings: LidEffectsSettings) -> LidEffectParams {
        settings.customization == .custom ? sanitized(settings.custom) : LidEffectParams()
    }

    static func sanitizedEngageAngle(_ angle: Double) -> Double {
        SettingsLimits.clamp(angle, SettingsLimits.lidEffectsEngageAngle, fallback: LidEffectsSettings().engageAngle)
    }

    // MARK: Following

    /// Advance the follower by `dt` towards the target for `angle` and return the frame.
    /// A non-finite angle keeps the previous target; a non-finite or negative `dt` does not advance.
    public mutating func update(angle: Double, dt: Double) -> LidEffectFrame {
        if angle.isFinite {
            targetProgress = Self.smoothstep(Self.progress(angle: angle, engageAngle: engageAngle,
                                                          closedAngle: closedAngle))
            trackRest(angle: angle, dt: dt)
        }
        advance(dt: dt)
        return currentFrame
    }

    /// True if a reading at `angle` would end the rest (the hinge moved), or there is no rest: the caller restarts
    /// its render loop only then.
    public func wouldWake(at angle: Double) -> Bool {
        guard isResting, let anchor = restAnchor, angle.isFinite else { return true }
        return abs(angle - anchor) > Self.restTolerance
    }

    private mutating func trackRest(angle: Double, dt: Double) {
        if let anchor = restAnchor, abs(angle - anchor) <= Self.restTolerance {
            if dt.isFinite, dt > 0 { restElapsed += dt }
        } else {
            restAnchor = angle
            restElapsed = 0
            isResting = false
        }
        if !isResting, restElapsed >= Self.restSeconds, targetProgress < Self.restMaxProgress { isResting = true }
        if isResting, targetProgress >= Self.restMaxProgress { isResting = false }
    }

    /// Jumps straight to the target for `angle` (no smoothing): the preview slider while it is dragged.
    public mutating func settle(angle: Double) -> LidEffectFrame {
        if angle.isFinite {
            targetProgress = Self.smoothstep(Self.progress(angle: angle, engageAngle: engageAngle,
                                                          closedAngle: closedAngle))
        }
        clearRest()
        smoothedProgress = targetProgress
        return currentFrame
    }

    /// The frame for the current follower state (hidden while !isVisible).
    public var currentFrame: LidEffectFrame {
        isVisible ? Self.frame(progress: smoothedProgress, style: style, params: params) : .hidden
    }

    /// True while the overlay must stay up (progress > 0.005 or still settling; not once the lid rests).
    public var isVisible: Bool {
        style != .none && max(smoothedProgress, goal) > Self.visibilityThreshold
    }

    public mutating func reset() {
        smoothedProgress = 0
        targetProgress = 0
        clearRest()
    }

    /// What the follower moves towards: the target, or 0 while resting.
    private var goal: Double { isResting ? 0 : targetProgress }

    private mutating func clearRest() {
        isResting = false
        restAnchor = nil
        restElapsed = 0
    }

    private mutating func advance(dt: Double) {
        let goal = self.goal
        let k = Self.followFactor(dt: dt)
        smoothedProgress += (goal - smoothedProgress) * k
        // Converged (or reopened / rested and faded out): snap, so the state is exactly the goal / exactly 0.
        if abs(goal - smoothedProgress) < 1e-9 { smoothedProgress = goal }
        if goal == 0, smoothedProgress <= Self.visibilityThreshold { smoothedProgress = 0 }
        smoothedProgress = min(max(smoothedProgress, 0), 1)
    }
}

/// "▶ 播放預覽" on the Lid Effects page: a hinge-angle sweep from open (a little above the engage angle) down to
/// closed and back (cosine ease), fed through LidEffectModel.update so the preview shows the real follower.
public enum LidEffectPreviewSweep {
    /// Whole sweep (s): ≈ 1.6 s down, 1.6 s up.
    public static let duration: Double = 3.2
    /// Degrees above the engage angle where the sweep starts and ends (progress exactly 0 there).
    public static let openMargin: Double = 10

    /// Hinge angle at `t` seconds into the sweep; nil once it is over (t > duration or t < 0).
    public static func angle(at t: Double, engageAngle: Double,
                             closedAngle: Double = LidEffectModel.defaultClosedAngle) -> Double? {
        guard t.isFinite, t >= 0, t <= duration else { return nil }
        let open = engageAngle + openMargin
        let phase = (1 - cos(2 * Double.pi * t / duration)) / 2          // 0 → 1 → 0
        return open - (open - closedAngle) * phase
    }
}
