// VisualCoordinator.swift — Vehicle Motion Cues and Lid Effects (docs/ARCHITECTURE.md §5.8, §5.9; phase C). Main actor.
//   Motion Cues   accelerometer → MotionSampleTap (1/60 s means, batched to main) → MotionCueModel.ingest; the overlay
//                 steps the model once per display refresh (frameProvider) and pauses at rest (0 fps); a sample that
//                 asks for motion wakes it. Runs while EnergyPolicy.motionCuesActive (on, screen unlocked, not
//                 asleep, lid open, no Low Power Mode) and the overlay found a usable built-in display.
//   Lid Effects   las readings → LidAngleMailbox → a 60 Hz main timer → LidEffectModel.update → overlay.render, only
//                 while the lid is below engageAngle + 5° or the fold is still visible; the timer stops otherwise
//                 (the 10 Hz lid updates restart it), and also once the lid rests at a slight fold
//                 (LidEffectModel.isResting: a Mac used at 80–89° runs no overlay and no capture) until it moves. Prepared (ScreenCaptureKit, preflight only — never a prompt)
//                 while EnergyPolicy.lidEffectsActive; torn down otherwise.
//   Exclusion     Motion Cues on → Lid Effects folding pauses ("lid effects paused (motion cues)"), SlapMac's rule
//                 (EnergyPolicy.lidEffectsActive).
//   Screen Recording  permissions.screenRecording from CGPreflightScreenCaptureAccess (never prompts); the prompt is
//                 requestScreenRecording, from the user's click only.
// SLAPPER_MOTIONCUES_DRY_RUN / SLAPPER_LIDFX_DRY_RUN: the same pipelines drawn off-screen (no window, no capture), for
// silent automated checks. Decision lines only (state changes and ≤ 1 Hz summaries), never raw samples.
import AppKit
import Foundation
import SlapCore
@preconcurrency import SlapVisual

@MainActor
final class VisualCoordinator {
    /// The fold is tracked at the render rate below engageAngle + this margin (or while still visible).
    static let trackingMargin = 5.0
    /// A hinge reading older than this is not used (the las stopped): the fold fades out.
    static let staleReading = 0.5
    static let renderHz = 60.0
    /// Motion summaries in the log at most this often while the dots move.
    static let summaryInterval = 1.0

    private let environment: AppEnvironment
    private let model: SlapperModel
    private let log: LineLogger
    private let motionTap: MotionSampleTap
    private let lidAngles: LidAngleMailbox
    private let previewCreak: () -> Void

    private var settings: SlapperSettings
    private var context = SystemContext()
    // Motion Cues
    private var cueModel: MotionCueModel
    private var cues: MotionCuesOverlay?
    private var cuesRunning = false
    private var cuesLine: String?
    private var cuesSettledLogged = false
    private var cuesWasMoving = false
    private var lastCueSummary = -Double.infinity
    private var cueSamples = 0
    // Lid Effects
    private var fxModel: LidEffectModel
    private var fx: LidEffectsOverlay?
    private var fxActive = false
    private var fxLine: String?
    private var fxTimer: DispatchSourceTimer?
    private var fxLastStep: Double?
    private var fxVisible = false
    private var fxRestLogged = false
    private var fxPeak = 0.0
    private var fxFrames = 0
    private var screenRecordingAsked = false
    private var didShutdown = false

    init(environment: AppEnvironment, model: SlapperModel, log: LineLogger, motionTap: MotionSampleTap,
         lidAngles: LidAngleMailbox, previewCreak: @escaping () -> Void) {
        self.environment = environment
        self.model = model
        self.log = log
        self.motionTap = motionTap
        self.lidAngles = lidAngles
        self.previewCreak = previewCreak
        settings = model.settings
        cueModel = MotionCueModel(settings: model.settings.motionCues, seed: UInt64(truncatingIfNeeded: getpid()))
        fxModel = LidEffectModel(settings: model.settings.lidEffects)
    }

    // MARK: - State

