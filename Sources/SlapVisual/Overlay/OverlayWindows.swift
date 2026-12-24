// OverlayWindows.swift — borderless, click-through overlay windows shared by the combo flash (A), Motion Cues (C)
// and Lid Effects (C). See docs/ARCHITECTURE.md §5.6.
//
// Every overlay: NSPanel (.borderless, .nonactivatingPanel), ignoresMouseEvents = true, isOpaque = false,
// backgroundColor .clear, hasShadow false, level per role, collectionBehavior [.canJoinAllSpaces,
// .fullScreenAuxiliary, .stationary, .ignoresCycle], sharingType = .none (never captured by our own
// ScreenCaptureKit stream). Windows exist only while their effect is visible (no idle windows): owners create a
// controller when the effect starts and close() it when the effect ends.
import AppKit
import ColorSync
import QuartzCore

public enum OverlayRole: String, Sendable, CaseIterable {
    /// Full-screen white flash (every screen, or the built-in only).
    case flash
    /// Two narrow edge bands on the built-in display.
    case motionCues
    /// Full-screen desktop fold on the built-in display.
    case lidEffect

    /// Window level: flash and lid effect above everything incl. full-screen apps (.screenSaver);
    /// motion cues just below (.statusBar + 1) so menus stay usable.
    @MainActor public var windowLevel: NSWindow.Level {
        switch self {
        case .flash, .lidEffect: return .screenSaver
        case .motionCues: return NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        }
    }
}

public enum OverlayScreens {
    /// The built-in display if it is active and not mirrored (CGDisplayIsBuiltin), else nil.
    /// Nil while the lid is closed (clamshell), the display sleeps, or it is part of a mirror set (an overlay on it
    /// would also appear on the projector/TV it mirrors).
    @MainActor public static func builtIn() -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let id = displayID(of: screen) else { return false }
            return isUsableBuiltIn(isBuiltin: CGDisplayIsBuiltin(id) != 0,
                                   isActive: CGDisplayIsActive(id) != 0,
                                   isMirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
    }

    /// Screens to draw full-screen overlays on: NSScreen.screens with one screen per distinct frame. Displays in a
    /// hardware mirror set share a frame and show the same window, so two windows there would stack their
    /// opacity (two 0.6 flashes composite to 0.84). Prefers the active display of such a group.
    @MainActor public static func all() -> [NSScreen] {
        let screens = NSScreen.screens
        let active = screens.map { (screen: NSScreen) -> Bool in
            guard let id = displayID(of: screen) else { return false }
            return CGDisplayIsActive(id) != 0
        }
        return distinctFrames(screens.map(\.frame), active: active).map { screens[$0] }
    }

    /// Stable identifier (CGDisplayCreateUUIDFromDisplayID) for logs and journals.
    /// Falls back to "display-<id>" when ColorSync has no UUID, "display-unknown" without a display number.
    @MainActor public static func identifier(of screen: NSScreen) -> String {
        guard let id = displayID(of: screen) else { return "display-unknown" }
        return identifier(ofDisplay: id)
    }

    /// NSWorkspace.shared.accessibilityDisplayShouldReduceMotion.
    @MainActor public static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// CGDirectDisplayID of an NSScreen ("NSScreenNumber"), e.g. for DesktopCapture(displayID:).
    @MainActor public static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// UUID string of a display (uppercase, 8-4-4-4-12), or "display-<id>" if ColorSync has none.
    public static func identifier(ofDisplay id: CGDirectDisplayID) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let string = CFUUIDCreateString(nil, uuid) else { return "display-\(id)" }
        return string as String
    }

    /// Pure: indices of the screens to keep, one per distinct frame, in order of first appearance; within a group
    /// the first active one wins, else the first.
    static func distinctFrames(_ frames: [CGRect], active: [Bool]) -> [Int] {
        var chosen: [Int] = []
        for (i, frame) in frames.enumerated() {
            if let j = chosen.firstIndex(where: { frames[$0] == frame }) {
                let isActive = i < active.count && active[i]
                let chosenActive = chosen[j] < active.count && active[chosen[j]]
                if isActive && !chosenActive { chosen[j] = i }
            } else {
                chosen.append(i)
            }
        }
        return chosen
    }

    /// Pure rule behind builtIn().
    static func isUsableBuiltIn(isBuiltin: Bool, isActive: Bool, isMirrored: Bool) -> Bool {
        isBuiltin && isActive && !isMirrored
    }
}

