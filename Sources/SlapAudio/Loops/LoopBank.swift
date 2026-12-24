// LoopBank.swift — parameter state of the dedicated loop voices (pure value type, kept under SoundEngine's lock).
//
// SoundEngine has a few loop voices next to its one-shot pool. LoopBank decides which voice ("slot") a LoopID
// plays on and what every slot's volume and rate are at each tick. Gain, rate, the fade envelope (fade-in at the
// start, fade-out at stop) and the duck factor are one-pole ramps, advanced only by advance(now:master:), which
// the audio queue calls at most every tickInterval (≤ 100 Hz parameter updates). The public API mutates the bank
// under the lock, so isLoopActive and loopsAudibleUntil reflect a call at once; the queue then takes the pending
// starts (schedules the buffers) and applies the commands that advance returns (node parameters, releases).
// Nothing here touches AVAudio, so the whole policy is unit-tested without rendering.
import Foundation

/// First-order (one-pole) smoother. `ramp(to:over:)` sets the time constant to seconds / ln(100), so 99 % of a step
/// is done after `seconds`; the value snaps to the target once within `epsilon`. A zero ramp jumps.
struct OnePole: Equatable {
    static let settleFactor = log(100.0)

    private(set) var value: Float
    private(set) var target: Float
    private(set) var tau: Double = 0
    let epsilon: Float

    init(_ value: Float, epsilon: Float) {
        self.value = value
        self.target = value
        self.epsilon = epsilon
    }

    var isSettled: Bool { value == target }

    mutating func ramp(to newTarget: Float, over seconds: Double) {
        target = newTarget
        tau = seconds > 0 ? seconds / Self.settleFactor : 0
        if tau == 0 || abs(value - target) < epsilon { value = target }
    }

    mutating func jump(to v: Float) {
        value = v
        target = v
        tau = 0
    }

    mutating func advance(_ dt: Double) {
        guard value != target, dt > 0 else { return }
        guard tau > 0, dt.isFinite else { value = target; return }
        value = target + (value - target) * Float(exp(-dt / tau))
        if abs(value - target) < epsilon { value = target }
    }
}

/// One loop voice's state.
struct LoopSlot: Equatable {
    enum Phase: Equatable {
        case idle
        /// Assigned by the API; the audio queue has not scheduled its buffer yet.
        case pending
        /// Scheduled on the voice (looping), possibly fading out.
        case playing
    }

    var phase: Phase = .idle
    var owner: LoopID?
    /// SoundEngine.cacheKey of the file.
    var url: URL?
    /// New for every assignment; queue commands and the voice carry it.
    var generation: UInt64 = 0
    var gain = OnePole(0, epsilon: LoopBank.gainEpsilon)
    var rate = OnePole(1, epsilon: LoopBank.rateEpsilon)
    var fade = OnePole(0, epsilon: LoopBank.gainEpsilon)
    var duck = OnePole(1, epsilon: LoopBank.gainEpsilon)
    /// stopLoop (or a crossfade to another file) was called: fading out, released when silent.
    var releasing = false
    /// Clock time the fade-out reached the floor and the volume was set to 0; released releaseSettle later.
    var silentSince: Double?
    /// Clock time the envelopes were last advanced to.
    var lastTick = 0.0
    /// Values last handed to the voice's nodes.
    var appliedVolume: Float?
    var appliedRate: Float?

    /// Player volume now (master not applied).
    var volume: Float { silentSince == nil ? gain.value * fade.value * duck.value : 0 }
    /// Volume the ramps are heading to.
    var targetVolume: Float { silentSince == nil ? gain.target * fade.target * duck.target : 0 }
    var inUse: Bool { phase != .idle }

    func isSettled(duckWindowOpen: Bool) -> Bool {
        gain.isSettled && rate.isSettled && fade.isSettled && duck.isSettled && !releasing && !duckWindowOpen
    }
}