    /// Settings or the system context changed (AppController.updateEnergy): start / pause / stop both effects.
    func update(settings new: SlapperSettings, context: SystemContext, reason: String) {
        guard !didShutdown else { return }
        let old = settings
        settings = new
        self.context = context
        if new.motionCues != old.motionCues {
            cueModel.settings = new.motionCues
            cues?.apply(new.motionCues)
        }
        if new.lidEffects != old.lidEffects { fxModel.apply(new.lidEffects) }
        updateMotionCues(reason: reason)
        updateLidEffects(reason: reason)
        refreshScreenRecording()
    }

    private func updateMotionCues(reason: String) {
        let active = EnergyPolicy.motionCuesActive(settings, context)
        var line: String
        if !settings.motionCues.enabled {
            line = "motion cues off"
        } else if !active {
            line = "motion cues paused (\(Self.pauseReason(context)))"
        } else {
            line = "motion cues on"
        }
        if active && !cuesRunning {
            let overlay = cues ?? makeCuesOverlay()
            cues = overlay
            overlay.apply(settings.motionCues)
            if overlay.start() {
                cuesRunning = true
                cueModel.screenAspect = overlay.screenAspect ?? MotionCueModel.defaultScreenAspect
                motionTap.setActive(true)
                line += String(format: " look=%@ dots/side=%d size=%.0fpt %@ aspect=%.2f%@", settings.motionCues.look.rawValue,
                               MotionCueModel.dotsPerSide(settings.motionCues), settings.motionCues.size,
                               settings.motionCues.sensitivity.rawValue, cueModel.screenAspect,
                               environment.motionCuesDryRun ? " (dry run: off-screen layers, no window)" : "")
            } else {
                line = settings.motionCues.look == .simple && !ScreenCaptureAccess.isGranted && !environment.motionCuesDryRun
                    ? "motion cues not shown (Simple needs Screen Recording)"
                    : "motion cues not shown (no usable built-in display: lid closed or external display only)"
            }
        } else if !active && cuesRunning {
            stopCues()
        }
        if line != cuesLine {
            cuesLine = line
            log.log(line + " (\(reason))")
        }
    }

    private func makeCuesOverlay() -> MotionCuesOverlay {
        let overlay = environment.motionCuesDryRun ? MotionCuesOverlay.dryRun(settings: settings.motionCues)
                                                   : MotionCuesOverlay(settings: settings.motionCues)
        overlay.frameProvider = { [weak self] dt in self?.stepCues(dt) ?? MotionCueFrame(dots: [], heading: 0, speed: 0) }
        overlay.onBackdropFailure = { [weak self] why in self?.log.log("motion cues backdrop: \(why)") }
        return overlay
    }

    private func stopCues() {
        motionTap.setActive(false)
        cues?.stop()
        cuesRunning = false
        cuesWasMoving = false
        log.log("motion cues overlay stopped (\(cues?.frames ?? 0) frames drawn, \(cueSamples) samples)")
    }

    /// MotionSampleTap batch (main).
    func motionSamples(_ batch: [IMUSample]) {
        guard cuesRunning, !didShutdown else { return }
        for s in batch { cueModel.ingest(s) }
        cueSamples += batch.count
        if !cuesSettledLogged, cueModel.isSettled {
            cuesSettledLogged = true
            log.log("motion cues: gravity baseline settled (keep the Mac steady → done)")
        }
        if cueModel.isActive { cues?.wake() }
    }

    /// frameProvider: one model step per display refresh.
    private func stepCues(_ dt: Double) -> MotionCueFrame {
        let frame = cueModel.step(dt: dt)
        let moving = frame.speed > MotionCueModel.activeSpeed
        let now = MonotonicClock.now()
        if moving != cuesWasMoving || (moving && now - lastCueSummary >= Self.summaryInterval) {
            lastCueSummary = now
            let v = cueModel.flowVelocity
            log.log(String(format: "motion cues %@ speed=%.2f heading=%.0f° flow x=%+.2f y=%+.2f (%@) dots=%d frames=%d",
                           moving ? "moving" : "at rest", frame.speed, frame.heading * 180 / .pi, v.x, v.y,
                           Self.flowWords(v), frame.dots.count, cues?.frames ?? 0))
            cuesWasMoving = moving
        }
        return frame
    }

