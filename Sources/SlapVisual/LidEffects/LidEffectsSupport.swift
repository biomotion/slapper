// LidEffectsSupport.swift — the seams of LidEffectsOverlay: where frames come
// from (DesktopCapture in the app; a synthetic snapshot in dry runs and tests), where they go (an overlay window,
// or nowhere in a dry run), and which display it is. Tests inject fakes, so they never need Screen Recording,
// never start ScreenCaptureKit and never open a window.
import AppKit
import CoreImage
import CoreVideo
import QuartzCore

/// The display the effect covers.
struct LidEffectsTarget {
    var displayID: CGDirectDisplayID
    /// Size in points (sets the perspective: 1400 pt).
    var pointSize: CGSize
    /// Backing scale (pixels per point).
    var backingScale: Double
    /// The NSScreen behind it (nil in dry runs and tests).
    var screen: NSScreen?

    @MainActor static func builtIn() -> LidEffectsTarget? {
        guard let screen = OverlayScreens.builtIn(), let id = OverlayScreens.displayID(of: screen) else { return nil }
        return LidEffectsTarget(displayID: id, pointSize: screen.frame.size,
                                backingScale: Double(screen.backingScaleFactor), screen: screen)
    }
}

/// Frames for the overlay. onFrame runs on the source's own queue; the buffer is valid during the call only.
protocol LidEffectsFrameSource: AnyObject {
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    /// Called on the source's queue when it stops on its own (not after stop()).
    var onStop: ((Error) -> Void)? { get set }
    /// Optional ahead-of-time work (display lookup); never starts frames.
    func prepare() async throws
    func start() async throws
    func stop() async
}

extension DesktopCapture: LidEffectsFrameSource {}

@MainActor
protocol LidEffectsPresenting: AnyObject {
    /// Shows `buffer` (IOSurface-backed) full screen; the first call orders the window front.
    func present(_ buffer: CVPixelBuffer)
    /// Orders the window out and drops the displayed frame.
    func hide()
    func close()
    /// Follows screen changes; false if the screen is gone.
    func refit() -> Bool
}

/// Everything the overlay needs from the system.
struct LidEffectsDependencies {
    /// Screen Recording preflight (never prompts).
    var isPermitted: () -> Bool
    var target: @MainActor () -> LidEffectsTarget?
    var makeSource: (LidEffectsTarget) -> LidEffectsFrameSource
    var makePresenter: @MainActor (LidEffectsTarget) -> LidEffectsPresenting
    /// Observe display sleep and screen-parameter changes (the live overlay only).
    var observesSystem: Bool

    static let live = LidEffectsDependencies(
        isPermitted: { ScreenCaptureAccess.isGranted },
        target: { LidEffectsTarget.builtIn() },
        makeSource: { DesktopCapture(displayID: $0.displayID, fps: LidEffectsOverlay.captureFPS,
                                     scale: LidEffectsOverlay.captureScale) },
        makePresenter: { target in
            if let screen = target.screen { return OverlayLidEffectsPresenter(screen: screen) }
            return DryRunLidEffectsPresenter()
        },
        observesSystem: true)

    /// SLAPPER_LIDFX_DRY_RUN: the real pipeline (Core Image on the GPU) on a synthetic snapshot of a 1470×956 pt
    /// display, nothing on screen, no Screen Recording needed.
    static let dryRun = LidEffectsDependencies(
        isPermitted: { true },
        target: { LidEffectsTarget(displayID: 0, pointSize: CGSize(width: 1470, height: 956), backingScale: 2,
                                   screen: nil) },
        makeSource: { target in
            SnapshotFrameSource(width: Int(target.pointSize.width * target.backingScale * LidEffectsOverlay.captureScale),
                                height: Int(target.pointSize.height * target.backingScale * LidEffectsOverlay.captureScale))
        },
        makePresenter: { _ in DryRunLidEffectsPresenter() },
        observesSystem: false)
}

// MARK: - Presenters

