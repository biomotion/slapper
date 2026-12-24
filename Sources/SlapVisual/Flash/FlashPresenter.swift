// FlashPresenter.swift — puts one flash envelope on screen through OverlayWindowController (role .flash).
// One window per target screen, created when a flash starts and closed right after its envelope ends, so no
// overlay window lingers between flashes. ScreenFlashController talks to the FlashPresenting seam so tests can
// run its rate limit and opacity logic without opening any window.
import AppKit
import QuartzCore

@MainActor
protocol FlashPresenting: AnyObject {
    /// Starts one envelope peaking at `peak` on every screen (or the built-in only).
    /// False when there is no screen to flash (nothing was shown).
    func present(peak: Double, envelope: FlashEnvelope, builtInOnly: Bool) -> Bool
    /// Removes every flash window immediately.
    func dismissAll()
}

/// Shows nothing but reports every flash as shown, so ScreenFlashController.dryRun() computes the opacity and
/// applies the rate limit exactly as on screen (automated checks: SLAPPER_FLASH_DRY_RUN=1).
@MainActor
final class DryRunFlashPresenter: FlashPresenting {
    private(set) var presented = 0
    func present(peak: Double, envelope: FlashEnvelope, builtInOnly: Bool) -> Bool {
        presented += 1
        return true
    }
    func dismissAll() {}
}

@MainActor
final class OverlayFlashPresenter: FlashPresenting {
    static let animationKey = "slapper.flash"
    /// Extra time after the envelope before the windows close.
    static let teardownMargin: Double = 0.05

    private var windows: [OverlayWindowController] = []
    private var teardown: DispatchSourceTimer?

    /// Windows of the flash in progress (empty between flashes).
    var activeWindows: [OverlayWindowController] { windows }

    func present(peak: Double, envelope: FlashEnvelope, builtInOnly: Bool) -> Bool {
        let screens: [NSScreen]
        if builtInOnly {
            screens = OverlayScreens.builtIn().map { [$0] } ?? []
        } else {
            screens = OverlayScreens.all()
        }
        guard !screens.isEmpty, envelope.duration > 0 else { return false }
        cancelTeardown()

        // Reuse a window still fading out on the same display (Reduce Motion fades can overlap the next one).
        var previous = windows
        var next: [OverlayWindowController] = []
        for screen in screens {
            let id = OverlayScreens.displayID(of: screen)
            let window: OverlayWindowController
            if let id, let i = previous.firstIndex(where: { $0.displayID == id }), previous[i].refit() {
                window = previous.remove(at: i)
            } else {
                window = OverlayWindowController(role: .flash, screen: screen)
            }
            // Order: transparent white layer → window on screen → animation. Core Animation drops animations on
            // layers without a render context when the transaction commits, so animating a not-yet-shown
            // (deferred) window would show nothing.
            Self.prepare(window.contentLayer)
            window.show()
            Self.animate(window.contentLayer, peak: peak, envelope: envelope)
            next.append(window)
        }
        previous.forEach { $0.close() }
        windows = next
        scheduleTeardown(after: envelope.duration + Self.teardownMargin)
        return true
    }

    func dismissAll() {
        cancelTeardown()
        windows.forEach { $0.close() }
        windows = []
    }

    // MARK: - Layer setup (pure apart from the layer it touches; tested offscreen)

    /// White only (no saturated colours), drawn through the layer's opacity.
    static let flashColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    /// Model values of a flash layer: white, opacity 0 — transparent before and after every envelope.
    static func prepare(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = flashColor
        layer.opacity = 0
        CATransaction.commit()
    }

    /// Adds (or restarts) the envelope animation; the layer must already be in a window on screen. A reused
    /// layer continues from what is on screen now instead of jumping.
    static func animate(_ layer: CALayer, peak: Double, envelope: FlashEnvelope) {
        let from = layer.animation(forKey: animationKey) != nil ? Double(layer.presentation()?.opacity ?? 0) : 0
        layer.removeAnimation(forKey: animationKey)
        layer.add(animation(from: from, peak: peak, envelope: envelope), forKey: animationKey)
    }

    static func animation(from start: Double, peak: Double, envelope: FlashEnvelope) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = [Float(start), Float(peak), Float(0)]
        animation.keyTimes = [0, NSNumber(value: envelope.attack / envelope.duration), 1]
        animation.duration = envelope.duration
        switch envelope.shape {
        case .flash:
            animation.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut)]
        case .fade:
            animation.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut),
                                         CAMediaTimingFunction(name: .easeInEaseOut)]
        }
        animation.calculationMode = .linear
        animation.isRemovedOnCompletion = true
        animation.fillMode = .removed
        return animation
    }

    // MARK: - Teardown

    private func scheduleTeardown(after seconds: Double) {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.dismissAll() }
        }
        teardown = timer
        timer.resume()
    }

    private func cancelTeardown() {
        teardown?.cancel()
        teardown = nil
    }
}
