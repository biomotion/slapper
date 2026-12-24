// LidEffectsOverlay.swift — renders LidEffectFrame over a live capture of the built-in display while the lid closes
//: the captured frame gets a perspective rotateX around the bottom edge, a top
// feather mask, three masked blur layers (CIGaussianBlur on a Metal-backed CIContext, IOSurface in and out) and the
// corner/top shade (LidEffectsCompositor), drawn into a CALayer of a .screenSaver-level, click-through overlay.
// Needs Screen Recording. Frames are processed in memory and dropped frame by frame; nothing is written to disk.
// The overlay window is excluded from the capture (sharingType .none + SCContentFilter excluding our windows), so
// the effect never captures itself.
// Capture runs only while LidEffectModel.isVisible (frame.progress > 0); it stops when the lid reopens above the
// engage angle, when the display sleeps or the built-in display goes away, or when the caller stops rendering
// (Motion Cues active: the coordinator sends .hidden / calls tearDown). Screen Recording is only ever checked with
// the preflight here; the prompt (ScreenCaptureAccess.request) belongs to the user's click in settings.
import AppKit
import CoreImage
import SlapCore

public enum LidEffectsError: Error, Equatable {
    case screenRecordingDenied
    case noBuiltInDisplay
    case captureFailed(String)
}

@MainActor
public final class LidEffectsOverlay {
    /// Capture rate while folding (the fold itself animates at the caller's render rate on the last frame).
    nonisolated public static let captureFPS: Double = 30
    /// Native resolution: the overlay starts as a pixel copy of the desktop, so it appears seamlessly.
    nonisolated public static let captureScale: Double = 1
    /// After a failed capture start, wait this long before trying again (render() comes at 30–60 Hz).
    nonisolated public static let retryInterval: Double = 2
    /// Screen width (points) the preview is a miniature of when no built-in display is known (13" Air).
    nonisolated public static let referencePointWidth: Double = 1470
    /// Longest side of the preview image in pixels.
    nonisolated public static let previewMaxPixels: Double = 2048

    /// Decision lines for the app log ("lid effects shown", "capture failed: …"); never pixel data.
    public var log: ((String) -> Void)?
    /// Why the last prepare() or capture start failed (nil after a successful prepare()).
    public private(set) var lastError: LidEffectsError?
    /// Picture the settings preview folds instead of the built-in drawing (aspect-filled).
    public var previewSnapshot: CGImage? {
        didSet { previewCache = nil }
    }

    let dependencies: LidEffectsDependencies
    let renderer: LidEffectsRenderer
    private(set) var target: LidEffectsTarget?
    private(set) var source: LidEffectsFrameSource?
    private(set) var presenter: LidEffectsPresenting?

    /// Bumped on every hide: outputs rendered for an older generation are never shown.
    private var generation = 0
    /// Bumped on prepare/tearDown: async capture results of an older epoch are discarded.
    private var epoch = 0
    private var wantsCapture = false
    private var captureRunning = false
    private var captureTask: Task<Void, Never>?
    private var retryAt: Double?
    private var displayAsleep = false
    private var shown = false
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    private struct PreviewCache {
        var width: Int
        var height: Int
        var sharp: CIImage
        var group: CIImage?
        var colorSpace: CGColorSpace
        var pointWidth: Double
    }
    private var previewCache: PreviewCache?

    public convenience init() {
        self.init(dependencies: .live)
    }

    init(dependencies: LidEffectsDependencies, compositor: LidEffectsCompositor = .shared) {
        self.dependencies = dependencies
        renderer = LidEffectsRenderer(compositor: compositor)
        renderer.onOutput = { [weak self] buffer, generation in
            self?.present(buffer, generation: generation)
        }
    }

    /// The real pipeline (Core Image on the GPU) on a synthetic snapshot: no Screen Recording, no window, no
    /// ScreenCaptureKit. For silent automated checks (the app's SLAPPER_LIDFX_DRY_RUN=1).
    public static func dryRun() -> LidEffectsOverlay {
        LidEffectsOverlay(dependencies: .dryRun)
    }

    /// The built-in drawing the settings preview folds (sRGB).
    public static func previewSnapshotImage(width: Int, height: Int) -> CGImage? {
        LidPreviewSnapshot.make(width: width, height: height)
    }

    public var isPrepared: Bool { source != nil }

    /// The overlay window is up (a composited frame is on screen).
    public var isShowing: Bool { shown }

    // MARK: - Live