/// A loop buffer the audio queue must schedule (taken from the bank by takePendingStarts).
struct LoopStart: Equatable {
    let slot: Int
    let generation: UInt64
    let url: URL
    let volume: Float
    let rate: Float
}

/// Node work produced by LoopBank.advance.
enum LoopCommand: Equatable {
    /// Set the slot's player volume and varispeed rate.
    case params(slot: Int, generation: UInt64, volume: Float, rate: Float)
    /// Stop the slot's player (it has been silent for releaseSettle) and free the voice.
    case release(slot: Int, generation: UInt64)
}

struct LoopBank {
    /// Minimum spacing of parameter updates: ≤ 100 Hz (docs/ARCHITECTURE.md §5.3).
    static let tickInterval = 0.01
    /// A loop counts as audible above this volume × master (loopsAudibleUntil).
    static let audibleThreshold: Float = 0.01
    static let gainEpsilon: Float = 1e-4
    static let rateEpsilon: Float = 1e-5
    /// A fade-out at or below this level (99 % done, −40 dB) or a volume at or below releaseVolumeFloor sets the
    /// volume to 0; the voice is stopped releaseSettle later, once the mixer's volume slew (≤ 25 ms for a
    /// full-scale step, under 1 ms from −40 dB) has reached 0, so the stop itself cannot click.
    static let releaseFadeFloor: Float = 0.01
    static let releaseVolumeFloor: Float = 1e-4
    static let releaseSettle = 0.02
    /// Float32 rounding of the ramps (exactly 99 % after a fade must count as reached).
    static let floatSlack: Float = 1e-6
    /// Duck ramps (99 % times): down quickly when a discrete sound starts, back up gently.
    static let duckAttack = 0.04
    static let duckRelease = 0.3
    /// Longer ramps, fades and ducks are clamped.
    static let maxRamp = 10.0
    static let maxDuckSeconds = 3600.0

    struct Duck: Equatable {
        var factor: Float
        var until: Double
    }

    enum StartOutcome: Equatable {
        case started(slot: Int)
        /// Already running with the same file: gain and rate ramp to the new values.
        case retargeted(slot: Int)
        /// Fading out with the same file: faded back in on the same voice (no restart).
        case revived(slot: Int)
        /// Running with another file: the old voice fades out while the new one fades in.
        case crossfaded(old: Int, new: Int)
        /// No loop voice free (and none fading out to take over): nothing changed.
        case refused
    }

    struct Counters: Equatable {
        var starts = 0, retargets = 0, revivals = 0, crossfades = 0, steals = 0, refused = 0
        var failed = 0, releases = 0, ticks = 0, paramCommands = 0
    }

    private(set) var slots: [LoopSlot]
    private(set) var ducks: [LoopID: Duck] = [:]
    /// Last clock time any loop was audible (volume × master > audibleThreshold), -infinity if never.
    private(set) var lastAudible = -Double.infinity
    /// When the queue must run the next advance; nil while every slot is settled (no ticks, no timer).
    private(set) var nextTickDue: Double?
    private(set) var lastTickAt = -Double.infinity
    private(set) var counters = Counters()
    private var nextGeneration: UInt64 = 1

    init(slots count: Int) {
        slots = Array(repeating: LoopSlot(), count: max(1, count))
    }

    // MARK: Queries

    var inUse: Bool { slots.contains { $0.inUse } }
    var hasPendingStarts: Bool { slots.contains { $0.phase == .pending } }
    var urlsInUse: Set<URL> { Set(slots.compactMap { $0.inUse ? $0.url : nil }) }

    /// The slot `id` plays on (pending or playing, not fading out).
    func currentSlot(of id: LoopID) -> Int? {
        slots.firstIndex { $0.inUse && $0.owner == id && !$0.releasing }
    }

    func isActive(_ id: LoopID) -> Bool { currentSlot(of: id) != nil }

    /// Duck factor in effect for `id` at `now` (1 = not ducked).
    func duckFactor(_ id: LoopID, at now: Double) -> Float {
        guard let d = ducks[id], d.until > now else { return 1 }
        return d.factor
    }

