// SlapPipeline.swift — sample → detector (jerk | vote) → ImpactGate → Cooldown → SlapPlanner → SoundEngine.
//
// Confined to one serial queue: AccelerometerService.queue (the queue on which onSample runs), or a private
// queue when SLAPPER_NO_SENSORS=1. Every mutation from the UI (settings, pack/planner, reset, previews,
// injected debug impacts) is posted to that queue asynchronously, so the hot path takes no locks. Results go
// back to the app through `onOutcome` / `onFlash` (called on the queue; the app hops to the main queue).
//
// v2 (phase A): the detector engine and its thresholds come from SlapperSettings (DetectorEngine +
// SensitivityScale; an engine switch rebuilds the detector); SlapPlanner replaces M1's SoundSelector (play
// modes, combo announcer lines played with play(after:channel:), escalation); planner.tick runs per sample
// batch and from a one-shot timer at the end of a combo chain (so the K.O. also plays without samples).
// The M1 gate (typing, own playback), cooldown, statistics, setActive and reset behave as before.
//
// Combo details: the chain end is judged at SlapPlanner.chainClock (sample time − the detector's peak hold),
// because a hit is counted at its trigger time but only reported a peak hold later; the timer allows for the
// report delay too. Announcer lines go through an AnnouncerQueue (one line at a time, a waiting line is
// superseded by a newer one). Switching Slap Mode off ends the chain silently and cancels waiting lines.
//
// Muted runs (SLAPPER_MUTE=1) plan with the nominal master volume, log every planned sound and play none of
// them (the engine is forced silent too: two independent layers).
//
// v2 (phase B): the shared EventArbiter (docs/ARCHITECTURE.md §4.1 hot path): after the gate, the non-mutating
// impactSuppression(at: trigger time) (plug jolt, sleep, alarm, a higher sound's window); after the cooldown and
// the planner, admit() records the slap with the same time. advanced.impactLookahead > 0 holds an accepted hit
// that long after its trigger and asks the arbiter again, so a plug that enumerates meanwhile still suppresses
// it. The gate also gets "lid moving" (LidMotionMailbox, advanced.lidMotionGuard) and counts audible loops
// (creak) as own playback (loopsAudibleUntil; loops never extend busyUntil). Scripted impacts skip the gate's
// typing and own-playback rules (no real input or output to compare with) but not "lid moving".
//
// v2 (phase C): the pipeline is also the accelerometer's fan-out point (docs/ARCHITECTURE.md §5.1): every sample
// first goes to Anti-Theft's TamperPipeline and Motion Cues' MotionSampleTap (both lock-protected, both gate
// themselves), then to the slap detector — which only runs while Slap Mode or the onboarding slap test needs it
// (the sensor may now run for Anti-Theft or Motion Cues alone). SLAPPER_DEBUG_EVENTS accel=… samples
// (ScriptedAccelerometer) enter through `handle` on this queue, exactly like sensor samples.
//
// Stream statistics use the kernel timestamp (reports may arrive in ~10 ms batches after a restart)
// and the SPU sequence counter, which counts 800 Hz base ticks: step = ReportInterval / 1250 µs.
// Only decisions are logged (peak g, jerk, tier, reason, sounds) — never raw samples.
import Foundation
import os
import SlapCore
@preconcurrency import SlapHardware
@preconcurrency import SlapAudio

/// Everything the pipeline needs from SlapperSettings, precomputed on the main actor.
struct PipelineConfig: Sendable, Equatable {
    var slapEnabled: Bool
    var engine: DetectorEngine
    var sensitivity: Double
    /// Jerk engine thresholds for the slider (SensitivityScale).
    var detector: DetectorConfig
    /// Vote engine parameters for the slider (SensitivityScale).
    var voting: VotingConfig
    /// What the gate compares against: the jerk config with ampThreshold = the active engine's threshold g
    /// (own-playback rule: peak ≥ 2 × threshold), so the vote engine is not judged by the jerk threshold.
    var gateDetector: DetectorConfig
    var gate: GateConfig
    var cooldown: Double
    var intervalUS: Int
    var muted: Bool
    /// advanced.lidMotionGuard: hits while the lid moves need ≥ GateConfig.lidOverrideG.
    var lidMotionGuard: Bool
    /// advanced.impactLookahead (s): accepted hits wait this long for a plug jolt before they play.
    var impactLookahead: Double

