// EventHub.swift — the non-impact event path (docs/ARCHITECTURE.md §3, §4). One serial queue, "slapper.events":
// every source (USBCoordinator, LidCoordinator, PowerCoordinator, the debug injector) posts SlapEvents here; the
// hub assigns their IDs and routes them to the enabled modes:
//   usb burst   → USBRuleEngine.decide → SoundResolver → arbiter (rule / category / default priority) → play
//   lid open/close → dark-wake filter (opens) → SoundResolver → arbiter (.lidDiscrete) → play + duck the creak
//   power edge  → ChargerRuleEngine → SoundResolver → arbiter (.power) → play
//   sleep/wake  → arbiter bookkeeping only
//   Anti-Theft (phase C): every USB burst and every charger unplug is also offered to Anti-Theft
//   (`onAntiTheftTrigger`, hopped to the main actor by the app; it only counts while armed and the trigger is on);
//   alarm cues (alarm.armed / alarm.disarmed) play here at priority .alarm, × the master volume, unless
//   antiTheft.playArmCues is off (the siren is SirenPlayer's, never here). Lock / unlock / tamper never come here:
//   they go straight to the AntiTheftCoordinator (ScreenLockMonitor, TamperPipeline, the debug injector).
// Edges whose sound is off or silent are still `note`d, so a plug jolt keeps suppressing slaps; that includes an
// edge whose direction is switched off (usb.playOnAttach / playOnDetach, rules included). Muted runs
// (SLAPPER_MUTE=1) log every decision and play nothing (the engine is silenced too). Impacts never come here:
// SlapPipeline asks the same SharedArbiter on the accelerometer queue (§4.1 hot path).
//
// The log has one decision line per event (no raw sensor data), e.g.
//   usb burst attach port=1 devices=2 [...] rule="隨身碟" score=14 priority=usbRule sound=usb/usb-attach_03.caf
//     volume=0.80 verdict=play output=muted
import Foundation
import os
import SlapCore
@preconcurrency import SlapHardware
@preconcurrency import SlapAudio

/// Unique SlapEvent IDs for this process (the hub and the slap pipeline both take from it).
final class EventIDs: Sendable {
    private let counter = OSAllocatedUnfairLock(initialState: UInt64(0))
    func next() -> UInt64 { counter.withLock { $0 += 1; return $0 } }
}

/// The one EventArbiter (§4.1), shared by the accelerometer queue (impacts) and the events / USB queues.
final class SharedArbiter: Sendable {
    private let state: OSAllocatedUnfairLock<EventArbiter>

    init(config: ArbiterConfig, launchedAt: Double) {
        state = OSAllocatedUnfairLock(initialState: EventArbiter(config: config, launchedAt: launchedAt))
    }

    func admit(_ event: SlapEvent, priority: SoundPriority, now: Double) -> ArbiterVerdict {
        state.withLock { $0.admit(event, priority: priority, now: now) }
    }

    func note(_ event: SlapEvent, now: Double) {
        state.withLock { $0.note(event, now: now) }
    }

    func impactSuppression(at t: Double) -> String? {
        state.withLock { $0.impactSuppression(at: t) }
    }

    var config: ArbiterConfig {
        get { state.withLock { $0.config } }
        set { state.withLock { $0.config = newValue } }
    }

    func setAlarmActive(_ active: Bool, now: Double) {
        state.withLock { $0.setAlarmActive(active, now: now) }
    }
}

/// What the main actor learns from a routed USB burst (recent devices, learn mode).
struct USBBurstReport: Sendable, Equatable {
    var burst: USBBurst
    /// The rule each device would match on its own (RecentUSBDevice.matchedRuleID).
    var matchedRuleIDs: [UInt64: UUID]
    var verdict: String
}

final class EventHub: @unchecked Sendable {
    let queue = DispatchQueue(label: "slapper.events", qos: .userInitiated)
    let ids: EventIDs
    let arbiter: SharedArbiter
    /// Ducking the creak while an open/close sound plays.
    static let creakDuckFactor: Float = 0.3

