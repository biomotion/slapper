// ScreenCapture.swift — Screen Recording permission and a minimal ScreenCaptureKit stream of one display
// (Lid Effects; Motion Cues "Simple" samples it at ≤ 4 fps).
//
// Permission flow (docs/ARCHITECTURE.md §10): CGPreflightScreenCaptureAccess() to check; CGRequestScreenCaptureAccess()
// ONLY from the user's click on "允許螢幕錄製" (it shows the system prompt once; afterwards the user must enable
// Slapper in System Settings › Privacy & Security › Screen & System Audio Recording and relaunch). The pinned
// designated requirement keeps the grant across rebuilds. The app must be launched with `open` (TCC identity).
//
// DesktopCapture never prompts: start() checks the preflight first and throws .screenRecordingDenied without
// touching ScreenCaptureKit. Frames are IOSurface-backed BGRA buffers (display P3, no cursor) handed to onFrame on
// a private queue and never retained here; this app's own windows are excluded by the content filter (our
// overlays also use sharingType .none). Nothing is written to disk.
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

public enum ScreenCaptureAccess {
    /// CGPreflightScreenCaptureAccess(): never prompts.
    public static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt (first time) and returns the current grant. User action only.
    @discardableResult
    public static func request() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    /// System Settings › Privacy & Security › Screen & System Audio Recording.
    public static let systemSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    /// Opens System Settings at Screen Recording (x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture).
    public static func openSystemSettings() {
        NSWorkspace.shared.open(systemSettingsURL)
    }
}

public enum DesktopCaptureError: Error, Equatable {
    /// CGPreflightScreenCaptureAccess() is false (start() never prompts).
    case screenRecordingDenied
    /// No shareable display with this CGDirectDisplayID (unplugged, asleep, clamshell).
    case displayNotFound(UInt32)
    /// ScreenCaptureKit refused or stopped the stream.
    case streamFailed(String)
}

/// One display's frames as IOSurface-backed CVPixelBuffers on a private queue, excluding this app's windows.
public final class DesktopCapture {
    public static let fpsRange: ClosedRange<Double> = 1...60
    public static let scaleRange: ClosedRange<Double> = 0.25...1
    /// Used for a non-finite fps.
    public static let defaultFPS: Double = 30
    /// SCStream buffers in flight (its minimum; the default 8 would hold ~180 MB at native resolution).
    public static let queueDepth = 3

    public let displayID: UInt32
    /// Fraction of the native pixel size (clamped to scaleRange).
    public let scale: Double

    /// Called on the capture queue when ScreenCaptureKit stops the stream on its own (display gone,
    /// permission revoked …). Not called for stop().
    public var onStop: ((Error) -> Void)? {
        get { lock.withLock { _onStop } }
        set { lock.withLock { _onStop = newValue } }
    }

    /// Test seam: the permission check start() performs before touching ScreenCaptureKit.
    var permission: () -> Bool = { ScreenCaptureAccess.isGranted }

    let queue = DispatchQueue(label: "slapper.capture", qos: .userInteractive)

    private enum State {
        case idle
        case starting(cancelled: Bool)
        case running(SCStream, StreamOutput)
    }

    /// A display's content filter (this app excluded) and the delivered pixel size.
    private typealias Resolved = (filter: SCContentFilter, size: (width: Int, height: Int))

    private let lock = NSLock()
    private var state: State = .idle
    private var prepared: Resolved?
    private var _fps: Double
    private var _onFrame: ((CVPixelBuffer) -> Void)?
    private var _onStop: ((Error) -> Void)?
    private var _frameSize: (width: Int, height: Int)?

    /// `displayID` = CGDirectDisplayID; `fps` 1...60; `scale` 0.25...1 of the native resolution.
    public init(displayID: UInt32, fps: Double, scale: Double) {
        self.displayID = displayID
        self.scale = Self.clampScale(scale)
        _fps = Self.clampFPS(fps)
    }

    /// Latest frame callback (on the capture queue). Implementations must not retain buffers beyond the callback.
    public var onFrame: ((CVPixelBuffer) -> Void)? {
        get { lock.withLock { _onFrame } }
        set { lock.withLock { _onFrame = newValue } }
    }

