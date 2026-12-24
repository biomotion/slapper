// OverlayWindowTests.swift — overlay roles, screen helpers and OverlayWindowController's window attributes.
// Windows are created but never ordered on screen (defer: true, show() is only called after close()), so the
// test run opens no visible window. Tests that need a display return early on a headless machine.
import AppKit
import Foundation
import Testing
@testable import SlapVisual

@MainActor
@Suite("Overlay roles and screens")
struct OverlayScreensTests {
    @Test("window levels: flash and lid effect at .screenSaver, motion cues at .statusBar + 1")
    func levels() {
        #expect(OverlayRole.flash.windowLevel == .screenSaver)
        #expect(OverlayRole.lidEffect.windowLevel == .screenSaver)
        #expect(OverlayRole.motionCues.windowLevel.rawValue == NSWindow.Level.statusBar.rawValue + 1)
        // Motion cues sit above the menu bar and status items but below the full-screen overlays (and menus).
        #expect(OverlayRole.motionCues.windowLevel > .mainMenu)
        #expect(OverlayRole.motionCues.windowLevel > .statusBar)
        #expect(OverlayRole.motionCues.windowLevel < .popUpMenu)
        #expect(OverlayRole.motionCues.windowLevel < OverlayRole.flash.windowLevel)
        #expect(OverlayRole.flash.windowLevel.rawValue == Int(CGWindowLevelForKey(.screenSaverWindow)))
        #expect(OverlayRole.allCases.count == 3)
    }

    @Test("built-in rule: built in, active and not mirrored")
    func builtInRule() {
        for builtin in [false, true] {
            for active in [false, true] {
                for mirrored in [false, true] {
                    #expect(OverlayScreens.isUsableBuiltIn(isBuiltin: builtin, isActive: active, isMirrored: mirrored)
                            == (builtin && active && !mirrored))
                }
            }
        }
    }

    @Test("all(): one screen per distinct frame, covering every NSScreen; builtIn() is really built in")
    func screens() throws {
        let all = OverlayScreens.all()
        let frames = all.map(\.frame)
        #expect(Set(frames.map { "\($0)" }).count == all.count)             // no two windows on one frame
        #expect(all.allSatisfy { NSScreen.screens.contains($0) })
        #expect(NSScreen.screens.allSatisfy { frames.contains($0.frame) })   // every display still covered
        for screen in all { #expect(OverlayScreens.displayID(of: screen) != nil) }
        if let builtIn = OverlayScreens.builtIn() {
            #expect(all.contains(builtIn))
            let id = try #require(OverlayScreens.displayID(of: builtIn))
            #expect(CGDisplayIsBuiltin(id) != 0)
            #expect(CGDisplayIsActive(id) != 0)
            #expect(CGDisplayIsInMirrorSet(id) == 0)
        }
        // Every usable built-in screen is found (at most one).
        let builtIns = NSScreen.screens.filter { s in
            OverlayScreens.displayID(of: s).map {
                CGDisplayIsBuiltin($0) != 0 && CGDisplayIsActive($0) != 0 && CGDisplayIsInMirrorSet($0) == 0
            } ?? false
        }
        #expect(builtIns.count <= 1)
        #expect((OverlayScreens.builtIn() != nil) == !builtIns.isEmpty)
    }

    @Test("distinct frames: mirrored displays collapse to one, preferring the active one")
    func distinctFrames() {
        let a = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let b = CGRect(x: -1470, y: 124, width: 1470, height: 956)
        let c = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
        #expect(OverlayScreens.distinctFrames([], active: []) == [])
        #expect(OverlayScreens.distinctFrames([a, b, c], active: [true, true, true]) == [0, 1, 2])
        // A hardware mirror pair (same frame): one window only.
        #expect(OverlayScreens.distinctFrames([a, a, b], active: [false, false, false]) == [0, 2])
        #expect(OverlayScreens.distinctFrames([a, a, b], active: [false, true, false]) == [1, 2])
        #expect(OverlayScreens.distinctFrames([b, a, a, a], active: [true, false, false, true]) == [0, 3])
        #expect(OverlayScreens.distinctFrames([a, a], active: []) == [0])        // missing flags = inactive
    }

    @Test("identifier: display UUID, stable and distinct per screen")
    func identifiers() {
        let all = NSScreen.screens
        let uuidShape = /^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/
        var seen = Set<String>()
        for screen in all {
            let id = OverlayScreens.identifier(of: screen)
            #expect(id.wholeMatch(of: uuidShape) != nil, "\(id)")
            #expect(OverlayScreens.identifier(of: screen) == id)
            if let displayID = OverlayScreens.displayID(of: screen) {
                #expect(OverlayScreens.identifier(ofDisplay: displayID) == id)
            }
            seen.insert(id)
        }
        #expect(seen.count == all.count)
        // An ID with no display behind it falls back to a readable placeholder.
        #expect(OverlayScreens.identifier(ofDisplay: 0x7fff_fff0) == "display-\(0x7fff_fff0)")
    }

    @Test("reduceMotion mirrors the accessibility setting")
    func reduceMotion() {
        #expect(OverlayScreens.reduceMotion == NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
}

@MainActor
@Suite("Overlay window frames")
struct OverlayFrameTests {
    let primary = CGRect(x: 0, y: 0, width: 1470, height: 956)
    let secondary = CGRect(x: 1470, y: -200, width: 2560, height: 1440)

    @Test("nil frame = the whole screen")
    func wholeScreen() {
        #expect(OverlayWindowController.windowFrame(local: nil, screenFrame: primary) == primary)
        #expect(OverlayWindowController.windowFrame(local: nil, screenFrame: secondary) == secondary)
    }

    @Test("frames are screen-local and follow the screen's origin")
    func screenLocal() {
        let band = CGRect(x: 18, y: 33, width: 200, height: 890)
        #expect(OverlayWindowController.windowFrame(local: band, screenFrame: primary) == band)
        #expect(OverlayWindowController.windowFrame(local: band, screenFrame: secondary)
                == CGRect(x: 1488, y: -167, width: 200, height: 890))
        // Negative sizes are standardized.
        #expect(OverlayWindowController.windowFrame(local: CGRect(x: 218, y: 923, width: -200, height: -890),
                                                    screenFrame: primary) == band)
    }

    @Test("clamped to the screen; off-screen or non-finite requests are empty")
    func clamping() {
        #expect(OverlayWindowController.windowFrame(local: CGRect(x: 1400, y: -10, width: 200, height: 100),
                                                    screenFrame: primary)
                == CGRect(x: 1400, y: 0, width: 70, height: 90))
        let offscreen = OverlayWindowController.windowFrame(local: CGRect(x: 5000, y: 0, width: 10, height: 10),
                                                            screenFrame: secondary)
        #expect(offscreen.isEmpty && offscreen.origin == secondary.origin)
        let nan = OverlayWindowController.windowFrame(local: CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10),
                                                      screenFrame: primary)
        #expect(nan.isEmpty)
        let inf = OverlayWindowController.windowFrame(local: CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 10),
                                                      screenFrame: primary)
        #expect(inf.isEmpty)
    }
}

