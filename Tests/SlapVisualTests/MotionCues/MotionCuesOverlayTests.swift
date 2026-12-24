// MotionCuesOverlayTests.swift — MotionCuesOverlay's logic against a fake host: no window reaches the screen, no
// display link runs, nothing is captured and no permission is checked (the fake answers). Covers start/stop and
// the windows' lifetime, band geometry, drawing pushed / provided frames on refreshes, pausing to 0 fps at rest,
// Reduce Motion, the Simple look's backdrop colours and its sampler, Beacon rotation, settings changes and
// display changes. The last suite checks the real host's pieces that need no visible window.
import AppKit
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

@MainActor
private final class FakeMCBand: MotionCuesBandSurface {
    let contentLayer = CALayer()
    let frame: CGRect
    var shown = 0
    var closed = false
    var refitResult = true
    init(frame: CGRect) {
        self.frame = frame
        contentLayer.frame = CGRect(origin: .zero, size: frame.size)
    }
    func show() { shown += 1 }
    func close() { closed = true }
    func refit() -> Bool { refitResult }
}

@MainActor
private final class FakeMCTicker: MotionCuesTicking {
    var isPaused = true
    var invalidated = false
    var pauseChanges: [Bool] = []
    let onTick: (Double) -> Void
    init(onTick: @escaping (Double) -> Void) { self.onTick = onTick }
    func invalidate() { invalidated = true }
    /// One display refresh (only while running, like a real display link).
    func fire(_ dt: Double = 1.0 / 60) {
        guard !isPaused, !invalidated else { return }
        onTick(dt)
    }
}

@MainActor
private final class FakeMCSampler: MotionCuesBackdropSampling {
    var started: [CGDirectDisplayID] = []
    var stopped = 0
    var active: [Bool] = []
    var onBackdrop: ((MotionCueBackdrop) -> Void)?
    var onFailure: ((String) -> Void)?
    func start(displayID: CGDirectDisplayID, onBackdrop: @escaping (MotionCueBackdrop) -> Void,
               onFailure: @escaping (String) -> Void) {
        started.append(displayID)
        self.onBackdrop = onBackdrop
        self.onFailure = onFailure
    }
    func setActive(_ active: Bool) { self.active.append(active) }
    func stop() { stopped += 1 }
}

@MainActor
private final class FakeMCHost: MotionCuesHosting {
    var display: MotionCuesDisplay? = MotionCuesDisplay(displayID: 7, size: CGSize(width: 1470, height: 956),
                                                        backingScale: 2)
    var granted = false
    var reduceMotion = false
    var makeTickers = true
    var permissionChecks = 0
    var bands: [FakeMCBand] = []
    var tickers: [FakeMCTicker] = []
    var samplers: [FakeMCSampler] = []
    var observing = false
    var screensChanged: (() -> Void)?
    var reduceMotionChanged: (() -> Void)?

    func builtInDisplay() -> MotionCuesDisplay? { display }
    func makeBand(on display: MotionCuesDisplay, frame: CGRect) -> MotionCuesBandSurface? {
        let band = FakeMCBand(frame: frame)
        bands.append(band)
        return band
    }
    func makeTicker(for band: MotionCuesBandSurface, onTick: @escaping (Double) -> Void) -> MotionCuesTicking? {
        guard makeTickers else { return nil }
        let t = FakeMCTicker(onTick: onTick)
        tickers.append(t)
        return t
    }
    func makeBackdropSampler() -> MotionCuesBackdropSampling {
        let s = FakeMCSampler()
        samplers.append(s)
        return s
    }
    var screenRecordingGranted: Bool { permissionChecks += 1; return granted }
    func startObserving(screensChanged: @escaping () -> Void, reduceMotionChanged: @escaping () -> Void) {
        observing = true
        self.screensChanged = screensChanged
        self.reduceMotionChanged = reduceMotionChanged
    }
    func stopObserving() { observing = false }

    var openBands: [FakeMCBand] { bands.filter { !$0.closed } }
    var ticker: FakeMCTicker? { tickers.last }
}

