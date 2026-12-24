// LidCoordinator.swift — the hinge angle path (docs/ARCHITECTURE.md §5.4, §13), confined to the las queue:
//   LidAngleService readings (every poll, repeats included) → LidMotionEstimator → LidOpenCloseDetector
//   (→ .lid events to the EventHub) and CreakModel (→ the creak loop: startLoop / updateLoop / stopLoop);
//   isMoving → the slap gate's mailbox (LidMotionMailbox); angle / phase / moving → the main actor at ≤ 10 Hz.
// The clamshell message (PowerCoordinator) is the detector's fallback input.
//
// Opens that may not play yet (dark wake: System Capabilities without Graphics|Audio, a clamshell that still
// reads closed, a hinge below 8° — LidOpenFilter) are held back BEFORE the detector commits them: the step runs
// on a copy and the detector stays closed, so the next las reading (or a retry on didWake / full wake for a held
// clamshell edge) can still produce the open. Committing first and filtering in the hub left the detector .open
// and lost the open sound for good.
//
// Read-only: the service only opens the las with kIOHIDOptionsTypeNone and polls GetReport (SlapHardware).
// SLAPPER_NO_SENSORS=1: there is no service; SLAPPER_DEBUG_EVENTS lid.angle=… items drive the same path through
// a simulated poller that repeats the latest scripted angle at the poll rate (as the real las is polled faster
// than it refreshes). Scripted readings are stamped when they reach the las queue, like GetReport readings, so a
// late timer can never make time run backwards for the estimator. Once an angle has been scripted, real readings
// are ignored for the rest of the run.
//
// Wrap-around: a fully closed lid reads 0.00° or 359.99° (a −0.01° reading wraps; seen on this Mac while closed:
// 0.0 ↔ 360.0). Readings above 270° are taken as negative and clamped to 0 (`hingeAngle`), otherwise the jump
// would look like a 3600°/s opening.
//
// Muted runs log the creak decisions (start, ≤ 4 Hz gain/rate, stop) and never call the engine.
//
// Phase C: every reading (after the wrap-around fix and the estimator) also goes to Anti-Theft's TamperPipeline
// (hinge trigger; it gates itself while not armed) and to the LidAngleMailbox that Lid Effects renders from.
// The 0°/359.99° wrap is normalised HERE, not in LidAngleReport: the decoder stays a faithful 0…360 reading of
// the HID descriptor (slapper-hwcheck shows raw values), and every app consumer gets its angles from this queue.
import Foundation
import os
import SlapCore
@preconcurrency import SlapHardware
@preconcurrency import SlapAudio

/// "The lid is moving" for the slap gate (DetectorContext.lidMoving), written on the las queue, read on the
/// accelerometer queue. A movement episode runs from its first moving reading to `hold` after its last one.
final class LidMotionMailbox: Sendable {
    /// A hit this long before the first moving reading still counts (the estimator needs ≥ 0.5° to see motion).
    static let lead = 0.2
    /// …and this long after the last moving reading (poll interval + detection latency).
    static let hold = 0.35

    private struct Episode: Sendable { var since: Double; var until: Double }
    private let state = OSAllocatedUnfairLock<Episode?>(initialState: nil)

    func update(moving: Bool, at t: Double) {
        guard moving, t.isFinite else { return }
        state.withLock { e in
            if let current = e, t <= current.until + 0.05 {
                e = Episode(since: current.since, until: t + Self.hold)
            } else {
                e = Episode(since: t, until: t + Self.hold)
            }
        }
    }

    func isMoving(at t: Double) -> Bool {
        guard t.isFinite, let e = state.withLock({ $0 }) else { return false }
        return t >= e.since - Self.lead && t <= e.until
    }

    func clear() { state.withLock { $0 = nil } }
}

/// Lid state for the menu bar / settings (main actor).
struct LidLiveUpdate: Sendable, Equatable {
    var angle: Double?
    var phase: LidPhase?
    var moving: Bool
    var closed: Bool
}