/// One overlay window on one screen with a layer-backed content view.
@MainActor
public final class OverlayWindowController {
    public let role: OverlayRole

    /// Display the window belongs to (nil only if the NSScreen had no display number).
    let displayID: CGDirectDisplayID?
    /// Screen-local frame requested by the owner (nil = whole screen).
    let localFrame: CGRect?
    let panel: OverlayPanel
    private let hostView: NSView
    private let rootLayer: CALayer
    private var screen: NSScreen
    private var closed = false

    /// `frame` nil = the whole screen. Otherwise points relative to the screen's bottom-left corner (screen-local,
    /// so it survives arrangement changes), clamped to the screen so an overlay never spills onto a neighbour.
    public init(role: OverlayRole, screen: NSScreen, frame: CGRect? = nil) {
        self.role = role
        self.screen = screen
        displayID = OverlayScreens.displayID(of: screen)
        localFrame = frame

        let rect = Self.windowFrame(local: frame, screenFrame: screen.frame)
        // defer: true — no window-server window until the first show().
        panel = OverlayPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.level = role.windowLevel
        panel.collectionBehavior = Self.collectionBehavior
        panel.sharingType = .none
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.isExcludedFromWindowsMenu = true
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.tabbingMode = .disallowed

        // Layer-hosting view: we own the root layer, AppKit never redraws or restyles it.
        rootLayer = CALayer()
        rootLayer.isOpaque = false
        rootLayer.backgroundColor = nil
        rootLayer.contentsScale = screen.backingScaleFactor
        rootLayer.actions = Self.disabledGeometryActions
        hostView = NSView(frame: CGRect(origin: .zero, size: rect.size))
        hostView.autoresizingMask = [.width, .height]
        hostView.layer = rootLayer
        hostView.wantsLayer = true
        hostView.setAccessibilityElement(false)
        panel.contentView = hostView
        syncLayerGeometry()
    }

    /// Root layer to draw into (CALayer tree; Metal/CI renderers attach a sublayer).
    public var contentLayer: CALayer { rootLayer }

    public var isVisible: Bool { !closed && panel.isVisible }

    /// orderFrontRegardless without activating the app. No-op after close() or when the screen is gone.
    public func show() {
        guard !closed, refit() else { return }
        panel.sharingType = .none
        panel.orderFrontRegardless()
    }

    public func hide() {
        guard !closed else { return }
        panel.orderOut(nil)
    }

    /// Follows screen changes (resolution, arrangement); returns false if the screen is gone.
    /// A window whose screen disappeared is ordered out (AppKit would otherwise move it to another display).
    @discardableResult
    public func refit() -> Bool {
        guard !closed else { return false }
        guard let current = currentScreen() else {
            panel.orderOut(nil)
            return false
        }
        screen = current
        let rect = Self.windowFrame(local: localFrame, screenFrame: current.frame)
        if panel.frame != rect { panel.setFrame(rect, display: false) }
        syncLayerGeometry()
        return true
    }

    /// Closes the window for good.
    public func close() {
        guard !closed else { return }
        closed = true
        rootLayer.removeAllAnimations()
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - Internals

    static let collectionBehavior: NSWindow.CollectionBehavior =
        [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    private static let disabledGeometryActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contentsScale": NSNull(),
    ]

    /// Pure: global window frame for a screen-local request (nil = whole screen), clamped to the screen.
    /// Non-finite or fully off-screen requests give an empty rect at the screen origin.
    static func windowFrame(local: CGRect?, screenFrame: CGRect) -> CGRect {
        guard let local else { return screenFrame }
        let values = [local.origin.x, local.origin.y, local.size.width, local.size.height]
        guard values.allSatisfy(\.isFinite) else { return CGRect(origin: screenFrame.origin, size: .zero) }
        let global = local.standardized.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY)
        let clamped = global.intersection(screenFrame)
        guard !clamped.isNull, !clamped.isEmpty else { return CGRect(origin: screenFrame.origin, size: .zero) }
        return clamped
    }

    private func currentScreen() -> NSScreen? {
        guard let displayID else { return NSScreen.screens.contains(screen) ? screen : nil }
        return NSScreen.screens.first { OverlayScreens.displayID(of: $0) == displayID }
    }

    private func syncLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rootLayer.frame = hostView.bounds
        rootLayer.contentsScale = screen.backingScaleFactor
        CATransaction.commit()
    }
}

/// Never key or main, never constrained below the menu bar (the flash covers the whole screen).
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}
