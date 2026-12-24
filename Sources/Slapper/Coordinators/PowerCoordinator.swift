// PowerCoordinator.swift — charger, sleep/wake and clamshell input (docs/ARCHITECTURE.md §5.4, §5.5), on one
// serial "power" queue shared by SystemPowerMonitor and PowerSourceMonitor:
//   power-source snapshots → PowerEdgeDetector (the first one is only the baseline; trailing-edge debounce: an
//   edge is posted once the state has held 0.3 s, by a settle timer) → .power events to the hub; every raw AC
//   change is a plug jolt for the arbiter at once (the cable moved, even if it bounces back);
//   every snapshot → the main actor (live status, EnergyPolicy: AC / Low Power Mode, audio idle policy);
//   willSleep / hasPoweredOn → .sleep events (arbiter), the main actor (EnergyPolicy) and the USB coordinator;
//   clamshell messages → the lid detector's fallback and the main actor (lid closed). A clamshell edge that
//   arrives while asleep (a lid-open wake reports it before HasPoweredOn) reaches the lid detector only after
//   didWake was posted, so the arbiter does not drop the open sound as "asleep";
//   causesSleep (AppleClamshellCausesSleep) → the main actor whenever it changes, also with the lid staying closed
//   (bit1-only messages, re-read after a wake and on capability changes): EnergyPolicy keeps Slap Mode's
//   accelerometer in clamshell mode;
//   didWake / full wake → the lid coordinator retries a clamshell open its filter held back (dark wake);
//   WillSleep hold = the open/close sound still playing (EventHub.lidSoundRemaining, capped at 2 s by the monitor).
//
// Read-only: notifications, registry reads and IOAllowPowerChange (SlapHardware). SLAPPER_NO_SENSORS=1: no
// monitors and no registry reads; scripted power.* / clamshell.* / sleep / wake items enter here and take the same
// path. Scripted power.ac / power.battery snapshots have their own PowerEdgeDetector, so they never disturb the
// real state.
import Foundation
import SlapCore
@preconcurrency import SlapHardware

/// What the main actor learns from the power queue.
enum PowerUpdate: Sendable, Equatable {
    case snapshot(PowerSourceSnapshot)
    case sleep(asleep: Bool)
    case clamshell(closed: Bool, causesSleep: Bool)
    /// AppleClamshellCausesSleep changed without a bit0 change (display attached / detached, seen after a wake).
    case clamshellSleeps(Bool)
}

