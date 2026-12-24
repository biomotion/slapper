// DesktopCaptureTests.swift — ScreenCaptureAccess and DesktopCapture without any capture: only the preflight
// (which never prompts) is read, start()/prepare() are exercised with the permission seam set to "denied" so they
// throw before touching ScreenCaptureKit, and the stream configuration is checked as a value. Never calls
// ScreenCaptureAccess.request(), openSystemSettings(), SCShareableContent or SCStream.startCapture.
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Testing
@testable import SlapVisual

@Suite("ScreenCaptureAccess / DesktopCapture (no capture)")
struct DesktopCaptureTests {
    @Test("isGranted is the non-prompting preflight; the settings URL is the Screen Recording pane")
    func access() {
        #expect(ScreenCaptureAccess.isGranted == CGPreflightScreenCaptureAccess())
        #expect(ScreenCaptureAccess.systemSettingsURL.absoluteString
                == "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    @Test("init clamps fps 1…60 and scale 0.25…1 and has no side effects")
    func initClamps() {
        let c = DesktopCapture(displayID: 1, fps: 4, scale: 0.5)
        #expect(c.displayID == 1 && c.fps == 4 && c.scale == 0.5)
        #expect(!c.isRunning && c.frameSize == nil)
        #expect(DesktopCapture(displayID: 1, fps: 0, scale: 0).fps == 1)
        #expect(DesktopCapture(displayID: 1, fps: 0, scale: 0).scale == 0.25)
        #expect(DesktopCapture(displayID: 1, fps: 240, scale: 3).fps == 60)
        #expect(DesktopCapture(displayID: 1, fps: 240, scale: 3).scale == 1)
        #expect(DesktopCapture(displayID: 1, fps: .nan, scale: .nan).fps == DesktopCapture.defaultFPS)
        #expect(DesktopCapture(displayID: 1, fps: .nan, scale: .nan).scale == 1)
    }

    @Test("start()/prepare() without Screen Recording throw .screenRecordingDenied before touching ScreenCaptureKit")
    func deniedNeverTouchesSCK() async {
        let c = DesktopCapture(displayID: CGMainDisplayID(), fps: 30, scale: 1)
        c.permission = { false }
        await #expect(throws: DesktopCaptureError.screenRecordingDenied) { try await c.start() }
        await #expect(throws: DesktopCaptureError.screenRecordingDenied) { try await c.prepare() }
        #expect(!c.isRunning && c.frameSize == nil)
        await c.stop()                                              // idle: a no-op
        #expect(!c.isRunning)
    }

    @Test("onFrame / onStop round-trip; setFrameRate while idle only stores the clamped rate")
    func callbacks() {
        let c = DesktopCapture(displayID: 1, fps: 30, scale: 1)
        #expect(c.onFrame == nil && c.onStop == nil)
        c.onFrame = { _ in }
        c.onStop = { _ in }
        #expect(c.onFrame != nil && c.onStop != nil)
        c.onFrame = nil
        #expect(c.onFrame == nil)
        c.setFrameRate(2)
        #expect(c.fps == 2)
        c.setFrameRate(1000)
        #expect(c.fps == 60)
        c.invalidate()
    }

    @Test("delivered size: points × pixel scale × scale, even, at least 2")
    func outputSize() {
        let air = DesktopCapture.outputSize(points: CGSize(width: 1470, height: 956), pointPixelScale: 2, scale: 1)
        #expect(air.width == 2940 && air.height == 1912)
        let quarter = DesktopCapture.outputSize(points: CGSize(width: 1470, height: 956), pointPixelScale: 2, scale: 0.25)
        #expect(quarter.width == 736 && quarter.height == 478)
        #expect(quarter.width % 2 == 0 && quarter.height % 2 == 0)
        let odd = DesktopCapture.outputSize(points: CGSize(width: 1001, height: 333), pointPixelScale: 1, scale: 1)
        #expect(odd.width % 2 == 0 && odd.height % 2 == 0)
        let bad = DesktopCapture.outputSize(points: CGSize(width: 0, height: -5), pointPixelScale: .nan, scale: 1)
        #expect(bad.width == 2 && bad.height == 2)
        let noScale = DesktopCapture.outputSize(points: CGSize(width: 100, height: 50), pointPixelScale: 0, scale: 1)
        #expect(noScale.width == 100 && noScale.height == 50)        // unknown pixel scale: 1
    }

    @Test("stream configuration: BGRA, P3, no cursor, no audio, queue depth 3, frame interval from fps")
    func configuration() {
        let c = DesktopCapture.configuration(size: (2940, 1912), fps: 30)
        #expect(c.width == 2940 && c.height == 1912)
        #expect(c.pixelFormat == kCVPixelFormatType_32BGRA)
        #expect(c.showsCursor == false)
        #expect(c.capturesAudio == false)
        #expect(c.queueDepth == 3)
        #expect((c.colorSpaceName as String) == (CGColorSpace.displayP3 as String))
        #expect(abs(c.minimumFrameInterval.seconds - 1.0 / 30) < 1e-3)
        #expect(abs(DesktopCapture.frameInterval(fps: 4).seconds - 0.25) < 1e-9)
        #expect(abs(DesktopCapture.frameInterval(fps: 0).seconds - 1) < 1e-9)
        #expect(abs(DesktopCapture.frameInterval(fps: 500).seconds - 1.0 / 60) < 1e-3)
    }

    @Test("only complete frames are delivered (idle, blank, suspended, started, stopped are skipped)")
    func frameStatus() {
        #expect(DesktopCapture.isCompleteFrame(status: SCFrameStatus.complete.rawValue))
        for status in [SCFrameStatus.idle, .blank, .suspended, .started, .stopped] {
            #expect(!DesktopCapture.isCompleteFrame(status: status.rawValue))
        }
        #expect(!DesktopCapture.isCompleteFrame(status: nil))
        #expect(!DesktopCapture.isCompleteFrame(status: 9999))
    }

    @Test("errors map onto LidEffectsError")
    @MainActor
    func errorMapping() {
        #expect(LidEffectsOverlay.map(DesktopCaptureError.screenRecordingDenied) == .screenRecordingDenied)
        #expect(LidEffectsOverlay.map(DesktopCaptureError.displayNotFound(3)) == .noBuiltInDisplay)
        #expect(LidEffectsOverlay.map(DesktopCaptureError.streamFailed("x")) == .captureFailed("x"))
        #expect(LidEffectsOverlay.map(LidEffectsError.noBuiltInDisplay) == .noBuiltInDisplay)
        struct Other: Error {}
        if case .captureFailed = LidEffectsOverlay.map(Other()) {} else { Issue.record("expected captureFailed") }
    }
}