/// Registry inputs of the open filter (LidOpenFilter), read on the las queue; absent without hardware.
struct LidWakeState: Sendable, Equatable {
    var capabilities: UInt32?
    var clamshellClosed: Bool?
}

/// The settings the las queue needs (posted from the main actor).
struct LidCoordinatorSettings: Sendable, Equatable {
    var lid: LidModeSettings
    var masterVolume: Double

    init(_ s: SlapperSettings) {
        lid = s.lid
        masterVolume = s.general.masterVolume
    }
}

final class LidCoordinator: @unchecked Sendable {
    /// Main-actor updates at most this often (plus every phase / moving change).
    static let liveInterval = 0.1
    /// Creak gain/rate log lines at most this often while the loop plays.
    static let creakLogInterval = 0.25
    /// A last angle older than this is not reported with a clamshell transition (the las may have been off).
    static let freshAngle = 0.5
    /// At most one engine warm-up per this many seconds while the lid closes.
    static let warmUpInterval = 3.0
    /// A held open is logged again at most this often while the reason stays the same.
    static let holdLogInterval = 2.0

    let queue: DispatchQueue
    private let service: LidAngleService?
    private let hub: EventHub
    private let sound: any SoundOutput
    private let resolvers: ResolverBox
    private let motion: LidMotionMailbox
    private let log: LineLogger?
    private let muted: Bool
    private let clock: @Sendable () -> Double
    private let onLive: @Sendable (LidLiveUpdate) -> Void
    private let onState: @Sendable (LidServiceState) -> Void
    /// Repeat the latest scripted angle at the poll rate (off in unit tests, which feed every reading).
    private let simulatedPolling: Bool
    /// Registry reads for the open filter (nil: SLAPPER_NO_SENSORS / tests; scripted input never reads it).
    private let wakeState: (@Sendable () -> LidWakeState)?

    private struct CreakLoop {
        var url: URL
        var label: String
        var groupGain: Double
        var startedAt: Double
        var lastLog: Double
        var maxGain: Float
        var minRate: Float
        var maxRate: Float
        var updates = 0
    }

    // Queue-confined.
    private var settings: LidCoordinatorSettings
    private var estimator = LidMotionEstimator()
    private var detector: LidOpenCloseDetector?
    private var creak = CreakModel()
    private var creakLoop: CreakLoop?
    private var creakUnresolvedLogged = false
    private var lastT: Double?
    private var lastAngle: Double?
    private var lastReportID: UInt8?
    private var lastLiveSent = -Double.infinity
    private var lastLive: LidLiveUpdate?
    private var clamshellClosed = false
    private var pollHz = EnergyPolicy.lidRestHz
    private var firstReadingLogged = false
    private var lastWarmUp = -Double.infinity
    private var wrapLogged = false
    /// A clamshell open edge held back by the open filter (retried on didWake / full wake): its input kind.
    private var heldClamshellOpen: (scripted: Bool, since: Double)?
    private var lastHoldLog: (reason: String, t: Double)?
    /// Phase C consumers of the readings (attach(tamper:angles:)).
    private var tamper: TamperPipeline?
    private var angles: LidAngleMailbox?
    /// Scripted angles (SLAPPER_DEBUG_EVENTS lid.angle) took over: real readings are ignored.
    private var scripted = false
    private var scriptedAngle: Double?
    private var simTimer: DispatchSourceTimer?