final class PowerCoordinator: @unchecked Sendable {
    let queue = DispatchQueue(label: "slapper.power", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let systemPower: SystemPowerMonitor?
    private let powerSource: PowerSourceMonitor?
    private let hub: EventHub
    private let lid: LidCoordinator
    private let usb: USBCoordinator
    private let log: LineLogger?
    private let clock: @Sendable () -> Double
    private let readClamshell: @Sendable () -> ClamshellState?
    private let onUpdate: @Sendable (PowerUpdate) -> Void

    /// Registration results of start() (main actor reads them for the status notice).
    private(set) var systemPowerRegistered = false
    private(set) var powerSourceRegistered = false

    // Queue-confined.
    private var edges = PowerEdgeDetector()
    private var scriptedEdges = PowerEdgeDetector()
    private var settleTimers: [Bool: DispatchSourceTimer] = [:]      // keyed by "scripted"
    private var asleep = false
    private var asleepSince: Double?
    /// The latest clamshell edge seen while asleep, for the lid detector after didWake.
    private var pendingClamshell: (closed: Bool, scripted: Bool)?
    private var causesSleep: Bool?

    init(sensors: Bool, hub: EventHub, lid: LidCoordinator, usb: USBCoordinator, log: LineLogger?,
         clock: @escaping @Sendable () -> Double = { MonotonicClock.now() },
         readClamshell: (@Sendable () -> ClamshellState?)? = nil,
         onUpdate: @escaping @Sendable (PowerUpdate) -> Void) {
        self.hub = hub
        self.lid = lid
        self.usb = usb
        self.log = log
        self.clock = clock
        let registry: @Sendable () -> ClamshellState? = { SystemPowerMonitor.clamshellState() }
        let none: @Sendable () -> ClamshellState? = { nil }
        self.readClamshell = readClamshell ?? (sensors ? registry : none)
        self.onUpdate = onUpdate
        systemPower = sensors ? SystemPowerMonitor(queue: queue) : nil
        powerSource = sensors ? PowerSourceMonitor(queue: queue) : nil
        queue.setSpecific(key: queueKey, value: 1)
    }

    /// Registers both monitors (read-only). Returns the clamshell state at start (registry), if known.
    @discardableResult
    func start() -> ClamshellState? {
        guard let systemPower, let powerSource else { return nil }
        systemPower.onEvent = { [weak self] e in self?.handle(e, scripted: false) }
        systemPower.onClamshellBits = { [weak self] s in self?.noteCausesSleep(s.causesSleep, why: "clamshell message") }
        let hub = self.hub
        systemPower.willSleepHold = { hub.lidSoundRemaining() }
        powerSource.onChange = { [weak self] s in self?.handle(s, scripted: false) }
        let okSystem = systemPower.start()
        let okSource = powerSource.start()
        systemPowerRegistered = okSystem
        powerSourceRegistered = okSource
        let clamshell = SystemPowerMonitor.clamshellState()
        onQueue { if causesSleep == nil { causesSleep = clamshell?.causesSleep } }
        log?.log("power monitors: system power + clamshell \(okSystem ? "registered" : "FAILED"), power source \(okSource ? "registered" : "FAILED"); clamshell \(clamshell.map { $0.closed ? "closed" : "open" } ?? "unknown")\(clamshell.map { $0.closed ? ($0.causesSleep ? " (sleeps)" : " (clamshell mode: no sleep)") : "" } ?? ""), System Capabilities \(SystemPowerMonitor.systemCapabilities().map { String(format: "0x%X", $0) } ?? "unknown")")
        return clamshell
    }

    /// Deregisters (SystemPowerMonitor acks a held WillSleep first) and cancels the settle timers. Synchronous.
    func stop() {
        systemPower?.stop()
        powerSource?.stop()
        onQueue {
            for t in settleTimers.values { t.cancel() }
            settleTimers.removeAll()
        }
    }

    // MARK: - Scripted input (SLAPPER_DEBUG_EVENTS)

    func injectSnapshot(_ snapshot: PowerSourceSnapshot) {
        queue.async { self.handle(snapshot, scripted: true) }
    }

    /// clamshell.close/open, sleep, wake: as SystemPowerMonitor would deliver them.
    func injectSystem(_ event: SystemPowerEvent) {
        queue.async { self.handle(event, scripted: true) }
    }

    // MARK: - Queue

    private func handle(_ snapshot: PowerSourceSnapshot, scripted: Bool) {
        let now = clock()
        let before = scripted ? scriptedEdges.onExternalPower : edges.onExternalPower
        let edge = scripted ? scriptedEdges.ingest(snapshot, at: now) : edges.ingest(snapshot, at: now)
        let what = "\(snapshot.onExternalPower ? "AC" : "battery") adapter=\(EventHub.describe(snapshot.adapter))\(snapshot.lowPowerMode ? " lowPowerMode" : "")\(scripted ? " (scripted)" : "")"
        if before == nil {
            log?.log("power baseline: \(what) (first snapshot: no sound)")
        } else if before != snapshot.onExternalPower {
            // The cable moved: a plug jolt for the slap path now, whether or not the change settles into an edge.
            hub.arbiter.note(SlapEvent(id: hub.ids.next(), time: now, source: scripted ? .debug : .power,
                                       kind: .power(snapshot.onExternalPower ? .connected : .disconnected, snapshot.adapter)),
                             now: now)
            if edge == nil { log?.log("power snapshot: \(what) (change: an edge once it holds \(EventHub.num((scripted ? scriptedEdges : edges).debounce)) s)") }
        } else if scripted {
            log?.log("power snapshot: \(what) (no edge)")
        }
        if let (e, adapter) = edge {
            hub.post(.power(e, adapter), time: now, source: scripted ? .debug : .power)
        }
        armSettle(scripted: scripted)
        onUpdate(.snapshot(snapshot))
    }

    /// One-shot timer at the detector's pending deadline (cancelled when nothing is pending).
    private func armSettle(scripted: Bool) {
        guard let deadline = (scripted ? scriptedEdges : edges).pendingDeadline else {
            settleTimers[scripted]?.cancel()
            settleTimers[scripted] = nil
            return
        }
        let timer: DispatchSourceTimer
        if let existing = settleTimers[scripted] {
            timer = existing
        } else {
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.settle(scripted: scripted) }
            timer.resume()
            settleTimers[scripted] = timer
        }
        let delay = max(0, deadline - clock())
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(10))
    }

    private func settle(scripted: Bool) {
        let now = clock()
        let since = (scripted ? scriptedEdges : edges).pendingSince
        let edge = scripted ? scriptedEdges.settle(at: now) : edges.settle(at: now)
        if let (e, adapter) = edge {
            // The edge's own time is when the state changed (grace and jolt rules), not when it settled.
            hub.post(.power(e, adapter), time: since.map { min($0, now) } ?? now, source: scripted ? .debug : .power)
        }
        armSettle(scripted: scripted)            // still pending (timer early): wait again
    }

    private func handle(_ event: SystemPowerEvent, scripted: Bool) {
        let now = clock()
        let source: EventSource = scripted ? .debug : .systemPower
        switch event {
        case .clamshell(let closed, let sleeps):
            causesSleep = sleeps
            if lidHearsClamshell(at: now) {
                log?.log("power: clamshell \(closed ? "closed" : "open") causesSleep=\(sleeps)\(scripted ? " (scripted)" : "")")
                lid.clamshell(closed: closed, at: now, scriptedInput: scripted)
            } else {
                pendingClamshell = (closed, scripted)
                log?.log("power: clamshell \(closed ? "closed" : "open") causesSleep=\(sleeps)\(scripted ? " (scripted)" : "") while asleep: to the lid detector after didWake")
            }
            onUpdate(.clamshell(closed: closed, causesSleep: sleeps))
        case .willSleep:
            asleep = true
            asleepSince = now
            let hold = hub.lidSoundRemaining()
            log?.log(String(format: "power: willSleep%@ (WillSleep hold %.2fs for the open/close sound)",
                            scripted ? " (scripted, nothing to ack)" : "", min(hold, SystemPowerMonitor.maxSleepHold)))
            hub.post(.sleep(.willSleep), time: now, source: source)
            usb.willSleep()
            onUpdate(.sleep(asleep: true))
        case .hasPoweredOn:
            let was = asleep
            asleep = false
            asleepSince = nil
            log?.log("power: hasPoweredOn\(scripted ? " (scripted)" : "")\(was ? "" : " (no willSleep seen)")")
            hub.post(.sleep(.didWake), time: now, source: source)
            usb.didWake()
            onUpdate(.sleep(asleep: false))
            flushPendingClamshell(at: now, why: "didWake")
            lid.retryHeldOpen(why: "didWake")
            noteCausesSleep(readClamshell()?.causesSleep, why: "wake")
        case .willNotSleep:
            log?.log("power: willNotSleep (sleep cancelled)")
        case .capabilities(let caps):
            let full = SystemPowerMonitor.isFullWake(caps)
            log?.log(String(format: "power: System Capabilities 0x%X (%@)", caps, full ? "full wake" : "dark wake"))
            if full { lid.retryHeldOpen(why: "full wake") }
            noteCausesSleep(readClamshell()?.causesSleep, why: "capabilities")
        }
    }

    /// False between willSleep and hasPoweredOn, unless the wake was missed (the arbiter's missedWakeTimeout:
    /// MonotonicClock stops during a real sleep, so a genuine sleep never reaches it).
    private func lidHearsClamshell(at now: Double) -> Bool {
        guard asleep, let since = asleepSince else { return true }
        let timeout = hub.arbiter.config.missedWakeTimeout
        guard timeout > 0, timeout.isFinite, now.isFinite, now - since >= timeout else { return false }
        flushPendingClamshell(at: now, why: "missed wake")
        return true
    }

    private func flushPendingClamshell(at now: Double, why: String) {
        guard let p = pendingClamshell else { return }
        pendingClamshell = nil
        log?.log("power: clamshell \(p.closed ? "closed" : "open") seen while asleep → lid detector (\(why))")
        lid.clamshell(closed: p.closed, at: now, scriptedInput: p.scripted)
    }

    /// AppleClamshellCausesSleep → the main actor when it changes (nil = unknown: ignored).
    private func noteCausesSleep(_ value: Bool?, why: String) {
        guard let value, value != causesSleep else { return }
        causesSleep = value
        log?.log("power: clamshell causesSleep=\(value) (\(why))")
        onUpdate(.clamshellSleeps(value))
    }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil { body() } else { queue.sync(execute: body) }
    }
}
