// LidEffectsOverlayTests.swift — LidEffectsOverlay driven through fakes: a test frame source instead of
// ScreenCaptureKit and the dry-run presenter instead of a window. Covers the permission/display checks, capture
// only while visible, hide/stop, generations (no stale frame shown), start failures with back-off, stream
// interruptions, display sleep, tearDown, the dry run, the settings preview, and the renderer's buffer handling.
// No Screen Recording, no ScreenCaptureKit, no visible window.
import AppKit
import CoreImage
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

@MainActor private var lidFxTarget: LidEffectsTarget {
    LidEffectsTarget(displayID: 77, pointSize: CGSize(width: 240, height: 160), backingScale: 2, screen: nil)
}

@MainActor
private final class LidFxRig {
    let source = LidFxFakeSource()
    let presenter = DryRunLidEffectsPresenter()
    var permitted = true
    var target: LidEffectsTarget? = lidFxTarget
    var sourcesMade = 0
    var lines: [String] = []
    private(set) var overlay: LidEffectsOverlay!

    init() {
        let deps = LidEffectsDependencies(
            isPermitted: { [unowned self] in MainActor.assumeIsolated { self.permitted } },
            target: { [unowned self] in self.target },
            makeSource: { [unowned self] _ in
                MainActor.assumeIsolated { self.sourcesMade += 1 }
                return self.source
            },
            makePresenter: { [unowned self] _ in self.presenter },
            observesSystem: false)
        overlay = LidEffectsOverlay(dependencies: deps)
        overlay.log = { [unowned self] in self.lines.append($0) }
    }

    /// A white 480×320 frame like a captured one.
    static func whiteFrame() -> CVPixelBuffer {
        LidFxImages.buffer(LidFxImages.uniform(width: 480, height: 320), width: 480, height: 320)!
    }
}

private let visible = LidEffectModel.frame(progress: 0.5, style: .drift, params: LidEffectParams())

@MainActor
@Suite("LidEffectsOverlay with fakes", .serialized)
struct LidEffectsOverlayTests {
    @Test("prepare: Screen Recording missing → .screenRecordingDenied, nothing created; no display → .noBuiltInDisplay")
    func prepareChecks() async {
        let rig = LidFxRig()
        rig.permitted = false
        await #expect(throws: LidEffectsError.screenRecordingDenied) { try await rig.overlay.prepare() }
        #expect(rig.sourcesMade == 0 && !rig.overlay.isPrepared)
        #expect(rig.overlay.lastError == .screenRecordingDenied)
        rig.overlay.render(visible)                                 // not prepared: ignored
        #expect(!rig.overlay.isCapturing && rig.source.counts.starts == 0)

        rig.permitted = true
        rig.target = nil
        await #expect(throws: LidEffectsError.noBuiltInDisplay) { try await rig.overlay.prepare() }
        #expect(rig.sourcesMade == 0)

        rig.target = lidFxTarget
        rig.source.prepareError = DesktopCaptureError.displayNotFound(77)
        await #expect(throws: LidEffectsError.noBuiltInDisplay) { try await rig.overlay.prepare() }
        rig.source.prepareError = DesktopCaptureError.streamFailed("boom")
        await #expect(throws: LidEffectsError.captureFailed("boom")) { try await rig.overlay.prepare() }
        #expect(!rig.overlay.isPrepared)
        #expect(rig.lines.contains { $0.contains("unavailable") })
    }

    @Test("prepare starts nothing; a visible frame starts capture once; a captured frame is composited and shown")
    func showsFrames() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        #expect(rig.overlay.isPrepared && rig.overlay.lastError == nil)
        #expect(rig.source.counts.prepares == 1 && rig.source.counts.starts == 0)
        #expect(!rig.overlay.isCapturing && rig.presenter.presented == 0)