    init(service: LidAngleService?, queue: DispatchQueue, hub: EventHub, sound: any SoundOutput, resolvers: ResolverBox,
         motion: LidMotionMailbox, settings: SlapperSettings, log: LineLogger?, muted: Bool,
         clock: @escaping @Sendable () -> Double = { MonotonicClock.now() },
         simulatedPolling: Bool = true,
         wakeState: (@Sendable () -> LidWakeState)? = nil,
         onLive: @escaping @Sendable (LidLiveUpdate) -> Void,
         onState: @escaping @Sendable (LidServiceState) -> Void) {
        self.simulatedPolling = simulatedPolling
        self.wakeState = wakeState
        self.service = service
        self.queue = queue
        self.hub = hub
        self.sound = sound
        self.resolvers = resolvers
        self.motion = motion
        self.settings = LidCoordinatorSettings(settings)
        self.log = log
        self.muted = muted
        self.clock = clock
        self.onLive = onLive
        self.onState = onState
        if let service {
            // Built here (nonisolated): the service calls these on its own queue (== self.queue).
            service.onReading = { [weak self] reading in self?.handle(reading, scriptedReading: false) }
            service.onStateChange = { [weak self] state in self?.serviceStateChanged(state) }
        }
    }

    // MARK: - Any thread

    /// Anti-Theft's hinge trigger and Lid Effects' angle source (phase C). Call before the service starts.
    func attach(tamper: TamperPipeline?, angles: LidAngleMailbox?) {
        queue.async {
            self.tamper = tamper
            self.angles = angles
        }
    }

    func apply(_ settings: SlapperSettings) {
        let next = LidCoordinatorSettings(settings)
        queue.async {
            let old = self.settings
            self.settings = next
            if next.lid.closeTriggerAngle != old.lid.closeTriggerAngle || next.lid.openTriggerAngle != old.lid.openTriggerAngle {
                self.detector?.config = LidOpenCloseConfig(settings: next.lid)
            }
            if !next.lid.creakEnabled && old.lid.creakEnabled { self.stopCreak(at: self.clock(), why: "Lid Creak off") }
            if next.lid.creakEnabled && !old.lid.creakEnabled { self.creak.reset() }
            if next.lid.creakPackID != old.lid.creakPackID {
                self.creakUnresolvedLogged = false
                self.stopCreak(at: self.clock(), why: "creak pack changed")
            }
        }
    }

    /// EnergyPolicy.lid applied (main actor): start / re-rate / stop the service (stop() is synchronous and
    /// never waits on main: our callbacks only post to main asynchronously).
    func setRequirement(running: Bool, pollHz hz: Double) {
        if let service {
            if running {
                service.start(pollHz: hz)            // while polling: only the rate changes
            } else {
                // Always: start() is asynchronous, so the mirrored state may still read .stopped while an open is
                // queued (a stop gated on it let the las poll with no consumer). Idle, stop() is a cheap no-op.
                service.stop()
            }
        }
        queue.async {
            self.pollHz = hz
            if !running { self.paused() }
            if self.simTimer != nil { self.armSimulatedPoller() }
        }
    }

    /// SystemPowerMonitor clamshell message (bit0 change), or a scripted clamshell.close / clamshell.open.
    func clamshell(closed: Bool, at t: Double, scriptedInput: Bool) {
        queue.async {
            self.clamshellClosed = closed
            if self.detector == nil {
                self.detector = LidOpenCloseDetector(config: LidOpenCloseConfig(settings: self.settings.lid), initialAngle: nil)
            }
            if closed { self.heldClamshellOpen = nil }
            let angle = self.currentAngleIfFresh()
            guard var trial = self.detector else { return }
            if let (transition, via) = trial.clamshell(closed: closed, at: t) {
                if transition == .opened, let why = self.openHold(angle: angle, via: via, scriptedInput: scriptedInput) {
                    self.detector?.noteClamshell(closed: closed)       // armed for the open: retried later
                    self.heldClamshellOpen = (scriptedInput, t)
                    self.logHold(why, via: via, at: t)
                } else {
                    self.detector = trial
                    self.heldClamshellOpen = nil
                    self.hub.post(.lid(transition, angle: angle, via: via), time: t,
                                  source: scriptedInput ? .debug : .clamshell)
                }
            } else {
                self.detector = trial
                self.log?.log("lid clamshell \(closed ? "closed" : "open") (no transition: phase \(trial.phase.rawValue))")
            }
            self.publish(at: self.clock(), force: true)
        }
    }