private func mcSettings(_ edit: (inout MotionCuesSettings) -> Void = { _ in }) -> MotionCuesSettings {
    var s = MotionCuesSettings()
    s.enabled = true
    edit(&s)
    return s
}

/// A frame with `n` dots per side at evenly spread rows, shifted down by `offset`.
private func mcFrame(_ n: Int = 3, offset: Double = 0, opacity: Double = 0.8, heading: Double = -.pi / 2) -> MotionCueFrame {
    var dots: [MotionCueDot] = []
    for side in [MotionCueSide.left, .right] {
        for i in 0..<n {
            let y = (Double(i) + 0.5) / Double(n) + offset
            dots.append(MotionCueDot(side: side, x: 0.3 + 0.1 * Double(i % 3), y: y - y.rounded(.down), opacity: opacity))
        }
    }
    return MotionCueFrame(dots: dots, heading: heading, speed: offset == 0 ? 0 : 0.2)
}

@MainActor
private func layers(_ o: MotionCuesOverlay, _ side: MotionCueSide) -> [CALayer] {
    o.bands.first { $0.renderer.side == side }?.renderer.dotLayers ?? []
}

private func near(_ a: CGFloat, _ b: CGFloat, _ tol: CGFloat = 1e-9) -> Bool { abs(a - b) <= tol }

@MainActor
@Suite("Motion Cues overlay: lifetime")
struct MotionCuesOverlayLifetimeTests {
    @Test("no usable built-in display: start fails and opens nothing")
    func noDisplay() {
        let host = FakeMCHost()
        host.display = nil
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start() == false)
        #expect(!o.isRunning && host.bands.isEmpty && host.tickers.isEmpty && !host.observing)
        #expect(o.screenAspect == nil)
    }

    @Test("Simple needs Screen Recording; the other looks never ask")
    func simplePermission() {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings { $0.look = .simple }, host: host)
        #expect(o.start() == false)
        #expect(host.bands.isEmpty && host.samplers.isEmpty && !o.isRunning)
        host.granted = true
        #expect(o.start())
        #expect(host.samplers.count == 1 && host.samplers[0].started == [7])
        #expect(o.isSamplingBackdrop)
        o.stop()
        #expect(host.samplers[0].stopped == 1 && !o.isSamplingBackdrop)

        for look in [MotionCueLook.lava, .ice, .beacon] {
            let h = FakeMCHost()
            let p = MotionCuesOverlay(settings: mcSettings { $0.look = look }, host: h)
            #expect(p.start())
            #expect(h.permissionChecks == 0 && h.samplers.isEmpty)
            p.stop()
        }
    }

    @Test("start: two bands at the screen edges, shown once; stop closes them and stops everything")
    func startStop() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        #expect(o.isRunning && host.observing)
        #expect(host.bands.count == 2 && host.bands.allSatisfy { $0.shown == 1 && !$0.closed })
        let left = try #require(host.bands.first { $0.frame.minX == 0 })
        let right = try #require(host.bands.first { $0.frame.minX > 0 })
        #expect(right.frame.maxX == 1470 && left.frame.height == 956 && right.frame.height == 956)
        #expect(left.frame.width == right.frame.width && left.frame.width < 1470 / 2)
        #expect(host.tickers.count == 1)
        #expect(near(CGFloat(o.screenAspect ?? 0), 1470.0 / 956.0))

        #expect(o.start())                                         // idempotent
        #expect(host.bands.count == 2)

        o.stop()
        #expect(!o.isRunning && !host.observing)
        #expect(host.bands.allSatisfy { $0.closed })
        #expect(host.tickers[0].invalidated)
        #expect(left.contentLayer.sublayers?.isEmpty ?? true)       // sprite layers removed
        #expect(!o.isAnimating)
        o.stop()                                                    // harmless
        o.push(mcFrame())                                           // stored, nothing drawn
        #expect(o.drawCount == 0 || o.drawn == nil)
    }

    @Test("a frame pushed before start is drawn when it starts")
    func pushBeforeStart() {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        o.push(mcFrame(4))
        #expect(host.bands.isEmpty)
        #expect(o.start())
        #expect(layers(o, .left).count == 4 && layers(o, .right).count == 4)
        #expect(o.drawn == mcFrame(4))
    }

    @Test("the public initializer touches nothing until start()")
    func publicInit() {
        let o = MotionCuesOverlay(settings: mcSettings())
        o.apply(mcSettings { $0.look = .beacon })
        o.push(mcFrame())
        o.wake()
        o.stop()
        #expect(!o.isRunning && !o.isAnimating && o.bands.isEmpty && o.screenAspect == nil)
    }
}