    init(settings: SlapperSettings, muted: Bool) {
        slapEnabled = settings.slap.enabled
        engine = settings.advanced.detectorEngine
        sensitivity = settings.slap.sensitivity
        detector = SensitivityScale.detectorConfig(slider: sensitivity)
        voting = SensitivityScale.votingConfig(slider: sensitivity)
        var g = detector
        g.ampThreshold = SensitivityScale.thresholdG(slider: sensitivity, engine: engine)
        gateDetector = g
        var gc = GateConfig()
        if !settings.advanced.typingGuard { gc.typingWindow = -.infinity }   // typing guard off
        gate = gc
        cooldown = settings.slap.cooldown
        intervalUS = settings.advanced.reportIntervalUS
        self.muted = muted
        lidMotionGuard = settings.advanced.lidMotionGuard
        let lookahead = settings.advanced.impactLookahead
        impactLookahead = lookahead.isFinite ? min(max(lookahead, 0), 0.3) : 0
    }
}

extension SlapPlannerOptions {
    /// Play mode precedence: slap.playModeOverride > packs.overrides[id].playMode > the pack's own mode
    /// (manifest playMode, else PlayMode.inferred) — the same order the 音效包 tab shows. Planned volumes use
    /// the nominal master volume; muted runs are silenced by the pipeline and the engine instead.
    init(settings: SlapperSettings, packID: String, pack: SoundPack) {
        let override = settings.packs.overrides[packID]
        self.init(playMode: settings.slap.playModeOverride ?? override?.playMode ?? pack.effectivePlayMode,
                  masterVolume: settings.general.masterVolume,
                  dynamicVolume: settings.general.dynamicVolume,
                  cooldown: settings.slap.cooldown,
                  packGain: override?.gain ?? 1,
                  announcer: settings.slap.comboAnnouncer,
                  flash: settings.slap.comboFlash)
    }
}

/// What the pipeline and the event coordinators need from the audio engine (lets them run without audio hardware).
protocol SoundOutput: AnyObject {
    var busyUntil: Double { get }
    /// Until when a loop (creak, siren) is audible: the gate's own-playback rule (loops never extend busyUntil).
    var loopsAudibleUntil: Double { get }
    func play(_ request: SoundRequest)
    func play(_ request: SoundRequest, after delay: Double, channel: SoundChannel)
    func cancelDelayed(channel: SoundChannel?)
    /// Seconds of a decoded clip at rate 1, nil if unknown (announcer line lengths).
    func clipDuration(_ url: URL) -> Double?
    func startLoop(_ id: LoopID, url: URL, gain: Float, rate: Float, fadeIn: Double)
    func updateLoop(_ id: LoopID, gain: Float, rate: Float, ramp: Double)
    func stopLoop(_ id: LoopID, fadeOut: Double)
    func duckLoop(_ id: LoopID, factor: Float, duration: Double)
    /// Starts the engine ahead of an expected sound (the lid is closing) so the close sound skips the cold start.
    func warmUp()
}

extension SoundEngine: SoundOutput {}

final class SlapPipeline: @unchecked Sendable {
    /// No samples for this long (kernel time) → treat as a restart: reset the detector, skip drop counting.
    static let gapReset = 0.5
    /// Stream statistics are published once per this many seconds of sample time.
    static let statsWindow = 1.0
    /// planner.tick from the sample stream at most this often (sample time).
    static let tickInterval = 0.02
    /// Slap-test meter updates (≈20 Hz).
    static let meterInterval = 0.05
    /// The chain-end timer fires this long after the combo chain window closed, on top of the detection
    /// latency (peak hold) and `reportAllowance`.
    static let chainEndSlack = 0.02
    /// Sample delivery after the trigger's peak hold (kernel batches): the timer judges the chain end this much
    /// further in the past than the stream does, so it never ends a chain whose next hit is still being reported.
    static let reportAllowance = 0.1
    /// Assumed announcer line length when the clip is not decoded (the longest built-in line is ≈ 2.5 s).
    static let unknownLineSeconds = 2.5