        rig.overlay.render(visible)
        #expect(rig.overlay.isCapturing)                            // starting
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 1 && rig.overlay.isCapturing)
        for _ in 0..<5 { rig.overlay.render(visible) }
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 1)                      // no second start while running

        rig.source.emit(LidFxRig.whiteFrame())
        #expect(await lidFxWait { rig.presenter.presented >= 1 })
        #expect(rig.presenter.lastSize == CGSize(width: 480, height: 320))
        #expect(rig.overlay.isShowing && rig.presenter.isShown)
        #expect(rig.lines.contains { $0.hasPrefix("lid effects shown 480x320") })

        // A new frame from the model re-composites the held capture (the desktop may not change at all).
        let before = rig.presenter.presented
        rig.overlay.render(LidEffectModel.frame(progress: 0.8, style: .drift, params: LidEffectParams()))
        #expect(await lidFxWait { rig.presenter.presented > before })
        #expect(rig.overlay.renderer.hasPreparedSource)
        rig.overlay.tearDown()
    }

    @Test("composited pixels: Dusk at 0.9 on a white desktop — black above the receded top, white at the bottom")
    func outputPixels() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.source.frameOnStart = LidFxRig.whiteFrame()
        rig.overlay.render(LidEffectModel.frame(progress: 0.9, style: .dusk, params: LidEffectParams()))
        #expect(await lidFxWait { rig.presenter.lastBuffer != nil })
        let buffer = try #require(rig.presenter.lastBuffer)
        let bitmap = try #require(LidFxBitmap(bgra: buffer))
        #expect(bitmap.luma(2, 2) < 0.03)                           // uncovered top: black backdrop
        #expect(bitmap.luma(240, 317) > 0.9)                        // bottom edge: the desktop
        #expect(bitmap.alpha(2, 2) == 1)                            // opaque
        rig.overlay.tearDown()
    }

    @Test("hidden frame: window out, buffers released, capture stopped; a stale frame afterwards is never shown")
    func hideStops() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        rig.source.emit(LidFxRig.whiteFrame())
        #expect(await lidFxWait { rig.presenter.presented >= 1 })

        rig.overlay.render(.hidden)
        #expect(!rig.overlay.isShowing && !rig.presenter.isShown && rig.presenter.hides == 1)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.stops == 1 && !rig.overlay.isCapturing)
        rig.overlay.renderer.queue.sync {}                          // the release ran
        #expect(!rig.overlay.renderer.hasPreparedSource)
        #expect(rig.lines.contains("lid effects hidden"))

        // A frame still in flight from the old stream: dropped without being copied.
        let shown = rig.presenter.presented
        let ingested = rig.overlay.renderer.statistics.ingested
        rig.source.emit(LidFxRig.whiteFrame())
        await lidFxDrainMain()
        #expect(rig.presenter.presented == shown)
        #expect(rig.overlay.renderer.statistics.ingested == ingested)

        // Repeated hidden frames are cheap no-ops; reopening the fold restarts capture.
        for _ in 0..<10 { rig.overlay.render(.hidden) }
        #expect(rig.presenter.hides == 1)
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 2)
        rig.overlay.tearDown()
    }

    @Test("start failure: error kept, no frames, back-off instead of retrying at render rate; the next fold retries")
    func startFailure() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.source.startError = DesktopCaptureError.streamFailed("denied by tcc")
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.overlay.lastError == .captureFailed("denied by tcc"))
        #expect(!rig.overlay.isCapturing && rig.presenter.presented == 0)
        for _ in 0..<20 { rig.overlay.render(visible) }
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 1)                      // retryInterval (2 s) not over
        #expect(rig.lines.contains { $0.contains("capture failed") })

        rig.source.startError = nil
        rig.overlay.render(.hidden)                                 // lid reopened …
        rig.overlay.render(visible)                                 // … and closing again: try right away
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 2 && rig.overlay.isCapturing)
        rig.overlay.tearDown()
    }

    @Test("stream interrupted by the system: hidden, error recorded, not capturing")
    func interrupted() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.source.frameOnStart = LidFxRig.whiteFrame()
        rig.overlay.render(visible)
        #expect(await lidFxWait { rig.presenter.presented >= 1 })
        rig.source.interrupt(DesktopCaptureError.streamFailed("display removed"))
        #expect(await lidFxWait { !rig.overlay.isCapturing })
        #expect(!rig.presenter.isShown && !rig.overlay.isShowing)
        #expect(rig.overlay.lastError == .captureFailed("display removed"))
        #expect(rig.lines.contains { $0.contains("interrupted") })
        rig.overlay.tearDown()
    }

    @Test("display asleep: pauses and ignores frames until it wakes")
    func displaySleep() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.source.frameOnStart = LidFxRig.whiteFrame()
        rig.overlay.render(visible)
        #expect(await lidFxWait { rig.presenter.presented >= 1 })
        rig.overlay.displaySleepChanged(asleep: true)
        await rig.overlay.waitForCaptureIdle()
        #expect(!rig.overlay.isCapturing && !rig.presenter.isShown)
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 1 && !rig.overlay.isCapturing)
        rig.overlay.displaySleepChanged(asleep: false)
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 2)
        rig.overlay.tearDown()
    }

    @Test("tearDown: closes the window, detaches and stops the source; render afterwards does nothing")
    func tearDown() async throws {
        let rig = LidFxRig()
        try await rig.overlay.prepare()
        rig.source.frameOnStart = LidFxRig.whiteFrame()
        rig.overlay.render(visible)
        #expect(await lidFxWait { rig.presenter.presented >= 1 })
        rig.overlay.tearDown()
        #expect(rig.presenter.closed && !rig.overlay.isPrepared && !rig.overlay.isShowing)
        #expect(rig.source.onFrame == nil && rig.source.onStop == nil)
        #expect(await lidFxWait { rig.source.counts.stops == 1 })
        rig.overlay.render(visible)
        await rig.overlay.waitForCaptureIdle()
        #expect(rig.source.counts.starts == 1 && !rig.overlay.isCapturing)
        rig.overlay.tearDown()                                      // twice is fine
        #expect(rig.lines.filter { $0 == "lid effects torn down" }.count == 1)
        // prepare() again works after a tearDown.
        try await rig.overlay.prepare()
        #expect(rig.overlay.isPrepared && rig.sourcesMade == 2)
        rig.overlay.tearDown()
    }

    @Test("dry run: the real pipeline on a synthetic desktop, no permission, no window, no ScreenCaptureKit")
    func dryRun() async throws {
        let windows = NSApplication.shared.windows.count
        let overlay = LidEffectsOverlay.dryRun()
        var lines: [String] = []
        overlay.log = { lines.append($0) }
        try await overlay.prepare()
        overlay.render(LidEffectModel.frame(progress: 0.6, style: .mist, params: LidEffectParams()))
        #expect(await lidFxWait(timeout: 10) { overlay.isShowing })
        let presenter = try #require(overlay.presenter as? DryRunLidEffectsPresenter)
        #expect(presenter.lastSize == CGSize(width: 2940, height: 1912))
        #expect(overlay.source is SnapshotFrameSource)
        overlay.render(.hidden)
        await overlay.waitForCaptureIdle()
        #expect(!overlay.isShowing && !overlay.isCapturing)
        overlay.tearDown()
        #expect(NSApplication.shared.windows.count == windows)
        #expect(lines.contains("lid effects capture started fps=30"))
        #expect(lines.contains("lid effects hidden"))
    }

    @Test("preview: renders into an offscreen layer without permission; progress 0 is the plain snapshot")
    func preview() throws {
        let rig = LidFxRig()
        rig.permitted = false                                       // the preview never needs Screen Recording
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 320, height: 200)
        layer.contentsScale = 2
        rig.overlay.renderPreview(.hidden, into: layer)
        let plain = try #require(LidFxBitmap(layer.contents as! CGImage))
        #expect(plain.width == 640 && plain.height == 400)
        let snapshotImage = try #require(LidEffectsOverlay.previewSnapshotImage(width: 640, height: 400))
        let snapshot = try #require(LidFxBitmap(snapshotImage))
        #expect(plain.maxDifference(snapshot) <= 2)
        #expect(layer.contentsGravity == .resize)

        rig.overlay.renderPreview(LidEffectModel.frame(progress: 0.8, style: .dusk, params: LidEffectParams()), into: layer)
        let folded = try #require(LidFxBitmap(layer.contents as! CGImage))
        #expect(folded.meanLuma(rows: plain.rows(0, 0.2)) < plain.meanLuma(rows: plain.rows(0, 0.2)) - 0.08)
        #expect(folded.maxDifference(plain) > 50)
        #expect(rig.sourcesMade == 0 && !rig.overlay.isCapturing)

        // A custom snapshot (aspect-filled) replaces the built-in drawing.
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let white = try #require(LidEffectsCompositor.shared.makeCGImage(LidFxImages.uniform(width: 100, height: 100),
                                                                         colorSpace: srgb))
        rig.overlay.previewSnapshot = white
        rig.overlay.renderPreview(.hidden, into: layer)
        let custom = try #require(LidFxBitmap(layer.contents as! CGImage))
        #expect(custom.meanLuma(rows: 0..<400) > 0.99)

        // Degenerate layer sizes clear the contents instead of rendering.
        let tiny = CALayer()
        tiny.bounds = CGRect(x: 0, y: 0, width: 2, height: 2)
        tiny.contents = white
        rig.overlay.renderPreview(visible, into: tiny)
        #expect(tiny.contents == nil)
    }

    @Test("preview snapshot: our own drawing, opaque, with fine detail; sizes clamped")
    func snapshot() throws {
        let image = try #require(LidPreviewSnapshot.make(width: 640, height: 400))
        #expect(image.width == 640 && image.height == 400)
        let bitmap = try #require(LidFxBitmap(image))
        #expect(bitmap.alpha(0, 0) == 1 && bitmap.alpha(639, 399) == 1)
        #expect(bitmap.detail(rows: 0..<400) > 0.005)
        #expect(bitmap.meanLuma(rows: 0..<40) != bitmap.meanLuma(rows: 360..<400))
        #expect(LidPreviewSnapshot.make(width: 1, height: 100_000)?.width == 8)
        #expect(LidPreviewSnapshot.make(width: 1, height: 100_000)?.height == 4096)
    }
}