    /// Prepares the capture stream and window (no frames yet). Throws if Screen Recording is missing.
    public func prepare() async throws {
        lastError = nil
        guard dependencies.isPermitted() else { throw fail(.screenRecordingDenied) }
        guard let target = dependencies.target() else { throw fail(.noBuiltInDisplay) }
        tearDown()                                          // a second prepare starts over
        let myEpoch = epoch
        let source = dependencies.makeSource(target)
        do {
            try await source.prepare()
        } catch {
            throw fail(Self.map(error))
        }
        guard myEpoch == epoch else { throw fail(.captureFailed("torn down while preparing")) }

        self.target = target
        self.source = source
        renderer.pointWidth = Double(target.pointSize.width)
        source.onFrame = { [renderer] buffer in renderer.ingest(buffer) }
        source.onStop = { [weak self] error in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.captureInterrupted(error) } }
        }
        presenter = dependencies.makePresenter(target)
        if dependencies.observesSystem { installObservers() }
        log?("lid effects prepared display=\(target.displayID) size=\(Int(target.pointSize.width))x\(Int(target.pointSize.height))pt")
    }

    /// Draws `frame`; hides the window and pauses capture when frame.progress == 0.
    public func render(_ frame: LidEffectFrame) {
        guard source != nil else { return }
        guard !displayAsleep, frame.progress.isFinite, frame.progress > 0 else {
            pause()
            return
        }
        wantsCapture = true
        renderer.update(frame, generation: generation)
        reconcileCapture()
    }

    /// Stops capture and closes the window.
    public func tearDown() {
        let wasPrepared = source != nil
        epoch += 1
        generation += 1
        wantsCapture = false
        renderer.clear()
        presenter?.close()
        presenter = nil
        shown = false
        removeObservers()
        if let source {
            source.onFrame = nil
            source.onStop = nil
            if captureRunning || captureTask != nil {
                Task { await source.stop() }
            }
        }
        source = nil
        target = nil
        captureTask = nil
        captureRunning = false
        retryAt = nil
        displayAsleep = false
        if wasPrepared { log?("lid effects torn down") }
    }

    /// The capture stream is running, or starting for a visible frame.
    public var isCapturing: Bool {
        captureRunning || (wantsCapture && captureTask != nil)
    }

    /// Tests: waits until no capture start/stop is in flight.
    func waitForCaptureIdle() async {
        while let task = captureTask { await task.value }
    }

    // MARK: - Preview

    /// Settings preview (Lid Effects page): renders on a static snapshot inside `layer` instead of the screen.
    /// No capture, no permission, no window; frame.progress 0 shows the snapshot as is.
    public func renderPreview(_ frame: LidEffectFrame, into layer: CALayer) {
        let scale = max(1, Double(layer.contentsScale))
        var w = Double(layer.bounds.width) * scale, h = Double(layer.bounds.height) * scale
        guard w.isFinite, h.isFinite, w >= 8, h >= 8 else {
            layer.contents = nil
            return
        }
        let longest = max(w, h)
        if longest > Self.previewMaxPixels {
            w *= Self.previewMaxPixels / longest
            h *= Self.previewMaxPixels / longest
        }
        guard let cache = previewSource(width: Int(w.rounded()), height: Int(h.rounded())) else { return }
        let perspective = LidEffectsGeometry.perspectivePixels(pixelWidth: Double(cache.width),
                                                               pointWidth: cache.pointWidth)
        let image = LidEffectsCompositor.compose(sharp: cache.sharp, blurGroup: cache.group, frame: frame,
                                                 perspective: perspective)
        guard let cgImage = renderer.compositor.makeCGImage(image, colorSpace: cache.colorSpace) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsGravity = .resize
        layer.contents = cgImage
        CATransaction.commit()
    }

    private func previewSource(width: Int, height: Int) -> PreviewCache? {
        if let cache = previewCache, cache.width == width, cache.height == height { return cache }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let sharp = previewSharpImage(width: width, height: height) else { return nil }
        let groupImage = LidEffectsCompositor.blurGroup(of: sharp, layers: LidEffectModel.blurLayers)
        // Blur once per size (slider drags only composite).
        let group = renderer.compositor.makeCGImage(groupImage, colorSpace: space).map { CIImage(cgImage: $0) }
        let pointWidth = target?.pointSize.width ?? dependencies.target()?.pointSize.width
            ?? CGFloat(Self.referencePointWidth)
        let cache = PreviewCache(width: width, height: height, sharp: sharp, group: group, colorSpace: space,
                                 pointWidth: Double(pointWidth))
        previewCache = cache
        return cache
    }

    private func previewSharpImage(width: Int, height: Int) -> CIImage? {
        if let custom = previewSnapshot, custom.width > 0, custom.height > 0 {
            let image = CIImage(cgImage: custom)
            let k = max(Double(width) / Double(custom.width), Double(height) / Double(custom.height))
            let scaled = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            let dx = (Double(scaled.extent.width) - Double(width)) / 2
            let dy = (Double(scaled.extent.height) - Double(height)) / 2
            return scaled.transformed(by: CGAffineTransform(translationX: -dx, y: -dy))
                .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return LidPreviewSnapshot.make(width: width, height: height).map { CIImage(cgImage: $0) }
    }

    // MARK: - Internals

    private func present(_ buffer: CVPixelBuffer, generation: Int) {
        guard generation == self.generation, wantsCapture, let presenter else { return }
        presenter.present(buffer)
        if !shown {
            shown = true
            log?("lid effects shown \(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))")
        }
    }

    /// Hidden frame, display asleep or gone: window out, buffers released, capture stopped.
    private func pause() {
        guard wantsCapture || shown else {
            reconcileCapture()
            return
        }
        wantsCapture = false
        generation += 1
        renderer.clear()
        presenter?.hide()
        if shown { log?("lid effects hidden") }
        shown = false
        retryAt = nil                                       // the next fold may try again right away
        reconcileCapture()
    }

    /// One capture transition at a time; each one re-checks what is wanted when it finishes.
    private func reconcileCapture() {
        guard captureTask == nil, let source else { return }
        let epoch = self.epoch
        if wantsCapture, !captureRunning {
            if let retryAt, ProcessInfo.processInfo.systemUptime < retryAt { return }
            captureTask = Task { [weak self] in
                var failure: Error?
                do { try await source.start() } catch { failure = error }
                self?.captureStartFinished(epoch: epoch, source: source, error: failure)
            }
        } else if !wantsCapture, captureRunning {
            captureTask = Task { [weak self] in
                await source.stop()
                self?.captureStopFinished(epoch: epoch)
            }
        }
    }

    private func captureStartFinished(epoch: Int, source: LidEffectsFrameSource, error: Error?) {
        guard epoch == self.epoch else {
            if error == nil { Task { await source.stop() } }   // torn down meanwhile
            return
        }
        captureTask = nil
        if let error {
            captureRunning = false
            retryAt = ProcessInfo.processInfo.systemUptime + Self.retryInterval
            let mapped = Self.map(error)
            lastError = mapped
            log?("lid effects capture failed: \(Self.describe(mapped))")
        } else {
            captureRunning = true
            log?("lid effects capture started fps=\(Int(Self.captureFPS))")
        }
        reconcileCapture()
    }

    private func captureStopFinished(epoch: Int) {
        guard epoch == self.epoch else { return }
        captureTask = nil
        captureRunning = false
        log?("lid effects capture stopped")
        reconcileCapture()
    }

    /// The system stopped the stream (display gone, permission revoked): hide, retry later if still folding.
    private func captureInterrupted(_ error: Error) {
        guard source != nil, captureRunning else { return }
        captureRunning = false
        let mapped = Self.map(error)
        lastError = mapped
        retryAt = ProcessInfo.processInfo.systemUptime + Self.retryInterval
        generation += 1
        renderer.clear()
        presenter?.hide()
        shown = false
        log?("lid effects capture interrupted: \(Self.describe(mapped))")
    }

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        let sleep = workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil,
                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaySleepChanged(asleep: true) }
        }
        let wake = workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil,
                                         queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaySleepChanged(asleep: false) }
        }
        let screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                             object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        observers = [(workspace, sleep), (workspace, wake), (NotificationCenter.default, screens)]
    }

    private func removeObservers() {
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
    }

    func displaySleepChanged(asleep: Bool) {
        guard source != nil else { return }
        displayAsleep = asleep
        if asleep {
            log?("lid effects paused (display asleep)")
            pause()
        }
    }

    func screensChanged() {
        guard source != nil else { return }
        (source as? DesktopCapture)?.invalidate()
        previewCache = nil
        guard let current = dependencies.target(), current.displayID == target?.displayID,
              presenter?.refit() ?? false else {
            lastError = .noBuiltInDisplay
            log?("lid effects paused (built-in display unavailable)")
            pause()
            return
        }
        target = current
        renderer.pointWidth = Double(current.pointSize.width)
    }

    private func fail(_ error: LidEffectsError) -> LidEffectsError {
        lastError = error
        log?("lid effects unavailable: \(Self.describe(error))")
        return error
    }

    static func map(_ error: Error) -> LidEffectsError {
        switch error {
        case let e as LidEffectsError: return e
        case DesktopCaptureError.screenRecordingDenied: return .screenRecordingDenied
        case DesktopCaptureError.displayNotFound: return .noBuiltInDisplay
        case DesktopCaptureError.streamFailed(let message): return .captureFailed(message)
        default: return .captureFailed(String(describing: error))
        }
    }

    static func describe(_ error: LidEffectsError) -> String {
        switch error {
        case .screenRecordingDenied: return "screen recording not granted"
        case .noBuiltInDisplay: return "no built-in display"
        case .captureFailed(let message): return "capture failed (\(message))"
        }
    }
}