    let queue: DispatchQueue
    private let sound: any SoundOutput
    private let log: LineLogger?
    /// Phase B: the shared arbiter, event IDs and the lid-motion mailbox (nil: M1/A behaviour, e.g. tests).
    private let arbiter: SharedArbiter?
    private let ids: EventIDs
    private let lidMotion: LidMotionMailbox?
    /// Phase C sample consumers (nil in tests that do not need them).
    private let tamper: TamperPipeline?
    private let motionTap: MotionSampleTap?
    private let hidIdle: @Sendable () -> Double?
    private let clock: @Sendable () -> Double
    private let onOutcome: @Sendable (PipelineOutcome) -> Void
    private let onFlash: @Sendable (FlashIntent) -> Void
    /// Set synchronously from the main actor (not posted), so samples already queued are dropped too.
    private let activeFlag = OSAllocatedUnfairLock(initialState: true)
    /// Onboarding slap test running (also set synchronously).
    private let slapTestFlag = OSAllocatedUnfairLock(initialState: false)
    /// EnergyPolicy.slapDetectorRuns: false while the sensor runs only for Anti-Theft (armed, screen locked; lid
    /// closed) or Motion Cues although Slap Mode is on — the detector, tuned for 800 Hz, then skips the samples.
    private let detectorWantedFlag = OSAllocatedUnfairLock(initialState: true)

    // Queue-confined state.
    private var config: PipelineConfig
    private var detector: any ImpactDetecting
    /// The concrete engine behind `detector`, for live threshold updates.
    private var jerk: ImpactDetector?
    private var vote: VotingImpactDetector?
    private var gate = ImpactGate()
    private var cooldown: Cooldown
    private var planner: SlapPlanner?
    private var plannerPackID: String?
    /// (count, tier) last sent to the main actor.
    private var reportedCombo = (0, 0)
    /// One announcer line at a time (combo).
    private var announcer = AnnouncerQueue()
    private var chainTimer: DispatchSourceTimer?
    private var lastTick = -Double.infinity
    private var meterStart: Double?
    private var meterMax = 0.0
    private var lastT: Double?
    private var lastSeq: UInt16?
    private var expectedStep: Int
    private var stats = SensorStats()
    private var windowStart: Double?
    private var windowSamples = 0
    /// Accepted hits waiting out impactLookahead, by hold number.
    private var holds: [UInt64: DispatchSourceTimer] = [:]
    private var holdCount: UInt64 = 0

    init(queue: DispatchQueue,
         sound: any SoundOutput,
         config: PipelineConfig,
         log: LineLogger?,
         arbiter: SharedArbiter? = nil,
         ids: EventIDs = EventIDs(),
         lidMotion: LidMotionMailbox? = nil,
         tamper: TamperPipeline? = nil,
         motionTap: MotionSampleTap? = nil,
         hidIdle: @escaping @Sendable () -> Double? = { HIDActivity.secondsSinceLastInput() },
         clock: @escaping @Sendable () -> Double = { MonotonicClock.now() },
         onOutcome: @escaping @Sendable (PipelineOutcome) -> Void,
         onFlash: @escaping @Sendable (FlashIntent) -> Void) {
        self.queue = queue
        self.sound = sound
        self.config = config
        self.log = log
        self.arbiter = arbiter
        self.ids = ids
        self.lidMotion = lidMotion
        self.tamper = tamper
        self.motionTap = motionTap
        self.hidIdle = hidIdle
        self.clock = clock
        self.onOutcome = onOutcome
        self.onFlash = onFlash
        (detector, jerk, vote) = Self.makeDetector(config)
        cooldown = Cooldown(interval: config.cooldown)
        gate.config = config.gate
        expectedStep = Self.step(forIntervalUS: config.intervalUS)
    }

    /// Routes the service's samples into this pipeline. The closure is built here (nonisolated), so it
    /// carries no actor isolation when the service calls it on its own queue.
    func attach(to service: AccelerometerService) {
        service.onSample = { [weak self] sample in self?.handle(sample) }
    }

    // MARK: - Posted from the main actor

    func apply(_ newConfig: PipelineConfig) {
        queue.async { self.applyNow(newConfig) }
    }