@MainActor
@Suite("LidEffectsRenderer", .serialized)
struct LidEffectsRendererTests {
    @Test("frames are not copied while hidden; visible frames are copied once and composited per update")
    func ingestOnlyWhileVisible() async throws {
        let renderer = LidEffectsRenderer()
        var outputs = 0
        renderer.onOutput = { _, _ in outputs += 1 }
        let frame = LidFxRig.whiteFrame()
        let source = LidFxFakeSource()
        source.onFrame = { renderer.ingest($0) }
        source.emit(frame)
        #expect(renderer.statistics.ingested == 0 && !renderer.hasPreparedSource)

        renderer.update(visible, generation: 1)
        source.emit(frame)
        #expect(renderer.statistics.ingested == 1 && renderer.hasPreparedSource)
        #expect(await lidFxWait { outputs == 1 })
        renderer.update(LidEffectModel.frame(progress: 0.7, style: .drift, params: LidEffectParams()), generation: 1)
        #expect(await lidFxWait { outputs == 2 })
        #expect(renderer.statistics.ingested == 1)                  // no new capture needed for a new frame

        renderer.clear()
        renderer.queue.sync {}
        #expect(!renderer.hasPreparedSource)
        renderer.update(visible, generation: 2)                     // nothing held: nothing to composite
        await lidFxDrainMain()
        #expect(outputs == 2)
    }