    /// A clamshell open held back by the open filter is tried again (PowerCoordinator: after didWake, and when the
    /// System Capabilities reach full wake). Nothing happens if none is held or the lid opened meanwhile.
    func retryHeldOpen(why: String) {
        queue.async {
            guard let held = self.heldClamshellOpen, var trial = self.detector else { return }
            guard trial.phase != .open else {
                self.heldClamshellOpen = nil
                return
            }
            let now = self.clock()
            let angle = self.currentAngleIfFresh()
            if let reason = self.openHold(angle: angle, via: .clamshell, scriptedInput: held.scripted) {
                self.logHold(reason, via: .clamshell, at: now)
                return
            }
            self.heldClamshellOpen = nil
            guard let (transition, via) = trial.reopen(via: .clamshell, at: now) else {
                self.detector = trial
                return
            }
            self.detector = trial
            self.log?.log("lid: held clamshell open released (\(why))")
            self.hub.post(.lid(transition, angle: angle, via: via), time: now, source: held.scripted ? .debug : .clamshell)
            self.publish(at: now, force: true)
        }
    }

    /// SLAPPER_DEBUG_EVENTS lid.angle=<deg>: a reading now (stamped on arrival), then the simulated poller repeats it.
    func injectAngle(_ angle: Double) {
        queue.async {
            if !self.scripted {
                self.scripted = true
                self.estimator.reset()
                self.log?.log("lid: scripted angles take over (real las readings are ignored for the rest of this run)")
            }
            self.scriptedAngle = angle
            self.handle(LidRawReading(t: self.clock(), angle: angle, reportID: LidAngleReport.fineReportID),
                        scriptedReading: true)
            if self.simTimer == nil && self.simulatedPolling { self.armSimulatedPoller() }
        }
    }

    /// Runs `body` after everything already queued on the las queue (tests, shutdown ordering).
    func sync(_ body: () -> Void = {}) { queue.sync(execute: body) }

    /// Stops the creak and the simulated poller (shutdown). The service itself is stopped by the caller.
    func shutdown() {
        queue.sync {
            simTimer?.cancel()
            simTimer = nil
            stopCreak(at: clock(), why: "shutdown")
        }
    }

    // MARK: - Queue

    private func serviceStateChanged(_ state: LidServiceState) {
        log?.log("lid sensor state: \(Self.describe(state))")
        if case .polling = state {} else { paused() }
        onState(state)
    }

    /// Polling stopped (sleep, no consumer, failure): motion and creak start over.
    private func paused() {
        guard !scripted else { return }
        angles?.clear()
        stopCreak(at: clock(), why: "lid sensor stopped")
        estimator.reset()
        lastT = nil
        lastReportID = nil
        motion.clear()
        firstReadingLogged = false
    }