    private let sound: any SoundOutput
    private let resolvers: ResolverBox
    private let log: LineLogger?
    private let muted: Bool
    /// Hardware is live (not SLAPPER_NO_SENSORS): the dark-wake filter may read the registry.
    private let readsRegistry: Bool
    private let clock: @Sendable () -> Double
    private let onUSB: @Sendable (USBBurstReport) -> Void
    /// USB bursts (.usbChanged) and charger unplugs (.powerUnplugged) for Anti-Theft, with the event time.
    private let onAntiTheftTrigger: (@Sendable (TamperReason, Double) -> Void)?
    /// End (MonotonicClock) of the open/close sound playing now: the WillSleep hold (read on the power queue).
    private let lidSoundUntil = OSAllocatedUnfairLock(initialState: 0.0)

    // Queue-confined.
    private var settings: SlapperSettings
    private var picker = EventClipPicker()

    init(settings: SlapperSettings, sound: any SoundOutput, resolvers: ResolverBox, arbiter: SharedArbiter, ids: EventIDs,
         log: LineLogger?,
         muted: Bool, readsRegistry: Bool, clock: @escaping @Sendable () -> Double = { MonotonicClock.now() },
         onAntiTheftTrigger: (@Sendable (TamperReason, Double) -> Void)? = nil,
         onUSB: @escaping @Sendable (USBBurstReport) -> Void) {
        self.settings = settings
        self.sound = sound
        self.resolvers = resolvers
        self.arbiter = arbiter
        self.ids = ids
        self.log = log
        self.muted = muted
        self.readsRegistry = readsRegistry
        self.clock = clock
        self.onUSB = onUSB
        self.onAntiTheftTrigger = onAntiTheftTrigger
    }

    // MARK: - Any thread

    func apply(_ settings: SlapperSettings) {
        queue.async { self.settings = settings }
    }

    /// Posts an event (time: when it happened, MonotonicClock). The ID is assigned on the queue, in order.
    func post(_ kind: SlapEventKind, time: Double, source: EventSource) {
        queue.async { self.route(SlapEvent(id: self.ids.next(), time: time, source: source, kind: kind)) }
    }

    /// Seconds the current open/close sound still plays (WillSleep hold), 0 if none.
    func lidSoundRemaining() -> Double {
        let until = lidSoundUntil.withLock { $0 }
        return max(0, until - clock())
    }

    /// A settings-page preview of one slot (SlapperModel.preview): mode volume × master, priority .preview.
    func preview(_ ref: SoundRef, defaultKey: String, modePackID: String) {
        queue.async { self.previewNow(ref, defaultKey: defaultKey, modePackID: modePackID) }
    }

    /// Anti-Theft cue (alarm.armed / alarm.disarmed) of the siren pack at priority .alarm, × the master volume (the
    /// siren alone ignores it). Skipped, with a log line, while antiTheft.playArmCues is off.
    func playAlarmCue(_ key: String) {
        queue.async { self.alarmCueNow(key) }
    }

    // MARK: - Queue

    private func route(_ event: SlapEvent) {
        let now = clock()
        switch event.kind {
        case .usb(let burst): routeUSB(event, burst, now: now)
        case .lid(let transition, let angle, let via): routeLid(event, transition, angle: angle, via: via, now: now)
        case .power(let edge, let adapter): routePower(event, edge, adapter, now: now)
        case .sleep(let edge):
            arbiter.note(event, now: now)
            log?.log("arbiter: \(edge == .willSleep ? "willSleep (everything suppressed until didWake)" : "didWake (usb/power/lid-close grace \(Self.num(arbiter.config.wakeGrace)) s)") source=\(event.source.rawValue)")
        case .impact:
            log?.log("events: impact #\(event.id) ignored (impacts go through the slap pipeline)")
        case .screenLock, .tamper:
            log?.log("events: \(Self.describe(event.kind)) source=\(event.source.rawValue) ignored (Anti-Theft gets lock, unlock and tamper directly)")
        }
    }

