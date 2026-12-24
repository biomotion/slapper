// MotionCuesOverlay.swift — draws MotionCueModel frames in two click-through edge bands on the active,
// unmirrored built-in display, across Spaces and full-screen apps (OverlayWindowController, role .motionCues).
//
// Looks: Lava (warm radial gradient + outer glow), Ice (cool blue sphere + crystalline highlight), Beacon
// (golden lens + beam rotated to MotionCueFrame.heading), Simple (white dot whose colour is chosen against the
// luminance of the content behind it — sampled through DesktopCapture at ≤ 4 fps, so Simple alone needs
// Screen Recording). CALayer sprites (pre-rendered CGImages per look and size), driven by an NSView
// displayLink (macOS 14+) that drops to 0 fps while the model is idle. Reduce Motion → static, dimmed dots.
// Our own colours and drawings — nothing copied from SlapMac.
//
// Frames come in two ways (both may be used):
//   push(frame) — the newest frame is drawn on the next display refresh; older ones are dropped. A frame equal
//                 to the one on screen does not wake the display link.
//   frameProvider — called once per refresh with the refresh interval (the coordinator steps its MotionCueModel
//                 there, in sync with the display); wake() restarts the link after the model became active.
// After idleRefreshesBeforePause refreshes without a change the display link pauses (0 fps) until the next
// different push() or wake(). Windows exist only between start() and stop().
import AppKit
import QuartzCore
import SlapCore

@MainActor
public final class MotionCuesOverlay {
    /// Opacity factor of the static dots under Reduce Motion.
    public static let reduceMotionDim: Double = 0.5
    /// Refreshes without a new frame before the display link pauses.
    static let idleRefreshesBeforePause = 3
    /// Longest interval handed to frameProvider (after a pause, a stall or a display change).
    static let maxRefreshInterval: Double = 0.1

    /// Pull source: called once per display refresh with the interval (s, ≤ 0.1); the result is drawn.
    public var frameProvider: ((Double) -> MotionCueFrame)?
    /// Simple look: the capture failed (description). The dots fall back to white with a dark halo.
    public var onBackdropFailure: ((String) -> Void)?
    /// Simple look: the backdrop is being sampled (false while the look is another one or capture failed).
    public private(set) var isSamplingBackdrop = false

    private let host: MotionCuesHosting
    private var settings: MotionCuesSettings
    private var running = false
    private(set) var display: MotionCuesDisplay?
    private(set) var geometry: MotionCueBandGeometry?
    private(set) var sprites: MotionCueSpriteSet?
    private(set) var bands: [(surface: MotionCuesBandSurface, renderer: MotionCueBandRenderer)] = []
    private(set) var ticker: MotionCuesTicking?
    private(set) var sampler: MotionCuesBackdropSampling?
    private(set) var backdrop: MotionCueBackdrop?
    private(set) var reduceMotion = false
    private var latest: MotionCueFrame?
    private(set) var drawn: MotionCueFrame?
    /// Reduce Motion: dot positions frozen when it took effect.
    private var frozen: MotionCueFrame?
    private var idleRefreshes = 0
    /// Counters for tests and the debug page.
    private(set) var refreshCount = 0
    private(set) var drawCount = 0

    public init(settings: MotionCuesSettings) {
        self.settings = settings
        host = SystemMotionCuesHost()
    }

    /// Test seam: fake displays, windows, display link, sampler and system flags.
    init(settings: MotionCuesSettings, host: MotionCuesHosting) {
        self.settings = settings
        self.host = host
    }

    public func apply(_ settings: MotionCuesSettings) {
        let old = self.settings
        self.settings = settings
        guard running else { return }
        let spritesChanged = old.look != settings.look || Self.diameter(old) != Self.diameter(settings)
        if spritesChanged { rebuildSprites() }
        if spritesChanged || Self.layout(old) != Self.layout(settings) || bands.isEmpty {
            buildBands()
        }
        updateSampler()
        redraw()
        if !reduceMotion { resume() }        // pauses itself again after a few unchanged refreshes
    }