    private func handle(_ raw: LidRawReading, scriptedReading: Bool) {
        if scripted && !scriptedReading { return }
        if let id = lastReportID, id != raw.reportID {
            estimator.reset()           // 0.01° ↔ whole degrees: the step is not motion
            log?.log("lid: report \(id) → \(raw.reportID); motion estimate restarted")
        }
        lastReportID = raw.reportID
        let angle = Self.hingeAngle(raw.angle)
        if !firstReadingLogged {
            firstReadingLogged = true
            log?.log(String(format: "lid angle %.1f° (first reading, report %d, %@)", angle, Int(raw.reportID),
                            scriptedReading ? "scripted" : "las"))
        }
        if angle != raw.angle && !wrapLogged {
            wrapLogged = true
            log?.log(String(format: "lid: a %.2f° reading taken as %.2f° (closed lid wraps below 0°)", raw.angle, angle))
        }
        let reading = estimator.ingest(angle: angle, at: raw.t)
        let dt = lastT.map { max(0, raw.t - $0) } ?? 0
        lastT = raw.t
        lastAngle = reading.angle
        if detector == nil {
            detector = LidOpenCloseDetector(config: LidOpenCloseConfig(settings: settings.lid), initialAngle: reading.angle)
            log?.log("lid detector armed: phase \(detector!.phase.rawValue) close ≤ \(AppController.num(settings.lid.closeTriggerAngle))° open ≥ \(AppController.num(settings.lid.openTriggerAngle))°")
        }
        if var trial = detector {
            if let (transition, via) = trial.ingest(reading) {
                if transition == .opened,
                   let why = openHold(angle: reading.angle, via: via, scriptedInput: scriptedReading) {
                    logHold(why, via: via, at: reading.t)      // detector unchanged: the next reading tries again
                } else {
                    detector = trial
                    heldClamshellOpen = nil
                    hub.post(.lid(transition, angle: reading.angle, via: via), time: reading.t,
                             source: scriptedReading ? .debug : .lidAngle)
                    log?.log(String(format: "lid detector: %@ (v=%.0f°/s, phase %@)", transition.rawValue, reading.velocity,
                                    trial.phase.rawValue))
                }
            } else {
                if trial.phase != detector?.phase {
                    log?.log(String(format: "lid phase %@ → %@ at %.1f° (no sound)", detector?.phase.rawValue ?? "?",
                                    trial.phase.rawValue, reading.angle))
                }
                detector = trial
            }
        }
        let moving = estimator.isMoving(at: reading.t)
        motion.update(moving: moving, at: reading.t)
        angles?.update(reading)
        tamper?.ingestLid(reading)
        // Closing towards the trigger: have the audio engine running before the close sound (screen-off race).
        if settings.lid.openCloseEnabled, !muted, detector?.phase == .open, reading.velocity < 0, moving,
           reading.angle < EnergyPolicy.lidTrackingBelowAngle, reading.t - lastWarmUp > Self.warmUpInterval {
            lastWarmUp = reading.t
            sound.warmUp()
        }
        if settings.lid.creakEnabled {
            driveCreak(creak.update(reading, dt: dt), reading: reading)
        }
        publish(at: reading.t, force: false, moving: moving)
    }

    /// The last angle if it is fresh enough to describe the lid now (the las may have been off), else nil.
    private func currentAngleIfFresh() -> Double? {
        guard let t = lastT, clock() - t < Self.freshAngle else { return nil }
        return lastAngle
    }

    /// Why an open may not play yet (LidOpenFilter), or nil. Scripted input never reads the registry.
    private func openHold(angle: Double?, via: LidTriggerSource, scriptedInput: Bool) -> String? {
        let state = scriptedInput ? nil : wakeState?()
        return LidOpenFilter.suppression(capabilities: state?.capabilities, clamshellClosed: state?.clamshellClosed,
                                         angle: angle, via: via)
    }

    private func logHold(_ reason: String, via: LidTriggerSource, at t: Double) {
        if let last = lastHoldLog, last.reason == reason, t >= last.t, t - last.t < Self.holdLogInterval { return }
        lastHoldLog = (reason, t)
        log?.log("lid open held via=\(via.rawValue) reason=\"\(reason)\" (detector stays armed: the open plays once it is allowed)")
    }

    private func publish(at t: Double, force: Bool, moving: Bool? = nil) {
        let update = LidLiveUpdate(angle: lastAngle, phase: detector?.phase,
                                   moving: moving ?? (lastLive?.moving ?? false),
                                   closed: clamshellClosed || detector?.phase == .closed)
        let changed = update.phase != lastLive?.phase || update.moving != lastLive?.moving || update.closed != lastLive?.closed
        guard force || changed || t - lastLiveSent >= Self.liveInterval || t < lastLiveSent else { return }
        lastLiveSent = t
        lastLive = update
        onLive(update)
    }

    // MARK: Creak