    /// Clock time until which a loop is audible, `tail` included: now + tail while a slot is, or is ramping to
    /// be, above the threshold (an over-estimate is safe for the impact gate); else the last audible moment + tail;
    /// 0 if no loop was ever audible.
    func audibleUntil(now: Double, master: Float, tail: Double) -> Double {
        let audibleNow = slots.contains {
            $0.inUse && max($0.volume, $0.targetVolume) * master > Self.audibleThreshold
        }
        if audibleNow { return max(now, lastAudible) + tail }
        return lastAudible.isFinite ? lastAudible + tail : 0
    }

    // MARK: API mutations (caller thread, under the lock)

    /// startLoop. `gain`, `rate` sanitized by the caller; `url` is the cache key.
    @discardableResult
    mutating func start(_ id: LoopID, url: URL, gain: Float, rate: Float, fadeIn: Double, now: Double) -> StartOutcome {
        let ramp = Self.sanitizedRamp(fadeIn)
        defer { scheduleTick(now) }
        let current = currentSlot(of: id)
        if let i = current, slots[i].url == url {
            setTargets(i, gain: gain, rate: rate, ramp: ramp, now: now)
            counters.retargets += 1
            return .retargeted(slot: i)
        }
        if let r = slots.firstIndex(where: { $0.phase == .playing && $0.releasing && $0.owner == id && $0.url == url }) {
            if let i = current { beginRelease(i, fadeOut: ramp, now: now) }
            catchUp(r, to: now)
            var s = slots[r]
            s.releasing = false
            s.silentSince = nil
            s.fade.ramp(to: 1, over: ramp)
            s.gain.ramp(to: gain, over: ramp)
            s.rate.ramp(to: rate, over: ramp)
            slots[r] = s
            counters.revivals += 1
            if let i = current {
                counters.crossfades += 1
                return .crossfaded(old: i, new: r)
            }
            return .revived(slot: r)
        }
        guard let j = freeSlot(excluding: current) else {
            counters.refused += 1
            return .refused
        }
        if let i = current { beginRelease(i, fadeOut: ramp, now: now) }
        if slots[j].inUse { counters.steals += 1 }       // a fading-out voice is taken over (its node restarts)
        var s = LoopSlot()
        s.phase = .pending
        s.owner = id
        s.url = url
        s.generation = nextGeneration
        nextGeneration &+= 1
        s.gain.jump(to: gain)
        s.rate.jump(to: rate)
        s.fade.ramp(to: 1, over: ramp)
        s.duck.jump(to: duckFactor(id, at: now))
        s.lastTick = now
        slots[j] = s
        counters.starts += 1
        if let i = current {
            counters.crossfades += 1
            return .crossfaded(old: i, new: j)
        }
        return .started(slot: j)
    }

    /// updateLoop. False (no-op) if `id` is not running.
    @discardableResult
    mutating func update(_ id: LoopID, gain: Float, rate: Float, ramp: Double, now: Double) -> Bool {
        guard let i = currentSlot(of: id) else { return false }
        setTargets(i, gain: gain, rate: rate, ramp: Self.sanitizedRamp(ramp), now: now)
        scheduleTick(now)
        return true
    }

    /// stopLoop. False if `id` is not running. A start the queue has not scheduled yet is dropped at once.
    @discardableResult
    mutating func stop(_ id: LoopID, fadeOut: Double, now: Double) -> Bool {
        guard let i = currentSlot(of: id) else { return false }
        if slots[i].phase == .pending {
            slots[i] = LoopSlot()
            counters.releases += 1
            return true
        }
        beginRelease(i, fadeOut: Self.sanitizedRamp(fadeOut), now: now)
        scheduleTick(now)
        return true
    }