    /// Creates the band windows and starts the display link. False if there is no usable built-in display or
    /// (look == .simple) Screen Recording is not granted — the caller shows why.
    @discardableResult
    public func start() -> Bool {
        if running { return true }
        guard let display = host.builtInDisplay() else { return false }
        if settings.look == .simple, !host.screenRecordingGranted { return false }
        running = true
        self.display = display
        reduceMotion = host.reduceMotion
        rebuildSprites()
        buildBands()
        updateSampler()
        host.startObserving(screensChanged: { [weak self] in self?.screenParametersChanged() },
                            reduceMotionChanged: { [weak self] in self?.reduceMotionChanged() })
        if latest == nil, let frameProvider { latest = frameProvider(0) }
        redraw()
        if !reduceMotion { resume() }
        return true
    }

    public func stop() {
        guard running else { return }
        running = false
        host.stopObserving()
        stopSampler()
        closeBands()
        display = nil
        geometry = nil
        drawn = nil
        frozen = nil
        idleRefreshes = 0
    }

    /// Latest frame from the model (the overlay draws the newest one per refresh; older ones are dropped).
    public func push(_ frame: MotionCueFrame) {
        latest = frame
        guard running else { return }
        if reduceMotion {
            // Static dots: only a new dot count (settings change) redraws.
            if frozen?.dots.count != frame.dots.count { frozen = frame; redraw() }
            return
        }
        guard frame != drawn else { return }
        if ticker == nil { draw(frame) } else { resume() }
    }

    /// Restarts the display link after a pause (frameProvider mode), e.g. when MotionCueModel.isActive turns on.
    public func wake() {
        guard running, !reduceMotion else { return }
        resume()
    }

    public var isRunning: Bool { running }

    /// True while the display link runs; false at rest (0 fps) and while stopped.
    public var isAnimating: Bool { running && !(ticker?.isPaused ?? true) }

    /// Width ÷ height of the display the bands are on (MotionCueModel.screenAspect); nil while stopped.
    public var screenAspect: Double? {
        guard let display, display.size.height > 0 else { return nil }
        return Double(display.size.width / display.size.height)
    }

    /// Pre-rendered sprite for a look (tests render it offscreen and check size/alpha).
    public static func sprite(for look: MotionCueLook, diameter: Double, scale: Double) -> CGImage? {
        MotionCueSpriteArt.render(look: look, diameter: diameter, scale: scale)
    }

    // MARK: Refresh

    func tick(dt: Double) {
        guard running, !reduceMotion else {
            ticker?.isPaused = true
            return
        }
        refreshCount += 1
        let interval = dt.isFinite ? min(max(dt, 0), Self.maxRefreshInterval) : 0
        if let frameProvider { latest = frameProvider(interval) }
        if let frame = latest, frame != drawn {
            draw(frame)
            idleRefreshes = 0
            return
        }
        idleRefreshes += 1
        if idleRefreshes >= Self.idleRefreshesBeforePause { pause() }
    }

    private func resume() {
        idleRefreshes = 0
        guard let ticker, ticker.isPaused else { return }
        ticker.isPaused = false
        sampler?.setActive(true)
    }

    private func pause() {
        guard let ticker, !ticker.isPaused else { return }
        ticker.isPaused = true
        sampler?.setActive(false)
    }

    // MARK: Drawing

    private func redraw() {
        guard running else { return }
        if reduceMotion {
            if frozen == nil { frozen = drawn ?? latest }
            if let frozen { draw(staticFrame(frozen)) }
        } else if let frame = latest ?? drawn {
            draw(frame)
        }
    }

    /// Reduce Motion: frozen positions, opacity from the current visibility, never moving.
    private func staticFrame(_ frame: MotionCueFrame) -> MotionCueFrame {
        let visibility = settings.visibility.isFinite ? min(max(settings.visibility, 0), 1) : MotionCuesSettings().visibility
        var f = frame
        for i in f.dots.indices {
            f.dots[i].opacity = visibility * MotionCueModel.edgeFade(x: f.dots[i].x, y: f.dots[i].y)
        }
        f.speed = 0
        return f
    }

    private func draw(_ frame: MotionCueFrame) {
        guard let geometry, let sprites else { return }
        let dim = reduceMotion ? Self.reduceMotionDim : 1
        let rotation: CGFloat? = sprites.look == .beacon && frame.heading.isFinite ? CGFloat(-frame.heading) : nil
        let behind = sprites.look == .simple ? backdrop : nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for band in bands {
            band.renderer.update(dots: frame.dots.filter { $0.side == band.renderer.side }, geometry: geometry,
                                 sprites: sprites, dim: dim, rotation: rotation, backdrop: behind)
        }
        CATransaction.commit()
        drawn = frame
        drawCount += 1
    }