    private func driveCreak(_ target: CreakTarget, reading: LidReading) {
        let t = reading.t
        if !target.audible {
            stopCreak(at: t, why: "silent 0.5 s")
            return
        }
        let speed = abs(reading.velocity)
        if creakLoop == nil {
            guard target.gain > 0 else { return }            // audible but not moving yet: nothing to start
            guard let resolver = resolvers.current,
                  let r = EventSlot.creak(settings.lid).resolve(resolver), let url = r.urls.randomElement() else {
                if !creakUnresolvedLogged {
                    creakUnresolvedLogged = true
                    log?.log("creak: no lid.creak sound in pack \(settings.lid.creakPackID) (nothing to loop)")
                }
                return
            }
            let loop = CreakLoop(url: url, label: "\(r.packID)/\(url.lastPathComponent)", groupGain: r.group.gain ?? 1,
                                 startedAt: t, lastLog: t, maxGain: 0, minRate: target.rate, maxRate: target.rate)
            creakLoop = loop
            let gain = loopGain(target, loop)
            if !muted { sound.startLoop(.creak, url: url, gain: gain, rate: target.rate, fadeIn: 0.05) }
            creakLoop?.maxGain = gain
            log?.log(String(format: "creak loop start file=%@ gain=%.2f rate=%.2f speed=%.0f°/s output=%@", loop.label,
                            Double(gain), Double(target.rate), speed, muted ? "muted" : "played"))
            return
        }
        guard var loop = creakLoop else { return }
        let gain = loopGain(target, loop)
        if !muted { sound.updateLoop(.creak, gain: gain, rate: target.rate, ramp: rampSeconds) }
        loop.updates += 1
        loop.maxGain = max(loop.maxGain, gain)
        loop.minRate = min(loop.minRate, target.rate)
        loop.maxRate = max(loop.maxRate, target.rate)
        if t - loop.lastLog >= Self.creakLogInterval {
            loop.lastLog = t
            log?.log(String(format: "creak loop gain=%.2f rate=%.2f speed=%.0f°/s", Double(gain), Double(target.rate), speed))
        }
        creakLoop = loop
    }

    private func stopCreak(at t: Double, why: String) {
        guard let loop = creakLoop else { return }
        creakLoop = nil
        if !muted { sound.stopLoop(.creak, fadeOut: 0.08) }
        log?.log(String(format: "creak loop stop (%@) after %.2fs: %d updates, max gain %.2f, rate %.2f–%.2f", why,
                        max(0, t - loop.startedAt), loop.updates, Double(loop.maxGain), Double(loop.minRate),
                        Double(loop.maxRate)))
    }

    /// target gain × creak volume × group gain × master volume (the engine's master stays 1).
    private func loopGain(_ target: CreakTarget, _ loop: CreakLoop) -> Float {
        let g = Double(target.gain) * settings.lid.creakVolume * max(0, loop.groupGain) * settings.masterVolume
        return Float(min(max(g.isFinite ? g : 0, 0), 1))
    }

    /// The ramp between two readings (one poll period, 30…100 ms).
    private var rampSeconds: Double { min(0.1, max(0.03, 1 / max(pollHz, 1))) }

    // MARK: Simulated poller (scripted angles)

    private func armSimulatedPoller() {
        let timer = simTimer ?? {
            let t = DispatchSource.makeTimerSource(flags: [], queue: queue)
            t.setEventHandler { [weak self] in self?.simulatedPoll() }
            t.resume()
            return t
        }()
        simTimer = timer
        let period = 1 / max(min(pollHz, LidAngleService.maxPollHz), LidAngleService.minPollHz)
        timer.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(2))
    }

    private func simulatedPoll() {
        guard let angle = scriptedAngle else { return }
        handle(LidRawReading(t: clock(), angle: angle, reportID: LidAngleReport.fineReportID), scriptedReading: true)
    }

    /// The hinge angle for a decoded reading: > 270° is a small negative angle that wrapped (→ clamped to 0).
    static func hingeAngle(_ a: Double) -> Double {
        a > 270 ? max(0, a - 360) : a
    }

    static func describe(_ s: LidServiceState) -> String {
        switch s {
        case .stopped: "stopped"
        case .unavailable: "unavailable"
        case .polling(let hz): "polling \(AppController.num(hz)) Hz"
        case .failed(let why): "failed: \(why)"
        }
    }
}