    /// duckLoop. Overlapping ducks of the same loop merge (deepest factor, latest end). The window is kept even if
    /// the loop is not running, so a loop started inside it starts ducked. True if a slot of `id` is in use.
    @discardableResult
    mutating func duck(_ id: LoopID, factor: Float, duration: Double, now: Double) -> Bool {
        let f = factor.isNaN ? 1 : min(max(factor, 0), 1)
        let seconds = duration.isNaN ? 0 : min(max(duration, 0), Self.maxDuckSeconds)
        pruneDucks(now)
        guard seconds > 0, f < 1 || ducks[id] != nil else { return false }   // factor 1 alone changes nothing
        if let d = ducks[id] {
            ducks[id] = Duck(factor: min(d.factor, f), until: max(d.until, now + seconds))
        } else {
            ducks[id] = Duck(factor: f, until: now + seconds)
        }
        let want = duckFactor(id, at: now)
        var touched = false
        for i in slots.indices where slots[i].inUse && slots[i].owner == id {
            if slots[i].phase == .pending {
                slots[i].duck.jump(to: want)
            } else if slots[i].duck.target != want {
                catchUp(i, to: now)                 // the attack starts now, not at the next tick
                slots[i].duck.ramp(to: want, over: want < slots[i].duck.value ? Self.duckAttack : Self.duckRelease)
            }
            touched = true
        }
        if touched { scheduleTick(now) }
        return touched
    }

    /// Records the current audibility before the master volume changes (keeps loopsAudibleUntil exact).
    mutating func noteAudible(now: Double, master: Float) {
        if slots.contains(where: { $0.phase == .playing && $0.volume * master > Self.audibleThreshold }) {
            lastAudible = max(lastAudible, now)
        }
    }

    // MARK: Queue side (audio queue, under the lock)

    /// Marks the pending slots playing (their fade starts now) and returns what to schedule.
    mutating func takePendingStarts(now: Double) -> [LoopStart] {
        var starts: [LoopStart] = []
        for i in slots.indices where slots[i].phase == .pending {
            guard let url = slots[i].url else { slots[i] = LoopSlot(); continue }
            slots[i].phase = .playing
            slots[i].lastTick = now
            slots[i].appliedVolume = slots[i].volume
            slots[i].appliedRate = slots[i].rate.value
            starts.append(LoopStart(slot: i, generation: slots[i].generation, url: url,
                                    volume: slots[i].volume, rate: slots[i].rate.value))
        }
        if !starts.isEmpty { scheduleTick(now) }
        return starts
    }

    /// The file could not be decoded or the engine could not start: the slot is freed (the loop is not active).
    mutating func startFailed(slot: Int, generation: UInt64) {
        guard slots.indices.contains(slot), slots[slot].generation == generation, slots[slot].inUse else { return }
        slots[slot] = LoopSlot()
        counters.failed += 1
    }

    /// Advances every playing slot to `now` and returns the node work: new parameters for changed slots, releases
    /// of fully faded-out ones. Sets nextTickDue (nil once everything is settled).
    mutating func advance(now: Double, master: Float) -> [LoopCommand] {
        var commands: [LoopCommand] = []
        var audible = false
        for i in slots.indices where slots[i].phase == .playing {
            var s = slots[i]
            let dt = max(0, now - s.lastTick)
            s.lastTick = now
            s.gain.advance(dt)
            s.rate.advance(dt)
            s.fade.advance(dt)
            s.duck.advance(dt)
            if let owner = s.owner {                     // a duck window that ended: ramp back up from now
                let want = duckFactor(owner, at: now)
                if s.duck.target != want {
                    s.duck.ramp(to: want, over: want < s.duck.value ? Self.duckAttack : Self.duckRelease)
                }
            }
            if s.releasing {
                if s.silentSince == nil,
                   s.fade.value <= Self.releaseFadeFloor + Self.floatSlack
                    || s.gain.value * s.fade.value * s.duck.value <= Self.releaseVolumeFloor {
                    s.silentSince = now
                    s.fade.jump(to: 0)
                }
                if let since = s.silentSince, now - since >= Self.releaseSettle - 1e-9 {
                    commands.append(.release(slot: i, generation: s.generation))
                    slots[i] = LoopSlot()
                    counters.releases += 1
                    continue
                }
            }
            let volume = s.volume, rate = s.rate.value
            if volume * master > Self.audibleThreshold { audible = true }
            if s.appliedVolume != volume || s.appliedRate != rate {
                commands.append(.params(slot: i, generation: s.generation, volume: volume, rate: rate))
                s.appliedVolume = volume
                s.appliedRate = rate
                counters.paramCommands += 1
            }
            slots[i] = s
        }
        if audible { lastAudible = max(lastAudible, now) }
        pruneDucks(now)
        counters.ticks += 1
        lastTickAt = now
        nextTickDue = needsTicks(now) ? now + Self.tickInterval : nil
        return commands
    }