    private func routeUSB(_ event: SlapEvent, _ burst: USBBurst, now: Double) {
        onAntiTheftTrigger?(.usbChanged, event.time)
        let s = settings.usb
        var line = "usb burst \(burst.edge == .attached ? "attach" : "detach") #\(event.id) port=\(burst.portGroup.map(String.init) ?? "nil") devices=\(burst.devices.count) [\(burst.devices.map(Self.brief).joined(separator: ", "))]"
        let match = USBRuleEngine.decide(burst, settings: s)
        var ruleIDs: [UInt64: UUID] = [:]
        for d in burst.devices {
            let single = USBBurst(edge: burst.edge, devices: [d], portGroup: burst.portGroup, start: burst.start, end: burst.end)
            if let id = USBRuleEngine.decide(single, settings: s)?.rule?.id { ruleIDs[d.entryID] = id }
        }
        func finish(_ verdict: String) {
            log?.log(line + " " + verdict)
            onUSB(USBBurstReport(burst: burst, matchedRuleIDs: ruleIDs, verdict: verdict))
        }
        guard s.enabled else {
            arbiter.note(event, now: now)
            finish("verdict=off (USB Moaner off; plug jolt noted)")
            return
        }
        // 「插入時出聲」／「拔除時出聲」: a direction switched off stays silent for every device (rules too), but its
        // plug jolt is still noted and the burst still reaches recent devices / learn mode (finish → onUSB).
        guard burst.edge == .attached ? s.playOnAttach : s.playOnDetach else {
            arbiter.note(event, now: now)
            finish("verdict=off (USB attach/detach sound off)")
            return
        }
        guard let match else {
            arbiter.note(event, now: now)
            finish("rule=none verdict=silent (unlisted devices are silent)")
            return
        }
        line += match.rule.map { " rule=\"\($0.name)\"" } ?? " rule=default"
        line += " score=\(match.score) priority=\(Self.priorityName(match.priority))"
        if match.device.category == .dock { line += " category=dock" }
        guard match.sound != .none else {
            arbiter.note(event, now: now)
            finish("sound=none verdict=silent")
            return
        }
        let slot = EventSlot.usb(match.sound, edge: burst.edge, settings: settings, dock: match.device.category == .dock)
        play(event, slot: slot, volume: match.volume, priority: match.priority, now: now, finish: finish)
    }

    private func routeLid(_ event: SlapEvent, _ transition: LidTransition, angle: Double?, via: LidTriggerSource, now: Double) {
        let s = settings.lid
        var line = "lid \(transition.rawValue) #\(event.id) via=\(via.rawValue) angle=\(angle.map { String(format: "%.1f°", $0) } ?? "nil") source=\(event.source.rawValue)"
        func finish(_ verdict: String) { log?.log(line + " " + verdict) }
        guard s.openCloseEnabled else {
            finish("verdict=off (open/close sounds off)")
            return
        }
        if transition == .opened {
            // LidCoordinator already holds back opens this filter would suppress (before its detector commits
            // them, so the open can still play later); this re-check covers events posted here directly.
            let hardware = readsRegistry && event.source != .debug
            let reason = LidOpenFilter.suppression(
                capabilities: hardware ? SystemPowerMonitor.systemCapabilities() : nil,
                clamshellClosed: hardware ? SystemPowerMonitor.clamshellState()?.closed : nil,
                angle: angle, via: via)
            if let reason {
                finish("verdict=suppress reason=\"\(reason)\"")
                return
            }
        }
        line += " priority=lidDiscrete"
        let slot = EventSlot.lid(transition, settings: s)
        play(event, slot: slot, volume: s.openCloseVolume, priority: .lidDiscrete, now: now) { verdict in
            finish(verdict)
        } played: { [self] sound in
            let length = (self.sound.clipDuration(sound.request.url) ?? 1) / Double(max(sound.request.rate, 0.25))
            lidSoundUntil.withLock { $0 = max($0, now + length) }
            guard s.duckCreakDuringOpenClose, s.creakEnabled else { return "" }
            if !muted { self.sound.duckLoop(.creak, factor: Self.creakDuckFactor, duration: length) }
            return String(format: " duck creak ×%.1f for %.2fs", Double(Self.creakDuckFactor), length)
        }
    }

