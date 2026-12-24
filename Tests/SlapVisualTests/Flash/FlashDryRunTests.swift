// FlashDryRunTests.swift — ScreenFlashController.dryRun() (the app's SLAPPER_FLASH_DRY_RUN=1): same opacity and
// rate limit as the real controller, and it never opens a window.
import AppKit
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

@Suite("ScreenFlashController.dryRun")
@MainActor
struct FlashDryRunTests {
    @Test("returns the on-screen opacity, drops a second flash inside the rate limit, opens no window")
    func dryRun() {
        let windowsBefore = NSApplication.shared.windows.count
        let c = ScreenFlashController.dryRun()
        c.userStrength = 0.6
        let intent = FlashIntent(strength: 1, tier: 8)
        let reduceMotion = OverlayScreens.reduceMotion
        let expected = ScreenFlashController.peakOpacity(for: intent, userStrength: 0.6, reduceMotion: reduceMotion)
        #expect(expected > 0)
        #expect(c.flash(intent) == expected)
        #expect(c.flash(intent) == 0)                       // immediately again: rate-limited
        #expect(c.flash(FlashIntent(strength: 0, tier: 8)) == 0)
        c.cancel()
        #expect(NSApplication.shared.windows.count == windowsBefore)
    }
}