    /// New slap pack (or none): a fresh planner (bags, heat and combo state start over). Pending announcer
    /// lines of the previous pack are cancelled.
    func setPlanner(pack: SoundPack?, packID: String?, options: SlapPlannerOptions?) {
        queue.async {
            self.cancelChainTimer()
            self.sound.cancelDelayed(channel: .announcer)
            self.announcer.reset()
            if let pack, let options {
                self.planner = SlapPlanner(pack: pack, options: options)
            } else {
                self.planner = nil
            }
            self.plannerPackID = packID
            self.reportModeState(force: true)
            if let p = self.planner {
                self.log?.log("planner ready pack=\(packID ?? "-") mode=\(p.options.playMode.rawValue) resolved=\(p.resolvedPlayMode.rawValue)")
            } else {
                self.log?.log("planner cleared: no slap pack")
            }
        }
    }

    /// Option changes between hits (volume, dynamic volume, cooldown, announcer, flash, play mode): the planner
    /// keeps its state.
    func updatePlannerOptions(_ options: SlapPlannerOptions) {
        queue.async {
            guard let before = self.planner?.resolvedPlayMode, self.planner?.options != options else { return }
            self.planner?.options = options
            if let after = self.planner?.resolvedPlayMode, after != before {
                self.log?.log("planner mode \(before.rawValue) -> \(after.rawValue)")
                self.armChainTimer()
                self.reportModeState(force: true)
            }
        }
    }

    /// While inactive (sensor stopped by the user) samples still queued on the accelerometer queue are
    /// dropped. Takes effect immediately, unlike the posted mutations.
    func setActive(_ on: Bool) {
        activeFlag.withLock { $0 = on }
    }

    /// EnergyPolicy.slapDetectorRuns (immediate). Turning it back on restarts the detector fresh (its gravity
    /// estimate and noise floor are stale after samples at another rate, or none).
    func setDetectorWanted(_ on: Bool) {
        let was = detectorWantedFlag.withLock { flag -> Bool in
            defer { flag = on }
            return flag
        }
        guard was != on else { return }
        queue.async {
            if on { self.detector.reset() }
            self.log?.log(on ? "slap detector on (800 Hz)" : "slap detector paused (the accelerometer runs for Anti-Theft / Motion Cues only)")
        }
    }

    /// Onboarding slap test on/off (immediate). Test hits are reported with or without Slap Mode.
    func setSlapTest(_ on: Bool) {
        slapTestFlag.withLock { $0 = on }
        if !on { queue.async { self.meterStart = nil } }
        // With Slap Mode off the detector skipped every sample until now: start it fresh.
        if on { queue.async { if !self.config.slapEnabled { self.detector.reset() } } }
    }

    /// Clears detector, cooldown, planner state and stream statistics (call before (re)starting the sensor).
    func reset() {
        queue.async {
            self.detector.reset()
            self.cooldown.reset()
            self.planner?.reset()
            self.cancelChainTimer()
            self.cancelHolds()
            self.sound.cancelDelayed(channel: .announcer)
            self.announcer.reset()
            self.reportModeState(force: false)
            self.lastT = nil
            self.lastSeq = nil
            self.windowStart = nil
            self.windowSamples = 0
            self.meterStart = nil
            self.lastTick = -.infinity
            self.stats = SensorStats()
        }
    }

    /// SLAPPER_DEBUG_EVENTS impact: skips the detector and the gate, not the cooldown or the planner.
    func inject(_ event: ImpactEvent) {
        queue.async { self.evaluate(event, injected: true) }
    }

    /// Plays a preview plan (pack picker, 測試音效) through the same output path (muted runs: logged only).
    func playPreview(_ plan: SlapPlan, packID: String) {
        queue.async {
            if plan.sounds.isEmpty {
                self.log?.log("preview pack=\(packID): nothing to play")
                return
            }
            let output = self.perform(plan.sounds, cancelWaitingLine: false)
            for s in plan.sounds {
                self.log?.log("preview pack=\(packID) " + Self.describe(s, output: output))
            }
        }
    }

    // MARK: - Queue-confined