    private func routePower(_ event: SlapEvent, _ edge: PowerEdge, _ adapter: PowerAdapterInfo?, now: Double) {
        if edge == .disconnected { onAntiTheftTrigger?(.powerUnplugged, event.time) }
        let s = settings.power
        var line = "power \(edge.rawValue) #\(event.id) adapter=\(Self.describe(adapter)) source=\(event.source.rawValue)"
        func finish(_ verdict: String) { log?.log(line + " " + verdict) }
        guard s.enabled else {
            arbiter.note(event, now: now)
            finish("verdict=off (charger sounds off; plug jolt noted)")
            return
        }
        let (ref, volume) = ChargerRuleEngine.sound(for: edge, adapter: adapter, settings: s)
        let rule = s.chargerRules.first { $0.enabled && ChargerRuleEngine.matches($0.match, adapter) }
        line += rule.map { " rule=\"\($0.name)\"" } ?? " rule=default"
        line += " priority=power"
        guard ref != .none else {
            arbiter.note(event, now: now)
            finish("sound=none verdict=silent")
            return
        }
        play(event, slot: .power(ref, edge: edge), volume: volume, priority: .power, now: now, finish: finish)
    }

    /// Resolve → pick → arbiter → output. An unresolvable slot is noted (plug jolt) and logged as silent.
    private func play(_ event: SlapEvent, slot: EventSlot, volume: Double, priority: SoundPriority, now: Double,
                      finish: (String) -> Void, played: ((EventSound) -> String)? = nil) {
        guard let resolver = resolvers.current, let resolution = slot.resolve(resolver),
              let sound = picker.sound(for: resolution, slotVolume: volume, masterVolume: settings.general.masterVolume)
        else {
            arbiter.note(event, now: now)
            finish("sound=unresolved key=\(slot.defaultKey) pack=\(Self.describe(slot.ref, mode: slot.modePackID)) verdict=silent")
            return
        }
        let what = String(format: "sound=%@ key=%@ volume=%.2f rate=%.2f", sound.label, sound.groupKey,
                          Double(sound.request.volume), Double(sound.request.rate))
        switch arbiter.admit(event, priority: priority, now: now) {
        case .suppress(let reason):
            finish("\(what) verdict=suppress reason=\"\(reason)\"")
        case .play:
            let output = perform(sound)
            let extra = played?(sound) ?? ""
            finish("\(what) verdict=play output=\(output)\(extra)")
        }
    }

    private func previewNow(_ ref: SoundRef, defaultKey: String, modePackID: String) {
        let slot = EventSlot.preview(ref, defaultKey: defaultKey, modePackID: modePackID, settings: settings)
        let volume = EventSlot.previewVolume(defaultKey: defaultKey, settings: settings)
        let line = "preview slot key=\(defaultKey) ref=\(Self.describe(ref, mode: modePackID))"
        guard let resolver = resolvers.current, let resolution = slot.resolve(resolver),
              let sound = picker.sound(for: resolution, slotVolume: volume, masterVolume: settings.general.masterVolume)
        else {
            log?.log(line + " sound=unresolved (nothing to play)")
            return
        }
        // Previews are not hardware events: admitted as a neutral event at priority .preview (only sleep holds it).
        let event = SlapEvent(id: ids.next(), time: clock(), source: .user, kind: .screenLock(locked: false))
        let what = String(format: "sound=%@ key=%@ volume=%.2f%@", sound.label, sound.groupKey,
                          Double(sound.request.volume), sound.isLoop ? " (loop file, played once)" : "")
        switch arbiter.admit(event, priority: .preview, now: event.time) {
        case .suppress(let reason): log?.log(line + " \(what) verdict=suppress reason=\"\(reason)\"")
        case .play: log?.log(line + " \(what) verdict=play output=\(perform(sound))")
        }
    }