    /// Frees every slot (shutdown). Returns the playing slots whose voices must be stopped.
    mutating func releaseAll() -> [LoopCommand] {
        var commands: [LoopCommand] = []
        for i in slots.indices where slots[i].inUse {
            if slots[i].phase == .playing { commands.append(.release(slot: i, generation: slots[i].generation)) }
            slots[i] = LoopSlot()
            counters.releases += 1
        }
        ducks.removeAll()
        nextTickDue = nil
        return commands
    }

    // MARK: Helpers

    static func sanitizedRamp(_ seconds: Double) -> Double {
        guard seconds.isFinite, seconds > 0 else { return seconds == .infinity ? maxRamp : 0 }
        return min(seconds, maxRamp)
    }

    private mutating func setTargets(_ i: Int, gain: Float, rate: Float, ramp: Double, now: Double) {
        if slots[i].phase == .pending {                 // not audible yet: start with the new values
            slots[i].gain.jump(to: gain)
            slots[i].rate.jump(to: rate)
        } else {
            catchUp(i, to: now)
            slots[i].gain.ramp(to: gain, over: ramp)
            slots[i].rate.ramp(to: rate, over: ramp)
        }
    }

    private mutating func beginRelease(_ i: Int, fadeOut: Double, now: Double) {
        guard !slots[i].releasing else { return }
        catchUp(i, to: now)
        slots[i].releasing = true
        slots[i].fade.ramp(to: 0, over: fadeOut)
    }

    /// Advances a playing slot's ramps to `now` before a new target is set, so the new ramp starts at the call
    /// (not at the slot's last tick) and the running one keeps its exact course. Nodes are updated at the next tick.
    private mutating func catchUp(_ i: Int, to now: Double) {
        guard slots[i].phase == .playing else { return }
        let dt = now - slots[i].lastTick
        guard dt > 0 else { return }
        slots[i].gain.advance(dt)
        slots[i].rate.advance(dt)
        slots[i].fade.advance(dt)
        slots[i].duck.advance(dt)
        slots[i].lastTick = now
    }

    /// An idle slot, else the quietest slot that is fading out (taken over), else nil.
    private func freeSlot(excluding excluded: Int?) -> Int? {
        if let i = slots.firstIndex(where: { !$0.inUse }) { return i }
        return slots.indices
            .filter { $0 != excluded && slots[$0].releasing }
            .min { slots[$0].volume < slots[$1].volume }
    }

    /// The next tick is due now, but never sooner than tickInterval after the previous one (≤ 100 Hz).
    private mutating func scheduleTick(_ now: Double) {
        let earliest = max(now, lastTickAt + Self.tickInterval)
        nextTickDue = min(nextTickDue ?? earliest, earliest)
    }

    private func needsTicks(_ now: Double) -> Bool {
        slots.contains { s in
            guard s.phase == .playing else { return false }
            let window = s.owner.map { (ducks[$0]?.until ?? -.infinity) > now } ?? false   // must ramp back on time
            return !s.isSettled(duckWindowOpen: window)
        }
    }

    private mutating func pruneDucks(_ now: Double) {
        ducks = ducks.filter { $0.value.until > now }
    }
}