/// The live window: OverlayWindowController(role: .lidEffect) on the built-in display (.screenSaver level,
/// click-through, sharingType .none) with one image layer showing the composited IOSurface.
@MainActor
final class OverlayLidEffectsPresenter: LidEffectsPresenting {
    private let window: OverlayWindowController
    private let imageLayer = CALayer()
    /// Keeps the displayed buffer (and so its pooled IOSurface) alive while Core Animation shows it, and the one
    /// before it for one more frame (the window server may still be compositing it), so the pool never rewrites
    /// a surface that is on screen.
    private var displayed: CVPixelBuffer?
    private var previous: CVPixelBuffer?

    init(screen: NSScreen) {
        window = OverlayWindowController(role: .lidEffect, screen: screen, frame: nil)
        imageLayer.isOpaque = true
        imageLayer.contentsGravity = .resize
        imageLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        imageLayer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        window.contentLayer.addSublayer(imageLayer)
    }

    func present(_ buffer: CVPixelBuffer) {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = window.contentLayer.bounds
        imageLayer.contents = surface
        CATransaction.commit()
        previous = displayed
        displayed = buffer
        if !window.isVisible { window.show() }
    }

    func hide() {
        window.hide()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = nil
        CATransaction.commit()
        displayed = nil
        previous = nil
    }

    func close() {
        hide()
        window.close()
    }

    func refit() -> Bool {
        window.refit()
    }
}

/// Shows nothing; counts what would have been shown (dry runs and tests).
@MainActor
final class DryRunLidEffectsPresenter: LidEffectsPresenting {
    private(set) var presented = 0
    private(set) var hides = 0
    private(set) var closed = false
    private(set) var isShown = false
    private(set) var lastSize: CGSize?
    /// The last presented buffer (tests read its pixels).
    private(set) var lastBuffer: CVPixelBuffer?

    func present(_ buffer: CVPixelBuffer) {
        presented += 1
        isShown = true
        lastBuffer = buffer
        lastSize = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }

    func hide() {
        hides += 1
        isShown = false
        lastBuffer = nil
    }

    func close() {
        hide()
        closed = true
    }

    func refit() -> Bool { !closed }
}

// MARK: - Synthetic source

/// Emits one frame of the preview snapshot on every start(), like ScreenCaptureKit on a still desktop
/// (dry runs; tests use their own fakes).
final class SnapshotFrameSource: LidEffectsFrameSource, @unchecked Sendable {
    let width: Int
    let height: Int
    private let queue = DispatchQueue(label: "slapper.lidEffects.snapshot")
    private let lock = NSLock()
    private var _onFrame: ((CVPixelBuffer) -> Void)?
    private var _onStop: ((Error) -> Void)?
    private var running = false
    private var frame: CVPixelBuffer?

    init(width: Int, height: Int) {
        self.width = max(2, width)
        self.height = max(2, height)
    }

    var onFrame: ((CVPixelBuffer) -> Void)? {
        get { lock.withLock { _onFrame } }
        set { lock.withLock { _onFrame = newValue } }
    }

    var onStop: ((Error) -> Void)? {
        get { lock.withLock { _onStop } }
        set { lock.withLock { _onStop = newValue } }
    }

    func prepare() async throws {}

    func start() async throws {
        lock.withLock { running = true }
        queue.async {
            guard let buffer = self.snapshotBuffer() else { return }
            let handler: ((CVPixelBuffer) -> Void)? = self.lock.withLock { self.running ? self._onFrame : nil }
            handler?(buffer)
        }
    }

    func stop() async {
        lock.withLock { running = false }
    }

    private func snapshotBuffer() -> CVPixelBuffer? {
        if let frame { return frame }
        guard let image = LidPreviewSnapshot.make(width: width, height: height),
              let buffer = LidEffectsCompositor.makePixelBuffer(width: width, height: height) else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        try? LidEffectsCompositor.shared.render(CIImage(cgImage: image), to: buffer, colorSpace: space)
        if let space { CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate) }
        frame = buffer
        return buffer
    }
}