@MainActor
@Suite("Motion Cues overlay: drawing and frame rate")
struct MotionCuesOverlayDrawingTests {
    @Test("pushed frames are drawn on the next refresh at the band geometry")
    func drawsAtGeometry() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        let frame = mcFrame(3, offset: 0.1)
        o.push(frame)
        #expect(!ticker.isPaused)
        #expect(o.drawn == nil)                                     // waits for the refresh
        ticker.fire()
        #expect(o.drawn == frame)
        let geometry = try #require(o.geometry)
        let sprites = try #require(o.sprites)
        for side in [MotionCueSide.left, .right] {
            let ls = layers(o, side)
            let dots = frame.dots.filter { $0.side == side }
            #expect(ls.count == dots.count)
            for (layer, dot) in zip(ls, dots) {
                #expect(layer.position == geometry.localPoint(dot))
                #expect(abs(Double(layer.opacity) - dot.opacity) < 1e-6)
                #expect(!layer.isHidden)
                #expect(layer.bounds.size == CGSize(width: sprites.canvas, height: sprites.canvas))
                #expect(layer.contentsScale == 2)
                #expect((layer.contents as AnyObject?) === sprites.standard)
                #expect(CATransform3DIsIdentity(layer.transform))  // only Beacon rotates
            }
        }
        // Inside its band window and inside the band's horizontal range.
        for side in [MotionCueSide.left, .right] {
            let band = try #require(host.bands.first { ($0.frame.minX == 0) == (side == .left) })
            for layer in layers(o, side) {
                #expect(band.contentLayer.bounds.contains(layer.position))
            }
        }
    }

    @Test("0 fps at rest: the link pauses after 3 unchanged refreshes; only a different frame wakes it")
    func pausesAtRest() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        o.push(mcFrame(offset: 0.1))
        ticker.fire()
        #expect(o.isAnimating)
        ticker.fire(); ticker.fire()
        #expect(o.isAnimating)
        ticker.fire()
        #expect(!o.isAnimating && ticker.isPaused)
        let draws = o.drawCount
        o.push(mcFrame(offset: 0.1))                                // same frame: stays at 0 fps
        #expect(ticker.isPaused)
        o.push(mcFrame(offset: 0.2))
        #expect(!ticker.isPaused)
        ticker.fire()
        #expect(o.drawCount == draws + 1)
        // Newest frame wins: two pushes between refreshes draw only the second.
        o.push(mcFrame(offset: 0.3)); o.push(mcFrame(offset: 0.4))
        ticker.fire()
        #expect(o.drawn == mcFrame(offset: 0.4) && o.drawCount == draws + 2)
    }

    @Test("frameProvider: stepped once per refresh with the clamped interval; wake() restarts it")
    func provider() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        var intervals: [Double] = []
        var offset = 0.0
        var moving = true
        o.frameProvider = { dt in
            intervals.append(dt)
            if moving { offset += 0.01 }
            return mcFrame(offset: offset)
        }
        #expect(o.start())
        #expect(intervals == [0])                                    // initial frame
        let ticker = try #require(host.ticker)
        #expect(!ticker.isPaused)
        ticker.fire(1.0 / 60); ticker.fire(0.5); ticker.fire(.nan); ticker.fire(-1)
        #expect(intervals.count == 5)
        #expect(abs(intervals[1] - 1.0 / 60) < 1e-12 && intervals[2] == 0.1 && intervals[3] == 0 && intervals[4] == 0)
        #expect(o.refreshCount == 4)
        moving = false
        for _ in 0..<4 { ticker.fire() }                            // unchanged frames: pauses after 3
        #expect(ticker.isPaused)
        let calls = intervals.count
        ticker.fire()                                               // paused: no calls
        #expect(intervals.count == calls)
        o.wake()
        #expect(!ticker.isPaused)
        moving = true
        ticker.fire()
        #expect(intervals.count == calls + 1)
    }

    @Test("without a display link the overlay draws each push directly")
    func noTicker() {
        let host = FakeMCHost()
        host.makeTickers = false
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        o.push(mcFrame(offset: 0.25))
        #expect(o.drawn == mcFrame(offset: 0.25))
        #expect(!o.isAnimating)
    }

    @Test("the layer pool follows the dot count; hidden when transparent")
    func pool() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        o.push(mcFrame(8, offset: 0.1)); ticker.fire()
        #expect(layers(o, .left).count == 8 && layers(o, .right).count == 8)
        o.push(mcFrame(3, offset: 0.1)); ticker.fire()
        #expect(layers(o, .left).count == 3 && layers(o, .right).count == 3)
        let band = try #require(host.openBands.first)
        #expect(band.contentLayer.sublayers?.first?.sublayers?.count == 3)
        o.push(mcFrame(3, offset: 0.1, opacity: 0)); ticker.fire()
        #expect(layers(o, .left).allSatisfy { $0.isHidden && $0.opacity == 0 })
    }

    @Test("Beacon rotates each sprite to the heading (y down in the model, y up in layers)")
    func beaconRotation() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings { $0.look = .beacon }, host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        o.push(mcFrame(offset: 0.1, heading: .pi / 2)); ticker.fire()       // flowing down
        let t = try #require(layers(o, .left).first).transform
        let expected = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)
        #expect(CATransform3DEqualToTransform(t, expected))
        // The beam (+x in the sprite) then points down the screen.
        let beam = CGPoint(x: 1, y: 0).applying(CATransform3DGetAffineTransform(t))
        #expect(abs(beam.x) < 1e-9 && abs(beam.y + 1) < 1e-9)
    }

    @Test("sprite layers are never animated implicitly")
    func noImplicitAnimations() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        o.push(mcFrame(offset: 0.1)); ticker.fire()
        o.push(mcFrame(offset: 0.2)); ticker.fire()
        for layer in layers(o, .left) + layers(o, .right) {
            #expect(layer.animationKeys()?.isEmpty ?? true)
            for key in ["position", "opacity", "contents", "transform", "bounds", "hidden"] {
                #expect(layer.actions?[key] is NSNull, "\(key)")
            }
        }
    }
}