    public var fps: Double { lock.withLock { _fps } }

    /// True while the stream runs (after start() returned, until stop() or a stream error).
    public var isRunning: Bool {
        lock.withLock { if case .running = state { return true } else { return false } }
    }

    /// Pixel size of the delivered frames once the stream was configured.
    public var frameSize: CGSize? {
        lock.withLock { _frameSize.map { CGSize(width: $0.width, height: $0.height) } }
    }

    /// Resolves the display and the content filter ahead of start() (one ScreenCaptureKit query, no frames), so
    /// start() only has to create the stream. Throws .screenRecordingDenied without touching ScreenCaptureKit.
    public func prepare() async throws {
        guard permission() else { throw DesktopCaptureError.screenRecordingDenied }
        let resolved = try await resolve()
        lock.withLock { prepared = resolved }
    }

    /// Forgets the prepared filter (the displays changed); the next start() resolves again.
    public func invalidate() {
        lock.withLock { prepared = nil }
    }

    /// Starts the stream (no-op while starting or running). Throws .screenRecordingDenied without touching
    /// ScreenCaptureKit when the preflight says no, so it can never trigger the system prompt.
    public func start() async throws {
        guard permission() else { throw DesktopCaptureError.screenRecordingDenied }
        let begin: Bool = lock.withLock {
            guard case .idle = state else { return false }
            state = .starting(cancelled: false)
            return true
        }
        guard begin else { return }

        var stream: SCStream?
        var output: StreamOutput?
        do {
            // A prepared filter can go stale (display reconfigured): one fresh attempt after it fails.
            var candidate = lock.withLock { prepared }
            for attempt in 0..<2 {
                let resolved: Resolved
                if let candidate { resolved = candidate } else { resolved = try await resolve() }
                let (filter, size) = (resolved.filter, resolved.size)
                let out = StreamOutput(owner: self)
                let s = SCStream(filter: filter, configuration: Self.configuration(size: size, fps: fps), delegate: out)
                do {
                    try s.addStreamOutput(out, type: .screen, sampleHandlerQueue: queue)
                    lock.withLock { _frameSize = size }
                    try await s.startCapture()
                    stream = s
                    output = out
                    break
                } catch where attempt == 0 && candidate != nil {
                    try? s.removeStreamOutput(out, type: .screen)
                    candidate = nil
                    lock.withLock { prepared = nil }
                }
            }
        } catch {
            lock.withLock { state = .idle }
            if let error = error as? DesktopCaptureError { throw error }
            throw DesktopCaptureError.streamFailed(String(describing: error))
        }
        guard let stream, let output else {
            lock.withLock { state = .idle }
            throw DesktopCaptureError.streamFailed("stream did not start")
        }

        let cancelled: Bool = lock.withLock {
            if case .starting(cancelled: true) = state {
                state = .idle
                return true
            }
            state = .running(stream, output)
            return false
        }
        if cancelled {                              // stop() came while we were starting
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(output, type: .screen)
        }
    }

    /// Stops the stream; frames still in flight are dropped. Safe to call at any time.
    public func stop() async {
        let running: (SCStream, StreamOutput)? = lock.withLock {
            switch state {
            case .idle:
                return nil
            case .starting:
                state = .starting(cancelled: true)
                return nil
            case .running(let stream, let output):
                state = .idle
                return (stream, output)
            }
        }
        guard let (stream, output) = running else { return }
        try? await stream.stopCapture()
        try? stream.removeStreamOutput(output, type: .screen)
    }

    public func setFrameRate(_ fps: Double) {
        let value = Self.clampFPS(fps)
        let target: (SCStream, (width: Int, height: Int))? = lock.withLock {
            _fps = value
            guard case .running(let stream, _) = state, let size = _frameSize else { return nil }
            return (stream, size)
        }
        guard let (stream, size) = target else { return }
        stream.updateConfiguration(Self.configuration(size: size, fps: value)) { _ in }
    }