    // MARK: Setup

    private static func diameter(_ s: MotionCuesSettings) -> Double {
        s.size.isFinite ? min(max(s.size, SettingsLimits.motionCueSize.lowerBound), SettingsLimits.motionCueSize.upperBound)
            : MotionCuesSettings().size
    }

    private static func layout(_ s: MotionCuesSettings) -> MotionCueBandLayout { .forSpread(s.spread) }

    private var spriteCache: [String: MotionCueSpriteSet] = [:]

    private func rebuildSprites() {
        guard let display else { return }
        let d = Self.diameter(settings)
        let scale = Double(display.backingScale > 0 ? display.backingScale : 2)
        let key = "\(settings.look.rawValue)/\(d)/\(scale)"
        if let cached = spriteCache[key] {
            sprites = cached
        } else {
            let set = MotionCueSpriteSet(look: settings.look, diameter: d, scale: scale)
            if spriteCache.count >= 8 { spriteCache.removeAll() }
            spriteCache[key] = set
            sprites = set
        }
    }

    private func buildBands() {
        closeBands()
        guard let display, let sprites else { return }
        let geometry = MotionCueBandGeometry(screenSize: display.size, layout: Self.layout(settings),
                                             canvas: sprites.canvas)
        self.geometry = geometry
        for side in [MotionCueSide.left, .right] {
            guard let surface = host.makeBand(on: display, frame: geometry.bandFrame(side)) else { continue }
            let renderer = MotionCueBandRenderer(side: side, in: surface.contentLayer)
            surface.show()
            bands.append((surface, renderer))
        }
        if let first = bands.first {
            ticker = host.makeTicker(for: first.surface) { [weak self] dt in self?.tick(dt: dt) }
            ticker?.isPaused = true
        }
        drawn = nil
    }

    private func closeBands() {
        ticker?.invalidate()
        ticker = nil
        for band in bands {
            band.renderer.remove()
            band.surface.close()
        }
        bands.removeAll()
    }

    private func updateSampler() {
        let wanted = running && display != nil && settings.look == .simple && host.screenRecordingGranted
        if wanted, sampler == nil, let display {
            let sampler = host.makeBackdropSampler()
            self.sampler = sampler
            isSamplingBackdrop = true
            sampler.start(displayID: display.displayID,
                          onBackdrop: { [weak self] grid in self?.backdropArrived(grid) },
                          onFailure: { [weak self] message in self?.backdropFailed(message) })
            sampler.setActive(isAnimating)
        } else if !wanted {
            stopSampler()
        }
    }

    private func stopSampler() {
        sampler?.stop()
        sampler = nil
        isSamplingBackdrop = false
        backdrop = nil
    }

    private func backdropArrived(_ grid: MotionCueBackdrop) {
        guard running, isSamplingBackdrop else { return }
        backdrop = grid
        // Colours may change while the dots rest: redraw directly (≤ 4 fps), the display link stays as it is.
        if reduceMotion, let frozen { draw(staticFrame(frozen)) } else if let drawn { draw(drawn) }
    }

    private func backdropFailed(_ message: String) {
        guard isSamplingBackdrop else { return }
        stopSampler()
        onBackdropFailure?(message)
        if reduceMotion, let frozen { draw(staticFrame(frozen)) } else if let drawn { draw(drawn) }
    }

    // MARK: System changes

    /// Screens changed (resolution, arrangement, lid closed, mirroring): rebuild on the built-in display, or close
    /// the bands until it is usable again (still running).
    func screenParametersChanged() {
        guard running else { return }
        let current = host.builtInDisplay()
        if current == display, !bands.isEmpty {
            // Same display and size: only the arrangement may have moved; the windows follow it.
            if bands.allSatisfy({ $0.surface.refit() }) { return }
        }
        if current?.displayID != display?.displayID { stopSampler() }
        display = current
        guard current != nil else {
            closeBands()
            geometry = nil
            return
        }
        rebuildSprites()
        buildBands()
        updateSampler()
        redraw()
        if !reduceMotion { resume() }
    }

    func reduceMotionChanged() {
        guard running else { return }
        let value = host.reduceMotion
        guard value != reduceMotion else { return }
        reduceMotion = value
        if value {
            ticker?.isPaused = true
            sampler?.setActive(false)
            frozen = drawn ?? latest
            redraw()
        } else {
            frozen = nil
            redraw()
            resume()
        }
    }
}