@MainActor
@Suite("Motion Cues overlay: Reduce Motion and Simple")
struct MotionCuesOverlayModesTests {
    @Test("Reduce Motion: static, dimmed dots; the link never runs; turning it off resumes")
    func reduceMotion() throws {
        let host = FakeMCHost()
        host.reduceMotion = true
        let settings = mcSettings { $0.visibility = 0.6 }
        let o = MotionCuesOverlay(settings: settings, host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        #expect(ticker.isPaused)
        let first = mcFrame(3, offset: 0.1)
        o.push(first)
        #expect(ticker.isPaused)
        let geometry = try #require(o.geometry)
        let firstLeft = first.dots.filter { $0.side == .left }
        for (layer, dot) in zip(layers(o, .left), firstLeft) {
            #expect(layer.position == geometry.localPoint(dot))
            let expected = 0.6 * MotionCueModel.edgeFade(x: dot.x, y: dot.y) * MotionCuesOverlay.reduceMotionDim
            #expect(abs(Double(layer.opacity) - expected) < 1e-6)
        }
        o.push(mcFrame(3, offset: 0.3))                             // moving model: positions stay
        o.wake()
        ticker.fire()
        #expect(ticker.isPaused && o.refreshCount == 0)
        for (layer, dot) in zip(layers(o, .left), firstLeft) { #expect(layer.position == geometry.localPoint(dot)) }
        o.push(mcFrame(5, offset: 0.3))                             // new dot count redraws (still static)
        #expect(layers(o, .left).count == 5)

        host.reduceMotion = false
        o.reduceMotionChanged()
        #expect(!ticker.isPaused)
        ticker.fire()
        let latest = mcFrame(5, offset: 0.3)
        for (layer, dot) in zip(layers(o, .left), latest.dots.filter { $0.side == .left }) {
            #expect(layer.position == geometry.localPoint(dot))
            #expect(abs(Double(layer.opacity) - dot.opacity) < 1e-6)
        }
        host.reduceMotion = true
        o.reduceMotionChanged()
        #expect(ticker.isPaused)
    }

    @Test("Simple: black over bright content, white over dark, with hysteresis; capture failure falls back")
    func simpleBackdrop() throws {
        let host = FakeMCHost()
        host.granted = true
        let o = MotionCuesOverlay(settings: mcSettings { $0.look = .simple }, host: host)
        var failures: [String] = []
        o.onBackdropFailure = { failures.append($0) }
        #expect(o.start())
        let ticker = try #require(host.ticker)
        let sampler = try #require(host.samplers.first)
        o.push(mcFrame(offset: 0.1)); ticker.fire()
        let sprites = try #require(o.sprites)
        func contents() -> [AnyObject?] { layers(o, .left).map { $0.contents as AnyObject? } }
        #expect(contents().allSatisfy { $0 === sprites.standard })

        func grid(_ v: Double) -> MotionCueBackdrop {
            MotionCueBackdrop(left: Array(repeating: v, count: MotionCueBackdrop.rows * MotionCueBackdrop.columns),
                              right: Array(repeating: 0.1, count: MotionCueBackdrop.rows * MotionCueBackdrop.columns))
        }
        sampler.onBackdrop?(grid(0.9))                              // redraws at once, even at rest
        #expect(contents().allSatisfy { $0 === sprites.dark })
        #expect(layers(o, .right).allSatisfy { ($0.contents as AnyObject?) === sprites.standard })
        sampler.onBackdrop?(grid(0.5))                              // in the hysteresis gap: stays black
        #expect(contents().allSatisfy { $0 === sprites.dark })
        sampler.onBackdrop?(grid(0.2))
        #expect(contents().allSatisfy { $0 === sprites.standard })
        sampler.onBackdrop?(grid(0.95))

        sampler.onFailure?("capture stopped")
        #expect(failures == ["capture stopped"])
        #expect(!o.isSamplingBackdrop && sampler.stopped == 1)
        #expect(contents().allSatisfy { $0 === sprites.standard })  // white with its dark halo
        sampler.onBackdrop?(grid(0.9))                              // late grids are ignored
        #expect(contents().allSatisfy { $0 === sprites.standard })
    }

    @Test("the sampler runs at full rate only while the dots move")
    func samplerRate() throws {
        let host = FakeMCHost()
        host.granted = true
        let o = MotionCuesOverlay(settings: mcSettings { $0.look = .simple }, host: host)
        #expect(o.start())
        let ticker = try #require(host.ticker)
        let sampler = try #require(host.samplers.first)
        o.push(mcFrame(offset: 0.1))
        #expect(sampler.active.last == true)
        for _ in 0..<4 { ticker.fire() }
        #expect(ticker.isPaused && sampler.active.last == false)
        o.push(mcFrame(offset: 0.2))
        #expect(sampler.active.last == true)
    }
}

@MainActor
@Suite("Motion Cues overlay: settings and displays")
struct MotionCuesOverlayChangesTests {
    @Test("apply: size and look swap sprites and rebuild the bands; visibility alone keeps the windows")
    func applySettings() throws {
        let host = FakeMCHost()
        let o = MotionCuesOverlay(settings: mcSettings(), host: host)
        #expect(o.start())
        o.push(mcFrame(offset: 0.1)); host.ticker?.fire()
        let before = try #require(host.openBands.first { $0.frame.minX == 0 }).frame

        o.apply(mcSettings { $0.visibility = 0.3 })
        #expect(host.bands.count == 2)

        o.apply(mcSettings { $0.size = 64 })
        #expect(host.bands.count == 4 && host.bands[0].closed && host.bands[1].closed)
        let bigger = try #require(host.openBands.first { $0.frame.minX == 0 }).frame
        #expect(bigger.width > before.width)
        #expect(o.sprites?.diameter == 64)
        #expect(layers(o, .left).count == 3)                        // redrawn into the new windows
        #expect(host.tickers.count == 2 && host.tickers[0].invalidated)

        o.apply(mcSettings { $0.size = 64; $0.spread = 1 })
        let wide = try #require(host.openBands.first { $0.frame.minX == 0 }).frame
        #expect(wide.width > bigger.width)

        o.apply(mcSettings { $0.size = 64; $0.spread = 1; $0.look = .ice })
        #expect(o.sprites?.look == .ice)
        #expect(host.samplers.isEmpty)

        // Into Simple: sampling starts if granted; out of it: stops.
        host.granted = true
        o.apply(mcSettings { $0.look = .simple })
        #expect(host.samplers.count == 1 && o.isSamplingBackdrop)
        o.apply(mcSettings { $0.look = .lava })
        #expect(host.samplers[0].stopped == 1 && !o.isSamplingBackdrop)
        // Simple without the grant (revoked meanwhile): white dots, no sampler.
        host.granted = false
        o.apply(mcSettings { $0.look = .simple })
        #expect(host.samplers.count == 1 && !o.isSamplingBackdrop && o.isRunning)

        // Out-of-range sizes are clamped like the settings sanitizer does.
        o.apply(mcSettings { $0.size = 500 })
        #expect(o.sprites?.diameter == 64)
        o.apply(mcSettings { $0.size = .nan })
        #expect(o.sprites?.diameter == 42)
    }

    @Test("display changes: bands close while the built-in display is unusable and come back with it")
    func displayChanges() throws {
        let host = FakeMCHost()
        host.granted = true
        let o = MotionCuesOverlay(settings: mcSettings { $0.look = .simple }, host: host)
        #expect(o.start())
        o.push(mcFrame(offset: 0.1)); host.ticker?.fire()

        host.screensChanged?()                                      // nothing changed
        #expect(host.bands.count == 2)

        host.display = nil                                          // lid closed / mirrored
        host.screensChanged?()
        #expect(host.openBands.isEmpty && o.isRunning && !o.isSamplingBackdrop)
        #expect(host.samplers[0].stopped == 1)
        o.push(mcFrame(offset: 0.2))                                // no crash, nothing to draw into

        host.display = MotionCuesDisplay(displayID: 9, size: CGSize(width: 1710, height: 1112), backingScale: 2)
        host.screensChanged?()
        #expect(host.openBands.count == 2)
        #expect(host.openBands.contains { $0.frame.maxX == 1710 })
        #expect(host.samplers.count == 2 && host.samplers[1].started == [9])
        #expect(layers(o, .left).count == 3)
        #expect(near(CGFloat(o.screenAspect ?? 0), 1710.0 / 1112.0))

        // Same display, but its window can no longer follow it: rebuilt.
        host.openBands.forEach { $0.refitResult = false }
        host.screensChanged?()
        #expect(host.bands.count == 6 && host.openBands.count == 2)
    }

    @Test("band geometry: dots inside the band, mirrored sides, usable height, window fits the sprites")
    func geometry() {
        let size = CGSize(width: 1470, height: 956)
        let g = MotionCueBandGeometry(screenSize: size, layout: .forSpread(0.5), canvas: 72)
        let left = g.bandFrame(.left), right = g.bandFrame(.right)
        #expect(left.minX == 0 && right.maxX == 1470 && left.width == right.width)
        #expect(left.width == (0.15 * 1470 + 36 + 2).rounded(.up))
        let topLeft = g.screenPoint(MotionCueDot(side: .left, x: 0, y: 0, opacity: 1))
        #expect(near(topLeft.x, 0.012 * 1470, 1e-6) && near(topLeft.y, 956 * (1 - 0.035), 1e-6))
        let bottomInner = g.screenPoint(MotionCueDot(side: .left, x: 1, y: 1, opacity: 1))
        #expect(near(bottomInner.x, 0.15 * 1470, 1e-6) && near(bottomInner.y, 956 * 0.035, 1e-6))
        let mirrored = g.screenPoint(MotionCueDot(side: .right, x: 1, y: 1, opacity: 1))
        #expect(near(mirrored.x, 1470 - 0.15 * 1470, 1e-6) && near(mirrored.y, bottomInner.y))
        // Band-local points stay inside the window with room for half a sprite.
        for side in [MotionCueSide.left, .right] {
            let width = g.bandFrame(side).width
            for x in stride(from: 0.0, through: 1.0, by: 0.25) {
                let p = g.localPoint(MotionCueDot(side: side, x: x, y: 0.5, opacity: 1))
                #expect(p.x >= 0 && p.x <= width)
                // The inner edge has room for half a sprite (the outer one may run off the screen).
                if side == .left { #expect(p.x + 36 <= width) } else { #expect(p.x - 36 >= 0) }
            }
        }
        let point = g.backdropPoint(MotionCueDot(side: .right, x: 0.5, y: 0.5, opacity: 1))
        #expect(abs(point.fromEdge - (0.012 + 0.5 * 0.138)) < 1e-12 && abs(point.fromTop - 0.5) < 1e-12)
        // Never more than half the screen, even with huge sprites.
        let huge = MotionCueBandGeometry(screenSize: CGSize(width: 300, height: 200), layout: .forSpread(1), canvas: 600)
        #expect(huge.bandFrame(.left).width == 150)
    }
}

@MainActor
@Suite("Motion Cues overlay: system host pieces (no window on screen)")
struct MotionCuesSystemHostTests {
    @Test("built-in display matches OverlayScreens; band windows are motion-cue overlays, never shown here")
    func systemHost() throws {
        let host = SystemMotionCuesHost()
        let builtIn = host.builtInDisplay()
        #expect((builtIn == nil) == (OverlayScreens.builtIn() == nil))
        if let builtIn, let screen = OverlayScreens.builtIn() {
            #expect(builtIn.displayID == OverlayScreens.displayID(of: screen))
            #expect(builtIn.size == screen.frame.size && builtIn.backingScale == screen.backingScaleFactor)
        }
        // Window checks on the built-in display, else on any attached one (lid closed with an external display).
        let screen = OverlayScreens.builtIn() ?? NSScreen.screens.first
        print("MOTION CUES HOST built-in display: \(builtIn.map { "\($0.size.width)×\($0.size.height) @\($0.backingScale)x" } ?? "none"); window checks on: \(screen.map { "\($0.frame.size.width)×\($0.frame.size.height)" } ?? "no screen")")
        guard let screen, let id = OverlayScreens.displayID(of: screen) else { return }      // headless
        let display = MotionCuesDisplay(displayID: id, size: screen.frame.size, backingScale: screen.backingScaleFactor)
        #expect(host.makeBand(on: MotionCuesDisplay(displayID: 0xFFFF_FFF0, size: display.size, backingScale: 2),
                              frame: .zero) == nil)                // unknown display: no window
        let frame = CGRect(x: 0, y: 0, width: 240, height: display.size.height)
        let band = try #require(host.makeBand(on: display, frame: frame) as? MotionCuesWindowBand)
        #expect(band.frame == frame && band.window.role == .motionCues)
        let panel = band.window.panel
        #expect(panel.level == OverlayRole.motionCues.windowLevel)
        #expect(panel.ignoresMouseEvents && panel.sharingType == .none && !panel.hasShadow && !panel.isOpaque)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.frame.minX == screen.frame.minX && panel.frame.width == 240)
        #expect(!band.window.isVisible)
        // A display link can be made for the (not on-screen) window; it starts paused and is torn down cleanly.
        var ticks = 0
        let ticker = try #require(host.makeTicker(for: band) { _ in ticks += 1 })
        #expect(ticker is MotionCuesDisplayLink && ticker.isPaused)
        ticker.invalidate()
        #expect(ticker.isPaused && ticks == 0)
        band.close()
        #expect(!band.window.isVisible)
        #expect(host.makeBackdropSampler() is MotionCuesDesktopSampler)    // created, never started here
        host.startObserving(screensChanged: {}, reduceMotionChanged: {})
        host.stopObserving()
    }
}