    func handle(_ s: IMUSample) {
        guard activeFlag.withLock({ $0 }) else { return }
        if let t0 = lastT, s.t - t0 > Self.gapReset || s.t < t0 {
            // Stall, re-wake or clock discontinuity: the gravity estimate and noise floor are stale.
            detector.reset()
            stats.gaps += 1
            lastSeq = nil
            windowStart = nil
        }
        if let prev = lastSeq {
            let delta = Int(s.seq &- prev)                   // UInt16 wrap-around
            if delta > expectedStep {
                let missed = Int((Double(delta) / Double(expectedStep)).rounded()) - 1
                if missed > 0 { stats.drops += missed }
            }
        }
        lastSeq = s.seq
        lastT = s.t
        stats.samples += 1
        updateRate(at: s.t)

        tamper?.ingest(s)
        motionTap?.ingest(s)
        let testing = slapTestFlag.withLock { $0 }
        guard (config.slapEnabled && detectorWantedFlag.withLock({ $0 })) || testing else { return }
        if let event = detector.process(s) { evaluate(event, injected: false) }
        if s.t - lastTick >= Self.tickInterval || s.t < lastTick {
            lastTick = s.t
            tickPlanner(now: SlapPlanner.chainClock(latestSample: s.t, detectionLatency: detectionLatency))
        }
        if testing { updateMeter(at: s.t) }
    }

    private func updateRate(at t: Double) {
        guard let start = windowStart else {
            windowStart = t
            windowSamples = 1
            return
        }
        windowSamples += 1
        let span = t - start
        guard span >= Self.statsWindow else { return }
        stats.rateHz = Double(windowSamples - 1) / span
        if stats.rateHz > 1 { expectedStep = max(1, Int((800 / stats.rateHz).rounded())) }
        windowStart = t
        windowSamples = 1
        onOutcome(.stats(stats))
    }

    private func updateMeter(at t: Double) {
        let g = detector.lastLinearG
        guard let start = meterStart, t >= start else {
            meterStart = t
            meterMax = g
            return
        }
        meterMax = max(meterMax, g)
        guard t - start >= Self.meterInterval else { return }
        onOutcome(.slapTestLevel(g: meterMax))
        meterStart = t
        meterMax = 0
    }

    private func evaluate(_ event: ImpactEvent, injected: Bool) {
        let testing = slapTestFlag.withLock { $0 }
        let source = injected ? "debug" : "sensor"
        guard config.slapEnabled || testing else {
            log?.log(String(format: "impact ignored source=%@ peak=%.3fg: Slap Mode off", source, event.peakG))
            return
        }
        let lidMoving = config.lidMotionGuard && (lidMotion?.isMoving(at: event.time) ?? false)
        // The event is emitted after the peak-hold window (plus batching), so HIDIdleTime is re-based to the
        // impact: seconds from the last keyboard/trackpad input to the trigger. Negative = input right after
        // the knock (the key registering after its chassis vibration), which also counts as typing.
        var context: DetectorContext
        if injected {
            context = DetectorContext()
        } else {
            let emitDelay = max(0, clock() - event.time)
            context = DetectorContext(secondsSinceHIDInput: hidIdle().map { $0 - emitDelay },
                                      ownPlaybackActive: sound.busyUntil > event.time || sound.loopsAudibleUntil > event.time)
        }
        context.lidMoving = lidMoving
        if case .reject(let reason) = gate.evaluate(event, context: context, detector: config.gateDetector) {
            reject(event, reason: reason, context: context, source: source)
            return
        }
        if let reason = arbiter?.impactSuppression(at: event.time) {
            reject(event, reason: reason, context: context, source: source)
            return
        }
        guard cooldown.tryFire(at: event.time) else {
            reject(event, reason: "cooldown", context: context, source: source)
            return
        }
        if testing { onOutcome(.slapTestHit(peakG: event.peakG)) }
        guard config.slapEnabled else {
            log?.log(String(format: "impact accepted for the slap test only (Slap Mode off) source=%@ tier=%@ peak=%.3fg",
                            source, event.tier.rawValue, event.peakG))
            return
        }
        if config.impactLookahead > 0, arbiter != nil {
            hold(event, context: context, injected: injected)
            return
        }
        accept(event, context: context, injected: injected)
    }

