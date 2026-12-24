// OverlayLiveTests.swift — OPT-IN window-server check, never visible.
//
// Run:  SLAPVISUAL_LIVE=1 swift test --filter OverlayLiveTests   (or make test with the variable exported)
// Skipped unless SLAPVISUAL_LIVE=1. Orders overlay windows on screen that draw nothing (a flash with peak 0,
// an empty motion-cues band), then reads CGWindowListCopyWindowInfo for this process to confirm what the window
// server actually applied: level, sharing state "none" (not capturable), frame; and that the flash windows are
// gone again after the envelope (no idle overlay windows).
import AppKit
import Foundation
import Testing
@testable import SlapVisual

private let liveEnabled = ProcessInfo.processInfo.environment["SLAPVISUAL_LIVE"] == "1"

/// On-screen windows owned by this process (window-server view).
private func ownOnScreenWindows() -> [[String: Any]] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let pid = Int(getpid())
    return info.filter { ($0[kCGWindowOwnerPID as String] as? Int) == pid }
}

private func number(_ window: [String: Any], _ key: CFString) -> Int? { window[key as String] as? Int }

private func bounds(_ window: [String: Any]) -> CGRect? {
    guard let dict = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: dict as CFDictionary)
}

/// While the session is locked the window server reports the desktop's windows scaled (the lock screen shows the
/// desktop zoomed out behind it), so sizes then only match up to one uniform factor.
private let sessionLocked =
    (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false

private func sameSize(_ actual: CGSize?, _ expected: CGSize) -> Bool {
    guard let actual else { return false }
    if actual == expected { return true }
    guard sessionLocked, expected.width > 0, expected.height > 0 else { return false }
    let sx = actual.width / expected.width, sy = actual.height / expected.height
    return abs(sx - sy) < 0.01 && sx > 0.5 && sx <= 1
}

@MainActor
@Suite("Overlay windows (live, invisible)", .serialized, .enabled(if: liveEnabled))
struct OverlayLiveTests {
    @Test("flash windows: one per screen at .screenSaver, not shareable, closed after the envelope")
    func flashWindows() async throws {
        let screens = OverlayScreens.all()
        try #require(!screens.isEmpty)
        #expect(ownOnScreenWindows().isEmpty)

        let presenter = OverlayFlashPresenter()
        #expect(presenter.present(peak: 0, envelope: .flash, builtInOnly: false))   // peak 0: draws nothing
        #expect(presenter.activeWindows.count == screens.count)
        let allVisible = presenter.activeWindows.allSatisfy { $0.isVisible }
        #expect(allVisible)
        try await Task.sleep(nanoseconds: 30_000_000)
        // The envelope animation survived the commit (it is added after the window is on screen): the layer has
        // been rendered (presentation() exists) and still carries the animation, which got a begin time.
        let layers = presenter.activeWindows.map(\.contentLayer)
        let animations = layers.map { $0.animation(forKey: OverlayFlashPresenter.animationKey) }
        print("flash animation per window:", zip(layers, animations).map { layer, animation in
            "attached=\(animation != nil) rendered=\(layer.presentation() != nil) "
                + "begin=\(animation.map { String(format: "%.3f", $0.beginTime) } ?? "-") now=\(String(format: "%.3f", CACurrentMediaTime()))"
        })
        #expect(animations.allSatisfy { $0 != nil })
        #expect(layers.allSatisfy { $0.presentation() != nil })

        let live = ownOnScreenWindows()
        print("live flash windows:", live.map { w in
            "#\(number(w, kCGWindowNumber) ?? -1) layer=\(number(w, kCGWindowLayer) ?? -1) "
                + "sharing=\(number(w, kCGWindowSharingState) ?? -1) bounds=\(bounds(w).map { "\($0)" } ?? "?")"
        })
        #expect(live.count == screens.count)
        for w in live {
            #expect(number(w, kCGWindowLayer) == Int(CGWindowLevelForKey(.screenSaverWindow)))
            #expect(number(w, kCGWindowSharingState) == Int(CGWindowSharingType.none.rawValue))
        }
        print("session locked:", sessionLocked)
        for screen in screens {
            #expect(live.contains { sameSize(bounds($0)?.size, screen.frame.size) }, "\(screen.frame)")
        }

        // Envelope 0.22 s + 0.05 s margin → the teardown timer closes every window.
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(presenter.activeWindows.isEmpty)
        let after = ownOnScreenWindows()
        print("windows after teardown:", after.count)
        #expect(after.isEmpty)
    }

    @Test("built-in only flashes just the built-in display")
    func builtInOnly() async throws {
        let presenter = OverlayFlashPresenter()
        let shown = presenter.present(peak: 0, envelope: .flash, builtInOnly: true)
        #expect(shown == (OverlayScreens.builtIn() != nil))
        if shown {
            try await Task.sleep(nanoseconds: 30_000_000)
            let live = ownOnScreenWindows()
            print("built-in only windows:", live.count, live.compactMap(bounds))
            #expect(live.count == 1)
            #expect(sameSize(live.first.flatMap(bounds)?.size, OverlayScreens.builtIn()?.frame.size ?? .zero))
        }
        presenter.dismissAll()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(ownOnScreenWindows().isEmpty)
    }

    @Test("motion-cues band: level .statusBar + 1, screen-local frame, hide/close remove it")
    func motionCuesBand() async throws {
        let screen = try #require(OverlayScreens.builtIn() ?? NSScreen.screens.first)
        let band = CGRect(x: 0, y: 40, width: 60, height: 400)
        let w = OverlayWindowController(role: .motionCues, screen: screen, frame: band)   // empty layer
        w.show()
        #expect(w.isVisible)
        try await Task.sleep(nanoseconds: 30_000_000)
        let live = ownOnScreenWindows()
        print("motion cues band:", live.map { "layer=\(number($0, kCGWindowLayer) ?? -1) "
            + "sharing=\(number($0, kCGWindowSharingState) ?? -1) bounds=\(bounds($0).map { "\($0)" } ?? "?")" })
        #expect(live.count == 1)
        #expect(live.first.flatMap { number($0, kCGWindowLayer) } == Int(CGWindowLevelForKey(.statusWindow)) + 1)
        #expect(live.first.flatMap { number($0, kCGWindowSharingState) } == 0)
        #expect(sameSize(live.first.flatMap(bounds)?.size, band.size))
        w.hide()
        #expect(!w.isVisible)
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(ownOnScreenWindows().isEmpty)
        w.show()
        #expect(w.isVisible)
        w.close()
        #expect(!w.isVisible)
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(ownOnScreenWindows().isEmpty)
    }
}