@MainActor
@Suite("OverlayWindowController (never shown)")
struct OverlayWindowControllerTests {
    @Test("borderless, non-activating, click-through, transparent, every Space, not shareable")
    func attributes() {
        guard let screen = NSScreen.screens.first else { return }    // headless: nothing to check
        for role in OverlayRole.allCases {
            let w = OverlayWindowController(role: role, screen: screen)
            let p = w.panel
            #expect(w.role == role)
            #expect(p.styleMask.contains(.nonactivatingPanel))
            #expect(!p.styleMask.contains(.titled))
            #expect(!p.styleMask.contains(.resizable))
            #expect(p.styleMask.subtracting(.nonactivatingPanel).rawValue == NSWindow.StyleMask.borderless.rawValue)
            #expect(p.ignoresMouseEvents)
            #expect(!p.isOpaque)
            #expect(p.backgroundColor == .clear)
            #expect(!p.hasShadow)
            #expect(p.level == role.windowLevel)
            #expect(p.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle])
            #expect(p.sharingType == .none)
            #expect(!p.canBecomeKey)
            #expect(!p.canBecomeMain)
            #expect(!p.hidesOnDeactivate)
            #expect(!p.isReleasedWhenClosed)
            #expect(p.isExcludedFromWindowsMenu)
            #expect(p.animationBehavior == .none)
            #expect(!p.isMovable)
            #expect(p.frame == screen.frame)
            #expect(!w.isVisible)
            #expect(!p.isVisible)
            w.close()
        }
    }

    @Test("contentLayer is the hosted root layer, sized to the window, at the screen's scale")
    func contentLayer() {
        guard let screen = NSScreen.screens.first else { return }
        let w = OverlayWindowController(role: .flash, screen: screen)
        defer { w.close() }
        #expect(w.panel.contentView?.layer === w.contentLayer)
        #expect(w.panel.contentView?.wantsLayer == true)
        #expect(w.contentLayer.frame.size == screen.frame.size)
        #expect(w.contentLayer.contentsScale == screen.backingScaleFactor)
        #expect(w.contentLayer.backgroundColor == nil)
        #expect(!w.contentLayer.isOpaque)
        #expect(w.contentLayer === w.contentLayer)                  // the same layer every time
    }

    @Test("a custom frame is screen-local and refit keeps it")
    func customFrame() {
        guard let screen = NSScreen.screens.first else { return }
        let band = CGRect(x: 10, y: 20, width: 120, height: 300)
        let w = OverlayWindowController(role: .motionCues, screen: screen, frame: band)
        defer { w.close() }
        let expected = band.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY).intersection(screen.frame)
        #expect(w.panel.frame == expected)
        #expect(w.contentLayer.frame.size == expected.size)
        #expect(w.refit())
        #expect(w.panel.frame == expected)
        #expect(!w.isVisible)                                        // refit never orders the window in
        #expect(w.displayID == OverlayScreens.displayID(of: screen))
    }

    @Test("close is final: hidden, refit false, show is a no-op, idempotent")
    func closeIsFinal() {
        guard let screen = NSScreen.screens.first else { return }
        let w = OverlayWindowController(role: .lidEffect, screen: screen)
        w.contentLayer.add(CABasicAnimation(keyPath: "opacity"), forKey: "x")
        w.close()
        #expect(w.contentLayer.animationKeys() == nil)
        #expect(!w.isVisible)
        #expect(!w.refit())
        w.show()                                                     // closed → stays off screen
        #expect(!w.isVisible)
        #expect(!w.panel.isVisible)
        w.hide()
        w.close()
        #expect(!w.isVisible)
    }

    @Test("hide on a window that was never shown is harmless")
    func hideNeverShown() {
        guard let screen = NSScreen.screens.first else { return }
        let w = OverlayWindowController(role: .flash, screen: screen)
        w.hide()
        #expect(!w.isVisible)
        w.close()
    }
}