    /// impactLookahead: the hit waits until trigger + lookahead, then asks the arbiter again (a plug noted meanwhile
    /// makes it a plug jolt).
    private func hold(_ event: ImpactEvent, context: DetectorContext, injected: Bool) {
        let wait = max(0, event.time + config.impactLookahead - clock())
        holdCount += 1
        let key = holdCount
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in self?.releaseHold(key, event, context: context, injected: injected) }
        timer.schedule(deadline: .now() + wait, repeating: .never, leeway: .milliseconds(2))
        timer.resume()
        holds[key] = timer
        log?.log(String(format: "impact held %.0f ms (impactLookahead) source=%@ peak=%.3fg", wait * 1000,
                        injected ? "debug" : "sensor", event.peakG))
    }

    private func releaseHold(_ key: UInt64, _ event: ImpactEvent, context: DetectorContext, injected: Bool) {
        guard let timer = holds.removeValue(forKey: key) else { return }
        timer.cancel()
        guard config.slapEnabled else { return }
        if let reason = arbiter?.impactSuppression(at: event.time) {
            reject(event, reason: reason, context: context, source: injected ? "debug" : "sensor")
            return
        }
        accept(event, context: context, injected: injected)
    }

    private func cancelHolds() {
        for timer in holds.values { timer.cancel() }
        holds.removeAll()
    }

    /// Gate, arbiter pre-check and cooldown passed: plan, record with the arbiter, play, report.
    private func accept(_ event: ImpactEvent, context: DetectorContext, injected: Bool) {
        let source = injected ? "debug" : "sensor"
        if let arbiter {
            let slap = SlapEvent(id: ids.next(), time: event.time, source: injected ? .debug : .accelerometer,
                                 kind: .impact(event))
            if case .suppress(let reason) = arbiter.admit(slap, priority: .impact, now: event.time) {
                reject(event, reason: reason, context: context, source: source)      // state changed since the pre-check
                return
            }
        }
        let planned = planner?.plan(for: event) ?? SlapPlan(sounds: [])
        let (sounds, superseded) = scheduleAnnouncerLines(planned.sounds)
        var plan = planned
        plan.sounds = sounds
        let output = perform(plan.sounds, cancelWaitingLine: superseded)
        let first = plan.sounds.first
        var line = String(format: "impact accepted source=%@ tier=%@ peak=%.3fg jerk=%.1fg/s intensity=%.2f engine=%@ volume=%.2f file=%@",
                          source, event.tier.rawValue, event.peakG, event.peakJerk, event.intensity,
                          config.engine.rawValue, Double(first?.request.volume ?? 0),
                          first?.request.url.lastPathComponent ?? "-")
        line += " pack=\(plannerPackID ?? "-") mode=\(planner?.resolvedPlayMode.rawValue ?? "-") key=\(first?.key ?? "-")"
        line += " output=\(first == nil ? "none" : output)"
        line += modeDetails(plan)
        line += " " + Self.describe(context)
        log?.log(line)
        if superseded { log?.log("  announcer: the waiting line was superseded (latest tier wins)") }
        for s in plan.sounds.dropFirst() { log?.log("  planned " + describe(s, requested: planned.sounds, output: output)) }

        onOutcome(.accepted(ImpactSummary(peakG: event.peakG, peakJerk: event.peakJerk, tier: event.tier,
                                          intensity: event.intensity, volume: first?.request.volume ?? 0,
                                          soundFile: first?.request.url.lastPathComponent, date: Date()),
                            modeState()))
        reportedCombo = (planner?.comboState.count ?? 0, planner?.comboState.tier ?? 0)
        if let flash = plan.flash { onFlash(flash) }
        armChainTimer()
    }

    /// " combo=3 tier=2 newTier=true heavy=false ko=false" / " level=4/19 heat=0.21" / "".
    private func modeDetails(_ plan: SlapPlan) -> String {
        guard let p = planner else { return "" }
        switch p.resolvedPlayMode {
        case .combo:
            guard let step = plan.combo else { return "" }
            return " combo=\(step.count) tier=\(step.tier) newTier=\(step.newTier) heavy=\(step.heavy) ko=\(step.ko)"
                + (plan.flash.map { String(format: " flash=%.2f", $0.strength) } ?? "")
        case .escalation:
            let n = p.pack.manifest.groups[EventKey.slap]?.files.count ?? 0
            guard n > 0 else { return "" }
            let tracker = p.escalationState
            let level = tracker.level(count: n, cooldown: p.options.cooldown)
            let heat = p.escalationHeat(at: clock()).map { String(format: " heat=%.2f", $0) } ?? ""
            return String(format: " level=%d/%d score=%.2f", level, tracker.levels(count: n), tracker.score) + heat
        default:
            return ""
        }
    }

    /// Announcer lines through the AnnouncerQueue: each waits for the line in progress, and a newer line
    /// supersedes a waiting one (also one planned earlier in the same list, which is then dropped). Returns the
    /// sounds as they will be scheduled and whether a waiting line already handed to the engine must be cancelled.
    private func scheduleAnnouncerLines(_ planned: [PlannedSound]) -> (sounds: [PlannedSound], cancelWaitingLine: Bool) {
        guard planned.contains(where: { $0.channel == .announcer }) else { return (planned, false) }
        let now = clock()
        var out: [PlannedSound] = []
        var waitingInList: Int?
        var cancelEngine = false
        for s in planned {
            guard s.channel == .announcer else { out.append(s); continue }
            let rate = Double(s.request.rate.isFinite && s.request.rate > 0 ? s.request.rate : 1)
            let seconds = (sound.clipDuration(s.request.url) ?? Self.unknownLineSeconds) / rate
            let decision = announcer.schedule(requestedDelay: s.delay, duration: seconds, now: now)
            if decision.cancelsPending {
                if let i = waitingInList { out.remove(at: i) } else { cancelEngine = true }
            }
            var line = s
            line.delay = decision.delay
            out.append(line)
            waitingInList = announcer.pending != nil ? out.count - 1 : nil
        }
        return (out, cancelEngine)
    }

    /// Plays the sounds unless muted; returns "played" or "muted" (for the log). `cancelWaitingLine`: first
    /// cancel the announcer line still waiting in the engine (superseded).
    @discardableResult
    private func perform(_ sounds: [PlannedSound], cancelWaitingLine: Bool) -> String {
        guard !config.muted else { return "muted" }
        if cancelWaitingLine { sound.cancelDelayed(channel: .announcer) }
        for s in sounds where s.request.volume > 0 {
            if s.delay > 0 {
                sound.play(s.request, after: s.delay, channel: s.channel)
            } else {
                sound.play(s.request)
            }
        }
        return "played"
    }

    /// Combo chain end at `now` (SlapPlanner.chainClock from the stream, latency-adjusted clock from the timer).
    private func tickPlanner(now: Double) {
        guard planner != nil, config.slapEnabled else { return }
        let plan = planner?.tick(now: now)
        if let plan {
            let (sounds, superseded) = scheduleAnnouncerLines(plan.sounds)
            let output = perform(sounds, cancelWaitingLine: superseded)
            if let step = plan.combo {
                log?.log("combo chain ended count=\(step.count) tier=\(step.tier) ko=\(step.ko)")
            }
            if superseded { log?.log("  announcer: the waiting line was superseded (latest tier wins)") }
            for s in sounds { log?.log("  planned " + describe(s, requested: plan.sounds, output: output)) }
        }
        let now = (planner?.comboState.count ?? 0, planner?.comboState.tier ?? 0)
        if now != reportedCombo {
            if plan == nil, now.0 == 0 {
                log?.log("combo chain ended count=0 tier=\(reportedCombo.1) ko=false")
            }
            reportedCombo = now
            onOutcome(.modeState(modeState()))
        }
    }

    /// One-shot timer just after the combo chain window, so the chain-end K.O. plays without samples.
    private func armChainTimer() {
        guard let p = planner, p.resolvedPlayMode == .combo, p.comboState.count > 0,
              let last = p.comboState.lastHit else {
            cancelChainTimer()
            return
        }
        let due = last + p.comboState.config.chainWindow + timerLag + Self.chainEndSlack
        let delay = max(0, due - clock())
        let timer: DispatchSourceTimer
        if let t = chainTimer {
            timer = t
        } else {
            timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.tickPlanner(now: self.clock() - self.timerLag)
            }
            timer.resume()
            chainTimer = timer
        }
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(5))
    }

    private func cancelChainTimer() {
        chainTimer?.cancel()
        chainTimer = nil
    }

    /// The active engine's peak hold: a hit is reported this long after its trigger time.
    private var detectionLatency: Double {
        config.engine == .vote ? config.voting.peakHold : config.detector.peakHold
    }

    /// How far in the past the timer judges the chain end (clock − timerLag): latency + report allowance.
    private var timerLag: Double { detectionLatency + Self.reportAllowance }

    private func modeState() -> SlapModeState {
        guard let p = planner else { return SlapModeState() }
        let combo = p.resolvedPlayMode == .combo
        return SlapModeState(comboCount: combo ? p.comboState.count : 0,
                             comboTier: combo ? p.comboState.tier : 0,
                             escalationHeat: p.escalationHeat(at: clock()))
    }

    private func reportModeState(force: Bool) {
        let now = (planner?.comboState.count ?? 0, planner?.comboState.tier ?? 0)
        guard force || now != reportedCombo else { return }
        reportedCombo = now
        onOutcome(.modeState(modeState()))
    }

    private func reject(_ event: ImpactEvent, reason: String, context: DetectorContext, source: String) {
        log?.log(String(format: "impact rejected reason=%@ source=%@ tier=%@ peak=%.3fg jerk=%.1fg/s %@",
                        reason, source, event.tier.rawValue, event.peakG, event.peakJerk, Self.describe(context)))
        onOutcome(.rejected(RejectSummary(peakG: event.peakG, tier: event.tier, reason: reason, date: Date())))
    }

    private func applyNow(_ c: PipelineConfig) {
        if config.slapEnabled && !c.slapEnabled {
            // Slap Mode off: the chain ends silently (no K.O.) and waiting announcer lines are dropped.
            cancelChainTimer()
            cancelHolds()
            sound.cancelDelayed(channel: .announcer)
            announcer.reset()
            planner?.reset()
            reportModeState(force: true)
            log?.log("Slap Mode off: combo chain reset, waiting announcer lines cancelled")
        }
        if !config.slapEnabled && c.slapEnabled {
            detector.reset()             // it skipped the samples while Slap Mode was off (stale gravity / noise floor)
        }
        if c.engine != config.engine {
            (detector, jerk, vote) = Self.makeDetector(c)
            log?.log("detector engine -> \(c.engine.rawValue) (rebuilt, warming up)")
        } else {
            if c.detector != config.detector { jerk?.config = c.detector }
            // Live threshold change: no reset, no new warm-up (VotingImpactDetector supports it).
            if c.voting.minAmplitude != config.voting.minAmplitude { vote?.config.minAmplitude = c.voting.minAmplitude }
        }
        if c.gate != config.gate { gate.config = c.gate }
        if c.cooldown != config.cooldown { cooldown.interval = c.cooldown }
        if c.intervalUS != config.intervalUS { expectedStep = Self.step(forIntervalUS: c.intervalUS) }
        config = c
    }

    private static func makeDetector(_ c: PipelineConfig) -> (any ImpactDetecting, ImpactDetector?, VotingImpactDetector?) {
        switch c.engine {
        case .jerk:
            let d = ImpactDetector(config: c.detector)
            return (d, d, nil)
        case .vote:
            let d = VotingImpactDetector(config: c.voting)
            return (d, nil, d)
        }
    }

    static func step(forIntervalUS us: Int) -> Int { max(1, Int((Double(us) / 1250).rounded())) }

    static func describe(_ s: PlannedSound, output: String) -> String {
        String(format: "key=%@ delay=%.2fs channel=%@ volume=%.2f rate=%.2f file=%@ output=%@",
               s.key, s.delay, s.channel.rawValue, Double(s.request.volume), Double(s.request.rate),
               s.request.url.lastPathComponent, output)
    }

    /// As above, plus the requested delay and the line's length when the AnnouncerQueue made it wait.
    private func describe(_ s: PlannedSound, requested: [PlannedSound], output: String) -> String {
        var text = Self.describe(s, output: output)
        guard s.channel == .announcer else { return text }
        if let r = requested.first(where: { $0.request.url == s.request.url && $0.key == s.key }), s.delay > r.delay + 0.0005 {
            text += String(format: " (waits for the previous line; requested %.2fs)", r.delay)
        }
        let seconds = sound.clipDuration(s.request.url).map { $0 / Double(max(s.request.rate, 0.25)) }
        text += seconds.map { String(format: " length=%.2fs", $0) } ?? " length=?"
        return text
    }

    private static func describe(_ c: DetectorContext) -> String {
        let idle = c.secondsSinceHIDInput.map { String(format: "%.3fs", $0) } ?? "n/a"
        return "hidIdle=\(idle) ownPlayback=\(c.ownPlaybackActive) lidMoving=\(c.lidMoving)"
    }
}