    /// "down (accelerating)", "up (braking)", "right (turning left)"… from the screen-space flow.
    nonisolated static func flowWords(_ v: (x: Double, y: Double)) -> String {
        var parts: [String] = []
        if abs(v.y) >= 0.01 { parts.append(v.y > 0 ? "down: accelerating" : "up: braking") }
        if abs(v.x) >= 0.01 { parts.append(v.x > 0 ? "right: turning left" : "left: turning right") }
        return parts.isEmpty ? "still" : parts.joined(separator: ", ")
    }

    nonisolated static func pauseReason(_ c: SystemContext) -> String {
        if c.screenLocked { return "screen locked" }
        if c.lowPowerMode { return "Low Power Mode" }
        if c.asleep { return "asleep" }
        if c.lidClosed { return "lid closed" }
        return "not allowed"
    }

    func recenterMotionCues() {
        cueModel.recenter()
        cuesSettledLogged = cueModel.isSettled
        log.log("motion cues recentered (\(cueModel.isSettled ? "steady: baseline taken" : "settling: keep the Mac steady"))")
        cues?.wake()
    }

    // MARK: - Lid Effects

    private func updateLidEffects(reason: String) {
        let wanted = settings.lidEffects.enabled && settings.lidEffects.style != .none
        let active = EnergyPolicy.lidEffectsActive(settings, context)
        let line: String
        if !settings.lidEffects.enabled {
            line = "lid effects off"
        } else if settings.lidEffects.style == .none {
            line = "lid effects: style None (no fold\(settings.lid.creakEnabled ? "; the lid creak plays" : ""))"
        } else if wanted && settings.motionCues.enabled {
            line = "lid effects paused (motion cues)"
        } else if !active {
            line = "lid effects paused (\(Self.pauseReason(context)))"
        } else if !environment.lidEffectsDryRun && !ScreenCaptureAccess.isGranted {
            line = "lid effects waiting for Screen Recording (not granted; 設定 › 畫面效果 asks on click)"
        } else {
            line = "lid effects on style=\(settings.lidEffects.style.rawValue) \(settings.lidEffects.customization.rawValue) engage=\(Int(settings.lidEffects.engageAngle))°\(environment.lidEffectsDryRun ? " (dry run: synthetic desktop, no window, no capture)" : "")"
        }
        let canRun = active && (environment.lidEffectsDryRun || ScreenCaptureAccess.isGranted)
        if canRun && !fxActive {
            fxActive = true
            let overlay = fx ?? (environment.lidEffectsDryRun ? LidEffectsOverlay.dryRun() : LidEffectsOverlay())
            fx = overlay
            overlay.log = { [log] in log.log($0) }
            fxModel.reset()
            Task { @MainActor [weak self] in
                do {
                    try await overlay.prepare()
                } catch {
                    self?.log.log("lid effects prepare failed: \(error)")
                }
                self?.lidMoved()
            }
        } else if !canRun && fxActive {
            stopFx()
        }
        if line != fxLine {
            fxLine = line
            log.log(line + " (\(reason))")
        }
    }

    private func stopFx() {
        fxActive = false
        stopFxTimer()
        fx?.render(.hidden)
        fx?.tearDown()
        fxModel.reset()
        if fxVisible { logFold(visible: false) }
        fxVisible = false
    }

