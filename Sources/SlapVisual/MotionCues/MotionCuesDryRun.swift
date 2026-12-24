// MotionCuesDryRun.swift — SLAPPER_MOTIONCUES_DRY_RUN=1 (C-app): the whole Motion Cues overlay pipeline (sprites,
// band geometry, CALayer rendering, the pause-at-rest ticker, Reduce Motion) on a synthetic 1470×956 pt @2x
// built-in display, drawn into plain off-screen CALayers. No window, no display link, no screen capture, no
// Screen Recording check (the Simple look samples nothing and keeps its dark-halo fallback). For silent automated
// checks; the ticker is a 60 Hz main-queue timer that pauses exactly like the display link.
import AppKit
import QuartzCore
import SlapCore

extension MotionCuesOverlay {
    /// The overlay on an off-screen host (see the file comment).
    public static func dryRun(settings: MotionCuesSettings) -> MotionCuesOverlay {
        MotionCuesOverlay(settings: settings, host: OffscreenMotionCuesHost())
    }

    /// Display refreshes handled and frames drawn since start (decision log of automated checks).
    public var refreshes: Int { refreshCount }
    public var frames: Int { drawCount }

    /// Dots currently laid out in the bands (both sides), for the decision log.
    public var drawnDotCount: Int { drawn?.dots.count ?? 0 }
}

@MainActor
final class OffscreenMotionCuesHost: MotionCuesHosting {
    static let display = MotionCuesDisplay(displayID: 0, size: CGSize(width: 1470, height: 956), backingScale: 2)

    func builtInDisplay() -> MotionCuesDisplay? { Self.display }

    func makeBand(on display: MotionCuesDisplay, frame: CGRect) -> MotionCuesBandSurface? {
        OffscreenMotionCuesBand(frame: frame)
    }

    func makeTicker(for band: MotionCuesBandSurface, onTick: @escaping (Double) -> Void) -> MotionCuesTicking? {
        TimerMotionCuesTicker(onTick: onTick)
    }

    func makeBackdropSampler() -> MotionCuesBackdropSampling { NoBackdropSampler() }

    /// No capture ever happens here; "granted" only lets the Simple look start with its fallback colours.
    var screenRecordingGranted: Bool { true }
    var reduceMotion: Bool { false }
    func startObserving(screensChanged: @escaping () -> Void, reduceMotionChanged: @escaping () -> Void) {}
    func stopObserving() {}
}

/// A band that is only a layer tree (never on screen).
@MainActor
final class OffscreenMotionCuesBand: MotionCuesBandSurface {
    let contentLayer = CALayer()
    let frame: CGRect

    init(frame: CGRect) {
        self.frame = frame
        contentLayer.frame = CGRect(origin: .zero, size: frame.size)
    }

    func show() {}
    func close() { contentLayer.sublayers = nil }
    func refit() -> Bool { true }
}

/// 60 Hz strict main-queue timer standing in for the display link (pauses like it: 0 fps at rest).
@MainActor
final class TimerMotionCuesTicker: MotionCuesTicking {
    private var timer: DispatchSourceTimer?
    private let onTick: (Double) -> Void
    private var last: Double?

    init(onTick: @escaping (Double) -> Void) {
        self.onTick = onTick
    }

    var isPaused: Bool = true {
        didSet {
            guard isPaused != oldValue else { return }
            isPaused ? stop() : start()
        }
    }

    func invalidate() {
        stop()
    }

    private func start() {
        last = nil
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + 1.0 / 60, repeating: 1.0 / 60, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.fire() }
        }
        timer = t
        t.resume()
    }

    private func stop() {
        timer?.cancel()
        timer = nil
    }

    private func fire() {
        let now = MonotonicClock.now()
        let dt = last.map { now - $0 } ?? 1.0 / 60
        last = now
        onTick(dt)
    }
}

@MainActor
final class NoBackdropSampler: MotionCuesBackdropSampling {
    func start(displayID: CGDirectDisplayID, onBackdrop: @escaping (MotionCueBackdrop) -> Void,
               onFailure: @escaping (String) -> Void) {
        onFailure("dry run: no screen capture (white dots with a dark halo)")
    }
    func setActive(_ active: Bool) {}
    func stop() {}
}