    @Test("at most 3 outputs in flight: with every buffer still displayed, further composites are dropped")
    func poolLimit() async throws {
        let renderer = LidEffectsRenderer()
        var held: [CVPixelBuffer] = []
        renderer.onOutput = { buffer, _ in held.append(buffer) }
        let source = LidFxFakeSource()
        source.onFrame = { renderer.ingest($0) }
        renderer.update(visible, generation: 1)
        source.emit(LidFxRig.whiteFrame())
        #expect(await lidFxWait { held.count == 1 })
        for k in 2...6 {
            renderer.update(LidEffectModel.frame(progress: 0.1 * Double(k), style: .drift, params: LidEffectParams()),
                            generation: 1)
            renderer.queue.sync {}
            await lidFxDrainMain(0.02)
        }
        #expect(held.count == LidEffectsRenderer.outputPoolLimit)
        #expect(renderer.statistics.dropped >= 1)
        held.removeAll()                                            // the window let go of them
        renderer.update(visible, generation: 1)
        #expect(await lidFxWait { held.count == 1 })
        renderer.clear()
    }

    @Test("the captured buffer is byte-copied and not retained after the callback returns")
    func notRetained() async throws {
        let renderer = LidEffectsRenderer()
        var outputs = 0
        renderer.onOutput = { _, _ in outputs += 1 }
        let source = LidFxFakeSource()
        source.onFrame = { renderer.ingest($0) }
        renderer.update(visible, generation: 1)
        let buffer = LidFxRig.whiteFrame()
        let before = CFGetRetainCount(buffer)
        source.emit(buffer)
        renderer.queue.sync {}
        #expect(renderer.hasPreparedSource)
        #expect(CFGetRetainCount(buffer) == before)
        #expect(await lidFxWait { outputs == 1 })
        #expect(CFGetRetainCount(buffer) == before)
        renderer.clear()
    }

    @Test("copyPixels: exact bytes for same-size BGRA; refuses other sizes")
    func copyPixels() throws {
        let image = LidFxImages.checkerboard(width: 96, height: 64, cell: 3)
        let source = try #require(LidFxImages.buffer(image, width: 96, height: 64))
        let copy = try #require(LidEffectsCompositor.makePixelBuffer(width: 96, height: 64))
        #expect(LidEffectsRenderer.copyPixels(from: source, to: copy))
        let a = try #require(LidFxBitmap(bgra: source)), b = try #require(LidFxBitmap(bgra: copy))
        #expect(a.bytes == b.bytes)
        let other = try #require(LidEffectsCompositor.makePixelBuffer(width: 64, height: 64))
        #expect(!LidEffectsRenderer.copyPixels(from: source, to: other))
    }

    @Test("output generations: the overlay can tell stale outputs from current ones")
    func generations() async throws {
        let renderer = LidEffectsRenderer()
        var generations: [Int] = []
        renderer.onOutput = { _, g in generations.append(g) }
        let source = LidFxFakeSource()
        source.onFrame = { renderer.ingest($0) }
        renderer.update(visible, generation: 4)
        source.emit(LidFxRig.whiteFrame())
        #expect(await lidFxWait { generations == [4] })
        renderer.update(visible, generation: 5)
        #expect(await lidFxWait { generations == [4, 5] })
        renderer.clear()
    }
}
