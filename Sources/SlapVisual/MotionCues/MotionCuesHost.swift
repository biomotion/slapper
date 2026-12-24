// MotionCuesHost.swift — everything MotionCuesOverlay needs from the system, behind one seam so its logic runs in
// tests without windows, display links, screen capture or permission checks:
//   the built-in display (OverlayScreens.builtIn: active, unmirrored), band windows (OverlayWindowController,
//   role .motionCues: click-through, all Spaces, full-screen auxiliary, not capturable), an NSView display link
//   (macOS 14+) that can pause (0 fps), the Simple look's DesktopCapture sampler, the Screen Recording grant
//   (ScreenCaptureAccess.isGranted, a preflight that never prompts), Reduce Motion, and change notifications.
import AppKit
import QuartzCore
import SlapCore

/// The display the bands live on.
struct MotionCuesDisplay: Equatable {
    var displayID: CGDirectDisplayID
    /// Size in points.
    var size: CGSize
    var backingScale: CGFloat
}

/// One band window.
@MainActor
protocol MotionCuesBandSurface: AnyObject {
    /// Layer to draw into (the window's content layer).
    var contentLayer: CALayer { get }
    /// Screen-local frame the band was created with.
    var frame: CGRect { get }
    func show()
    func close()
    /// Follows a screen arrangement change; false when the screen is gone.
    func refit() -> Bool
}

/// Display-refresh callback that can pause (0 fps).
@MainActor
protocol MotionCuesTicking: AnyObject {
    var isPaused: Bool { get set }
    func invalidate()
}

@MainActor
protocol MotionCuesHosting: AnyObject {
    func builtInDisplay() -> MotionCuesDisplay?
    func makeBand(on display: MotionCuesDisplay, frame: CGRect) -> MotionCuesBandSurface?
    /// Created paused; `onTick` gets the refresh interval in seconds.
    func makeTicker(for band: MotionCuesBandSurface, onTick: @escaping (Double) -> Void) -> MotionCuesTicking?
    func makeBackdropSampler() -> MotionCuesBackdropSampling
    var screenRecordingGranted: Bool { get }
    var reduceMotion: Bool { get }
    func startObserving(screensChanged: @escaping () -> Void, reduceMotionChanged: @escaping () -> Void)
    func stopObserving()
}

// MARK: - System implementation

@MainActor
final class SystemMotionCuesHost: MotionCuesHosting {
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    func builtInDisplay() -> MotionCuesDisplay? {
        guard let screen = OverlayScreens.builtIn(), let id = OverlayScreens.displayID(of: screen) else { return nil }
        return MotionCuesDisplay(displayID: id, size: screen.frame.size, backingScale: screen.backingScaleFactor)
    }

    func makeBand(on display: MotionCuesDisplay, frame: CGRect) -> MotionCuesBandSurface? {
        guard let screen = NSScreen.screens.first(where: { OverlayScreens.displayID(of: $0) == display.displayID })
        else { return nil }
        return MotionCuesWindowBand(window: OverlayWindowController(role: .motionCues, screen: screen, frame: frame),
                                  frame: frame)
    }

    func makeTicker(for band: MotionCuesBandSurface, onTick: @escaping (Double) -> Void) -> MotionCuesTicking? {
        guard let view = (band as? MotionCuesWindowBand)?.window.panel.contentView else { return nil }
        return MotionCuesDisplayLink(view: view, onTick: onTick)
    }

    func makeBackdropSampler() -> MotionCuesBackdropSampling { MotionCuesDesktopSampler() }

    var screenRecordingGranted: Bool { ScreenCaptureAccess.isGranted }

    var reduceMotion: Bool { OverlayScreens.reduceMotion }

    func startObserving(screensChanged: @escaping () -> Void, reduceMotionChanged: @escaping () -> Void) {
        stopObserving()
        let app = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { screensChanged() } }
        let workspace = NSWorkspace.shared.notificationCenter
        let access = workspace.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { reduceMotionChanged() } }
        observers = [(NotificationCenter.default, app), (workspace, access)]
    }

    func stopObserving() {
        for o in observers { o.center.removeObserver(o.token) }
        observers.removeAll()
    }
}

/// A band backed by an overlay window (created with defer: true; nothing reaches the screen before show()).
@MainActor
final class MotionCuesWindowBand: MotionCuesBandSurface {
    let window: OverlayWindowController
    let frame: CGRect

    init(window: OverlayWindowController, frame: CGRect) {
        self.window = window
        self.frame = frame
    }

    var contentLayer: CALayer { window.contentLayer }
    func show() { window.show() }
    func close() { window.close() }
    func refit() -> Bool { window.refit() }
}

/// NSView.displayLink (macOS 14+, follows the window's display), capped at 60 Hz. The link retains its target,
/// so it fires through a proxy that holds the ticker weakly; invalidate() removes it from the run loop.
@MainActor
final class MotionCuesDisplayLink: MotionCuesTicking {
    private final class Proxy: NSObject {
        weak var owner: MotionCuesDisplayLink?
        @objc func fire(_ link: CADisplayLink) {
            let timestamp = link.timestamp
            let nominal = link.duration
            MainActor.assumeIsolated { owner?.fired(timestamp: timestamp, nominal: nominal) }
        }
    }

    private let proxy = Proxy()
    private var link: CADisplayLink?
    private var lastTimestamp: CFTimeInterval?
    private let onTick: (Double) -> Void

    init(view: NSView, onTick: @escaping (Double) -> Void) {
        self.onTick = onTick
        let link = view.displayLink(target: proxy, selector: #selector(Proxy.fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
        proxy.owner = self
    }

    var isPaused: Bool {
        get { link?.isPaused ?? true }
        set {
            guard let link, link.isPaused != newValue else { return }
            if !newValue { lastTimestamp = nil }       // first refresh after a pause gets the nominal interval
            link.isPaused = newValue
        }
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }

    private func fired(timestamp: CFTimeInterval, nominal: CFTimeInterval) {
        let dt = lastTimestamp.map { timestamp - $0 } ?? (nominal > 0 ? nominal : 1.0 / 60)
        lastTimestamp = timestamp
        onTick(dt)
    }
}