    private func alarmCueNow(_ key: String) {
        let slot = EventSlot.alarmCue(key, settings: settings.antiTheft)
        let line = "anti-theft cue key=\(key) pack=\(settings.antiTheft.sirenPackID)"
        guard settings.antiTheft.playArmCues else {
            log?.log(line + " verdict=off (arm/disarm cues off)")
            return
        }
        guard let resolver = resolvers.current, let resolution = slot.resolve(resolver),
              let sound = picker.sound(for: resolution, slotVolume: 1, masterVolume: settings.general.masterVolume)
        else {
            log?.log(line + " sound=unresolved (nothing to play)")
            return
        }
        let event = SlapEvent(id: ids.next(), time: clock(), source: .user, kind: .screenLock(locked: true))
        let what = String(format: "sound=%@ volume=%.2f", sound.label, Double(sound.request.volume))
        switch arbiter.admit(event, priority: .alarm, now: event.time) {
        case .suppress(let reason): log?.log(line + " \(what) verdict=suppress reason=\"\(reason)\"")
        case .play: log?.log(line + " \(what) verdict=play output=\(perform(sound))")
        }
    }

    /// One-shot (a loop file plays once). Muted runs: nothing.
    private func perform(_ s: EventSound) -> String {
        guard !muted else { return "muted" }
        guard s.request.volume > 0 else { return "volume 0" }
        sound.play(s.request)
        return "played"
    }

    // MARK: - Descriptions

    static func brief(_ d: USBDeviceInfo) -> String {
        var s = String(format: "%04lX:%04lX", d.vendorID, d.productID)
        if let name = d.productName { s += " \"\(name)\"" }
        if let c = d.category { s += " \(c.rawValue)" }
        return s
    }

    static func priorityName(_ p: SoundPriority) -> String {
        switch p {
        case .portGeneric: "portGeneric"
        case .usbDefault: "usbDefault"
        case .impact: "impact"
        case .power: "power"
        case .lidDiscrete: "lidDiscrete"
        case .usbCategory: "usbCategory"
        case .usbRule: "usbRule"
        case .preview: "preview"
        case .alarm: "alarm"
        }
    }

    static func describe(_ adapter: PowerAdapterInfo?) -> String {
        guard let a = adapter else { return "nil" }
        var parts: [String] = []
        if let w = a.watts { parts.append("\(w) W") }
        if let n = a.name { parts.append("\"\(n)\"") }
        if let f = a.familyCode { parts.append(String(format: "family=0x%X", UInt32(truncatingIfNeeded: f))) }
        return "{" + parts.joined(separator: " ") + "}"
    }

    static func describe(_ ref: SoundRef, mode: String) -> String {
        switch ref {
        case .none: "none"
        case .packDefault: "default(\(mode))"
        case .pack(let id, let key): key.map { "\(id):\($0)" } ?? id
        case .file(let id, let file): "\(id)/\(file)"
        }
    }

    static func describe(_ kind: SlapEventKind) -> String {
        switch kind {
        case .impact: "impact"
        case .lid(let t, _, _): "lid.\(t.rawValue)"
        case .usb(let b): "usb.\(b.edge.rawValue)"
        case .power(let e, _): "power.\(e.rawValue)"
        case .screenLock(let locked): locked ? "lock" : "unlock"
        case .sleep(let e): e.rawValue
        case .tamper: "tamper"
        }
    }

    static func num(_ x: Double) -> String {
        let r = (x * 1000).rounded() / 1000
        return r == r.rounded() ? String(Int(r)) : String(r)
    }
}