    /// One ScreenCaptureKit query: the display, this app's windows to exclude, the pixel size.
    private func resolve() async throws -> Resolved {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw DesktopCaptureError.streamFailed(String(describing: error))
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw DesktopCaptureError.displayNotFound(displayID)
        }
        let filter = Self.filter(display: display, content: content)
        let info = SCShareableContent.info(for: filter)
        let size = Self.outputSize(points: info.contentRect.size, pointPixelScale: Double(info.pointPixelScale),
                                   scale: scale)
        return (filter, size)
    }

    // MARK: - Stream callbacks (capture queue)

    fileprivate func deliver(_ buffer: CVPixelBuffer, from stream: SCStream) {
        let handler: ((CVPixelBuffer) -> Void)? = lock.withLock {
            guard case .running(let current, _) = state, current === stream else { return nil }
            return _onFrame
        }
        handler?(buffer)
    }

    fileprivate func streamDidStop(_ stream: SCStream, error: Error) {
        let handler: ((Error) -> Void)? = lock.withLock {
            guard case .running(let current, _) = state, current === stream else { return nil }
            state = .idle
            return _onStop
        }
        handler?(error)
    }

    // MARK: - Pure helpers

    static func clampFPS(_ fps: Double) -> Double {
        guard fps.isFinite else { return defaultFPS }
        return min(max(fps, fpsRange.lowerBound), fpsRange.upperBound)
    }

    static func clampScale(_ scale: Double) -> Double {
        guard scale.isFinite else { return scaleRange.upperBound }
        return min(max(scale, scaleRange.lowerBound), scaleRange.upperBound)
    }

    /// Delivered pixel size: points × pointPixelScale × scale, rounded to even numbers (≥ 2).
    static func outputSize(points: CGSize, pointPixelScale: Double, scale: Double) -> (width: Int, height: Int) {
        let pps = pointPixelScale.isFinite && pointPixelScale > 0 ? pointPixelScale : 1
        let s = clampScale(scale)
        func even(_ v: Double) -> Int {
            guard v.isFinite, v > 0 else { return 2 }
            return max(2, Int((v / 2).rounded()) * 2)
        }
        return (even(Double(points.width) * pps * s), even(Double(points.height) * pps * s))
    }

    /// minimumFrameInterval for `fps` (clamped).
    static func frameInterval(fps: Double) -> CMTime {
        CMTime(seconds: 1 / clampFPS(fps), preferredTimescale: 600)
    }

    static func configuration(size: (width: Int, height: Int), fps: Double) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = size.width
        c.height = size.height
        c.minimumFrameInterval = frameInterval(fps: fps)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.displayP3
        c.showsCursor = false                       // the real cursor stays on top of the overlay
        c.queueDepth = queueDepth
        c.scalesToFit = true
        c.capturesAudio = false
        c.backgroundColor = CGColor.black
        return c
    }

    /// The display without this process's windows: excluding the application covers windows created later
    /// (the overlay itself); when the app is not listed, its current windows are excluded one by one.
    static func filter(display: SCDisplay, content: SCShareableContent) -> SCContentFilter {
        let pid = ProcessInfo.processInfo.processIdentifier
        let ours = content.applications.filter { $0.processID == pid }
        if !ours.isEmpty {
            return SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
        }
        let windows = content.windows.filter { $0.owningApplication?.processID == pid }
        return SCContentFilter(display: display, excludingWindows: windows)
    }

    /// Only `.complete` frames carry new content (idle / blank / suspended frames are skipped).
    static func isCompleteFrame(status raw: Int?) -> Bool {
        guard let raw, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    /// The image buffer of a complete screen frame, else nil.
    static func completeFrame(in sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              isCompleteFrame(status: attachments.first?[.status] as? Int) else { return nil }
        return CMSampleBufferGetImageBuffer(sampleBuffer)
    }
}

extension DesktopCapture: @unchecked Sendable {}

/// SCStream output + delegate; forwards to the owning DesktopCapture (weak, so the stream never keeps it alive).
private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    weak var owner: DesktopCapture?

    init(owner: DesktopCapture) {
        self.owner = owner
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let owner, let buffer = DesktopCapture.completeFrame(in: sampleBuffer) else { return }
        owner.deliver(buffer, from: stream)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        owner?.streamDidStop(stream, error: error)
    }
}