    /// The 10 Hz lid updates (AppController.handleLidLive): start the render timer when the fold may show.
    func lidMoved() {
        guard fxActive, fx?.isPrepared == true, fxTimer == nil else { return }
        guard let reading = freshReading(), reading.angle < settings.lidEffects.engageAngle + Self.trackingMargin,
              fxModel.wouldWake(at: reading.angle) else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now(), repeating: 1 / Self.renderHz, leeway: .milliseconds(2))
        t.setEventHandler(handler: AppController.onMain { [weak self] in self?.renderFold() })
        t.resume()
        fxTimer = t
        fxLastStep = nil
    }

    private func freshReading() -> LidReading? {
        guard let r = lidAngles.latest, MonotonicClock.now() - r.t < Self.staleReading else { return nil }
        return r
    }

    private func renderFold() {
        guard fxActive, let fx else {
            stopFxTimer()
            return
        }
        let now = MonotonicClock.now()
        let dt = fxLastStep.map { min(max(now - $0, 0), 0.1) } ?? 1 / Self.renderHz
        fxLastStep = now
        let reading = freshReading()
        let angle = reading?.angle ?? .infinity                    // no reading: unfold
        let frame = fxModel.update(angle: angle.isFinite ? angle : settings.lidEffects.engageAngle + 90, dt: dt)
        fx.render(frame)
        fxFrames += 1
        let visible = fxModel.isVisible
        if visible { fxPeak = max(fxPeak, frame.progress) }
        if visible != fxVisible {
            fxVisible = visible
            logFold(visible: visible, frame: frame, angle: reading?.angle)
        }
        if !visible, angle >= settings.lidEffects.engageAngle + Self.trackingMargin || fxModel.isResting {
            if fxModel.isResting, !fxRestLogged {
                fxRestLogged = true
                log.log(String(format: "lid effects: lid resting at %.1f° (slight fold); overlay and capture stay off until it moves", angle))
            }
            stopFxTimer()
        }
        if !fxModel.isResting { fxRestLogged = false }
    }

    private func logFold(visible: Bool, frame: LidEffectFrame? = nil, angle: Double? = nil) {
        if visible {
            fxPeak = frame?.progress ?? 0
            fxFrames = 0
            log.log(String(format: "lid effects fold starts at %@ (tilt %.1f°, blur %.2f, shade %.2f)",
                           angle.map { String(format: "%.1f°", $0) } ?? "?", frame?.tiltDegrees ?? 0,
                           frame?.blurOpacity ?? 0, frame?.shadeOpacity ?? 0))
        } else {
            log.log(String(format: "lid effects fold over (peak progress %.2f, %d frames rendered%@)", fxPeak, fxFrames,
                           fx?.isShowing == true ? "" : ", overlay hidden"))
        }
    }

    private func stopFxTimer() {
        fxTimer?.cancel()
        fxTimer = nil
    }

    /// ▶ 播放預覽 (the settings card animates itself): log it, and let the creak be heard when it is part of the effect.
    func playLidEffectPreview() {
        log.log("lid effects preview played on the settings card (no capture)\(settings.lid.creakEnabled ? "; creak preview" : "")")
        if settings.lid.creakEnabled { previewCreak() }
    }

    // MARK: - Screen Recording

    /// The user's 允許螢幕錄製… click: the only place CGRequestScreenCaptureAccess is reached.
    func requestScreenRecording() {
        if environment.safeMode || environment.lidEffectsDryRun || environment.motionCuesDryRun {
            log.log("screen recording: not requested (SLAPPER_SAFE_MODE or an overlay dry run)")
            return
        }
        let granted = ScreenCaptureAccess.request()
        screenRecordingAsked = true
        log.log("screen recording: \(granted ? "granted" : "not granted yet (macOS applies a new grant after Slapper is reopened)")")
        if !granted {
            model.setNotice(AppNotice(id: "screen-recording", kind: .info,
                                      text: Self.screenRecordingNoticeText(settings),
                                      action: .openScreenRecordingSettings))
        }
        refreshScreenRecording()
    }

    /// "允許螢幕錄製後，請從選單列 ✋ 按「結束 Slapper」再重新打開，畫面效果才會生效。", naming the features that need it.
    nonisolated static func screenRecordingNoticeText(_ s: SlapperSettings) -> String {
        let fx = s.lidEffects.enabled && s.lidEffects.style != .none
        let simple = s.motionCues.enabled && s.motionCues.look == .simple
        let what = fx && simple ? "畫面效果和暈車輔助的「簡約」外觀" : simple ? "暈車輔助的「簡約」外觀" : "畫面效果"
        return "允許螢幕錄製後，請從選單列 ✋ 按「結束 Slapper」再重新打開，\(what)才會生效。"
    }

    private func refreshScreenRecording() {
        let needed = PermissionUILogic.screenRecordingNeeded(settings)
        let status: PermissionStatus = !needed ? .notNeeded
            : (ScreenCaptureAccess.isGranted ? .granted : (screenRecordingAsked ? .denied : .unknown))
        if model.permissions.screenRecording != status { model.permissions.screenRecording = status }
        if status != .denied { model.removeNotice(id: "screen-recording") }
    }

    // MARK: - Quit

    func shutdown() {
        guard !didShutdown else { return }
        didShutdown = true
        if cuesRunning { stopCues() }
        if fxActive { stopFx() }
    }
}
