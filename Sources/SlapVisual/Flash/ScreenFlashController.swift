// ScreenFlashController.swift — Combo Hit screen flash with photosensitivity limits (docs/ARCHITECTURE.md §11):
// WCAG 2.3.1-style ≤ 3 flashes per second (flashes closer than minInterval are dropped, not queued), peak
// opacity ≤ maxOpacity, no saturated red (white only), 40 ms attack / 180 ms release, Reduce Motion → a single
// low-opacity fade (≤ 0.15) instead of a flash. The user setting is off by default and the UI shows the warning
// before enabling it.
//
// The rate limit counts shown flashes only: a dropped intent does not push the next allowed time back, and an
// intent that shows nothing (zero strength, no screen) does not use up a slot. Reduce Motion fades last
// FlashEnvelope.reduceMotionFade.duration, and the next one waits for the previous to finish.
import AppKit
import SlapCore

@MainActor
public final class ScreenFlashController {
    /// Minimum seconds between two flashes (≤ 3 per second).
    public static let minInterval: Double = 0.34
    /// Hard cap on the white overlay's opacity.
    public static let maxOpacity: Double = 0.6
    public static let reduceMotionOpacity: Double = 0.15

    private let presenter: any FlashPresenting
    private let clock: () -> Double
    private let reduceMotionProvider: () -> Bool
    private var storedUserStrength: Double = SlapModeSettings().comboFlashStrength
    /// Time (MonotonicClock seconds) of the last flash that was shown.
    private(set) var lastFlashTime: Double?

    public init() {
        presenter = OverlayFlashPresenter()
        clock = { MonotonicClock.now() }
        reduceMotionProvider = { OverlayScreens.reduceMotion }
    }

    /// Same opacity formula and rate limit as `init()`, but no window is ever opened: `flash(_:)` returns what
    /// would have been shown. For silent automated checks (the app's SLAPPER_FLASH_DRY_RUN=1).
    public static func dryRun() -> ScreenFlashController {
        ScreenFlashController(presenter: DryRunFlashPresenter(), clock: { MonotonicClock.now() },
                              reduceMotion: { OverlayScreens.reduceMotion })
    }

    /// Test seam: fake presenter, clock and Reduce Motion source.
    init(presenter: any FlashPresenting, clock: @escaping () -> Double, reduceMotion: @escaping () -> Bool) {
        self.presenter = presenter
        self.clock = clock
        reduceMotionProvider = reduceMotion
    }

    /// The user's 0...1 strength (SlapModeSettings.comboFlashStrength). Clamped; non-finite values become 0.
    public var userStrength: Double {
        get { storedUserStrength }
        set { storedUserStrength = Self.unit(newValue) }
    }

    /// Flash on every screen (default) or only the built-in display.
    public var builtInOnly: Bool = false

    /// Shows a flash for `intent` unless rate-limited. Returns the effective peak opacity (0 = dropped).
    @discardableResult
    public func flash(_ intent: FlashIntent) -> Double {
        let reduceMotion = reduceMotionProvider()
        let peak = Self.peakOpacity(for: intent, userStrength: storedUserStrength, reduceMotion: reduceMotion)
        guard peak > 0 else { return 0 }
        let now = clock()
        guard Self.isAllowed(at: now, lastFlash: lastFlashTime, reduceMotion: reduceMotion) else { return 0 }
        guard presenter.present(peak: peak, envelope: Self.envelope(reduceMotion: reduceMotion),
                                builtInOnly: builtInOnly) else { return 0 }
        lastFlashTime = now
        return peak
    }

    /// Pure: effective opacity for an intent (tests): min(maxOpacity, (0.25 + 0.05·tier)·strength·userStrength),
    /// or reduceMotionOpacity·userStrength with Reduce Motion.
    /// Inputs are clamped (strength and userStrength to 0...1, tier ≥ 0, non-finite = 0); an intent or user
    /// strength of 0 gives 0 in both modes.
    public static func peakOpacity(for intent: FlashIntent, userStrength: Double, reduceMotion: Bool) -> Double {
        let user = unit(userStrength)
        let strength = unit(intent.strength)
        guard user > 0, strength > 0 else { return 0 }
        if reduceMotion { return reduceMotionOpacity * user }
        let tierGain = 0.25 + 0.05 * Double(max(0, intent.tier))
        return min(maxOpacity, tierGain * strength * user)
    }

    /// Pure rate limit: a flash at `now` is allowed when the last shown one is at least
    /// minimumInterval(reduceMotion:) old (1 ns tolerance for float rounding at the boundary).
    public static func isAllowed(at now: Double, lastFlash: Double?, reduceMotion: Bool) -> Bool {
        guard let lastFlash else { return true }
        guard now.isFinite, lastFlash.isFinite else { return false }
        return now - lastFlash + 1e-9 >= minimumInterval(reduceMotion: reduceMotion)
    }

    /// minInterval, or the whole Reduce Motion fade (fades never overlap or pulse).
    public static func minimumInterval(reduceMotion: Bool) -> Double {
        reduceMotion ? max(minInterval, FlashEnvelope.reduceMotionFade.duration) : minInterval
    }

    public static func envelope(reduceMotion: Bool) -> FlashEnvelope {
        reduceMotion ? .reduceMotionFade : .flash
    }

    /// Removes any visible flash window immediately (alarm start, quit). The rate limit keeps its state.
    public func cancel() {
        presenter.dismissAll()
    }

    private static func unit(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}
