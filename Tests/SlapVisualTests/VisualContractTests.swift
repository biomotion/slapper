// VisualContractTests.swift — compile-time signatures of the SlapVisual API (closures never run: the bodies
// are stubs) plus the photosensitivity constants that are part of the contract. Rendering tests added by the
// implementers must stay offscreen (no visible windows during `make test`).
import AppKit
import Foundation
import Testing
import SlapCore
import SlapVisual

@MainActor
@Suite("SlapVisual contract")
struct VisualContractTests {
    @Test("stubbed visual APIs keep their signatures")
    func signatures() {
        _ = { (r: OverlayRole) -> NSWindow.Level in r.windowLevel }
        _ = { () -> (NSScreen?, [NSScreen], Bool) in (OverlayScreens.builtIn(), OverlayScreens.all(), OverlayScreens.reduceMotion) }
        _ = { (s: NSScreen) -> String in OverlayScreens.identifier(of: s) }
        _ = { (s: NSScreen) -> OverlayWindowController in OverlayWindowController(role: .flash, screen: s, frame: nil) }
        _ = { (w: OverlayWindowController) -> (CALayer, Bool, Bool) in
            w.show(); w.hide(); w.close(); return (w.contentLayer, w.isVisible, w.refit())
        }
        _ = { () -> ScreenFlashController in ScreenFlashController() }
        _ = { (f: ScreenFlashController, i: FlashIntent) -> Double in
            f.userStrength = 0.5; f.builtInOnly = false; f.cancel(); return f.flash(i)
        }
        _ = { (i: FlashIntent) -> Double in ScreenFlashController.peakOpacity(for: i, userStrength: 1, reduceMotion: false) }
        _ = { (s: MotionCuesSettings, f: MotionCueFrame) -> (Bool, Bool, CGImage?) in
            let o = MotionCuesOverlay(settings: s)
            o.apply(s); o.push(f); o.stop()
            return (o.start(), o.isRunning, MotionCuesOverlay.sprite(for: .lava, diameter: 42, scale: 2))
        }
        _ = { (f: LidEffectFrame, l: CALayer) async throws -> Bool in
            let o = LidEffectsOverlay()
            try await o.prepare(); o.render(f); o.renderPreview(f, into: l); o.tearDown()
            return o.isCapturing
        }
        _ = { () -> (Bool, Bool) in ScreenCaptureAccess.openSystemSettings(); return (ScreenCaptureAccess.isGranted, ScreenCaptureAccess.request()) }
        _ = { () async throws -> DesktopCapture in
            let c = DesktopCapture(displayID: 1, fps: 4, scale: 0.5)
            c.onFrame = { _ in }; c.setFrameRate(2); try await c.start(); await c.stop()
            return c
        }
    }

    @Test("photosensitivity limits are part of the contract")
    func flashLimits() {
        #expect(ScreenFlashController.minInterval >= 1.0 / 3.0)
        #expect(ScreenFlashController.maxOpacity <= 0.6)
        #expect(ScreenFlashController.reduceMotionOpacity <= 0.15)
    }
}
