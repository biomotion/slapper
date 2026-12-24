// SoundEngine+Loops.swift — continuous loops (Lid Creak, anti-theft sirens) on the SAME AVAudioEngine as the
// one-shot voices.
//
// Design (docs/ARCHITECTURE.md §5.3): loops get their own dedicated voices (player → varispeed → mixer,
// SoundEngine.loopVoiceCount of them), outside the one-shot pool, so a slap can never steal a siren. A loop
// schedules its buffer with .loops (sample-exact, seamless wrap) and ramps gain/rate on the audio queue: every
// change goes into the LoopBank (under the engine lock) as a one-pole target, and a tick at most every
// LoopBank.tickInterval (≤ 100 Hz, DeadlineTimer; offline: render(frames:)) advances the ramps and writes the node
// parameters. Between ticks the mixer slews the player volume (≤ 25 ms for a full-scale step), so there is no
// zipper noise. Calls coalesce: however often updateLoop runs, the nodes see ≤ 100 updates per second. The ticks
// stop once every loop is settled. busyUntil is NOT extended by loops (the creak would otherwise gate every slap);
// the impact gate sees loops through `loopsAudibleUntil`. Loops go through the main mixer, so masterVolume and
// SLAPPER_MUTE=1 (bit-exact silence) apply to them too. A loop voice in use keeps the idle policy from pausing.
//
// Loop voices idle at volume 0: the mixer slews an input's volume from its previous value, so a fade-in on a voice
// left at another volume would start with a click. The varispeed is bypassed while a loop plays at rate 1; once
// its rate leaves 1 the unit stays active until the voice is released (switching it on only delays the stream by
// one sample, switching it back off would skip one).
import AVFAudio
import Foundation
import SlapCore

/// Identifies one concurrently running loop.
public struct LoopID: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public static let creak: LoopID = "creak"
    public static let siren: LoopID = "siren"
}

/// A dedicated loop voice. Owned by the audio queue.
final class LoopVoice {
    let player = AVAudioPlayerNode()
    let varispeed = AVAudioUnitVarispeed()
    var mixerBus: AVAudioNodeBus = 0
    /// LoopBank slot generation and file currently scheduled (nil: free).
    var generation: UInt64 = 0
    var url: URL?
    var buffer: AVAudioPCMBuffer?
    /// The engine was stopped under it (device change): re-schedule on the next start.
    var needsRestart = false

    func clear() {
        url = nil
        buffer = nil
        needsRestart = false
    }
}

extension SoundEngine {
    /// Starts (or retargets, if already running with the same URL) a seamless loop. Gain 0...1 (× master),
    /// rate 0.25...4. Decodes uncached files on the audio queue.
    ///
    /// The loop fades in over `fadeIn` seconds (one-pole, 99 % after `fadeIn`). Retargeting ramps gain and rate
    /// over `fadeIn` without restarting the buffer; a loop that is still fading out after stopLoop with the same
    /// URL fades back in on the same voice. A different URL crossfades (old voice out, new voice in, both over
    /// `fadeIn`). If every loop voice is busy, a voice that is fading out is taken over; if none is, the call is
    /// refused (logged). A file that cannot be decoded leaves the loop inactive (logged). Unless refused,
    /// isLoopActive(id) is true as soon as this returns. Preload the file to keep decoding off the audio queue.
    public func startLoop(_ id: LoopID, url: URL, gain: Float, rate: Float = 1, fadeIn: Double = 0.05) {
        let key = Self.cacheKey(url)
        let g = Self.sanitizedVolume(gain), r = Self.sanitizedRate(rate)
        let outcome: LoopBank.StartOutcome? = locked {
            guard !_shutDown else { return nil }
            return loopBank.start(id, url: key, gain: g, rate: r, fadeIn: fadeIn, now: nowLocked())
        }
        guard let outcome else { return }
        if outcome == .refused {
            soundEngineLog.error("""
                startLoop \(id.rawValue, privacy: .public): all \(self.loopVoices.count) loop voices busy, \
                \(key.lastPathComponent, privacy: .public) not started
                """)
            return
        }
        q.async { [self] in serviceLoops() }
    }

    /// Ramps a running loop to new targets over `ramp` seconds. No-op if the loop is not running.
    ///
    /// One-pole ramps (99 % after `ramp`) from wherever the previous ramp is; the nodes are updated at ≤ 100 Hz
    /// however often this is called (the newest targets win). Cheap enough to call on every lid sample.
    public func updateLoop(_ id: LoopID, gain: Float, rate: Float, ramp: Double = 0.05) {
        let g = Self.sanitizedVolume(gain), r = Self.sanitizedRate(rate)
        let kick: Bool = locked {
            guard !_shutDown else { return false }
            let tickerIdle = loopBank.nextTickDue == nil
            return loopBank.update(id, gain: g, rate: r, ramp: ramp, now: nowLocked()) && tickerIdle
        }
        if kick { q.async { [self] in armLoopTicker() } }
    }

    /// Fades out and releases the loop's voice. Idempotent.
    ///
    /// isLoopActive(id) is false as soon as this returns; the fade (one-pole, 99 % after `fadeOut`) is still
    /// audible for about `fadeOut` and loopsAudibleUntil covers it. The voice is stopped once the volume has been 0
    /// for LoopBank.releaseSettle, so the output afterwards is exactly zero.
    public func stopLoop(_ id: LoopID, fadeOut: Double = 0.08) {
        let kick: Bool = locked { !_shutDown && loopBank.stop(id, fadeOut: fadeOut, now: nowLocked()) }
        if kick { q.async { [self] in serviceLoops() } }
    }

    /// True from startLoop until stopLoop (or a failed start, or shutdown).
    public func isLoopActive(_ id: LoopID) -> Bool {
        locked { loopBank.isActive(id) }
    }

    /// MonotonicClock time until which any loop is audible (gain > 0.01), for the impact gate.
    ///
    /// "Audible" is the loop's volume (gain × fade × duck) × masterVolume above LoopBank.audibleThreshold — now or
    /// as ramped to — plus the same playbackTail as busyUntil (output latency, chassis ringing). While a loop is
    /// audible this is now + tail; afterwards the last audible moment + tail; 0 if no loop was ever audible.
    /// SLAPPER_MUTE does not change it (muted checks behave like real use).
    public var loopsAudibleUntil: Double {
        locked { loopBank.audibleUntil(now: nowLocked(), master: _masterVolume, tail: Self.playbackTail) }
    }

    /// Temporarily scales a loop (ducking) to `factor` (0...1) for `duration` seconds, then ramps back.
    ///
    /// Ramps down over LoopBank.duckAttack and back up over LoopBank.duckRelease (99 % times) once `duration` has
    /// passed. Overlapping ducks merge: the deepest factor until the latest end. The window is kept even when the
    /// loop is not running, so a loop started inside it starts ducked.
    public func duckLoop(_ id: LoopID, factor: Float, duration: Double) {
        let kick: Bool = locked { !_shutDown && loopBank.duck(id, factor: factor, duration: duration, now: nowLocked()) }
        if kick { q.async { [self] in armLoopTicker() } }
    }

    // MARK: - Queue work

    /// Schedules the loop starts the API has queued, stops voices the bank no longer assigns, then (re)arms the
    /// tick timer.
    func serviceLoops() {
        guard !isShutDown else { return }
        let starts = locked { loopBank.takePendingStarts(now: nowLocked()) }
        for s in starts { startLoopVoice(s) }
        reconcileLoopVoices()
        armLoopTicker()
    }

    /// A voice that was taken over from a fading loop keeps playing the old loop until its new start is scheduled;
    /// if that start is dropped (stopped while pending, or the file failed), nothing else would stop it.
    private func reconcileLoopVoices() {
        var stopped = false
        for (i, v) in loopVoices.enumerated() where v.url != nil {
            let assigned = locked { loopBank.slots[i].phase == .playing && loopBank.slots[i].generation == v.generation }
            guard !assigned else { continue }
            v.player.volume = 0
            v.player.stop()
            v.varispeed.bypass = true
            v.varispeed.rate = 1
            v.clear()
            stats.loopOrphansStopped += 1
            stopped = true
        }
        if stopped, !locked({ loopBank.inUse }) {
            activityEnd = max(activityEnd, now())
            armIdleTimer()
        }
    }

    private func startLoopVoice(_ s: LoopStart) {
        if !isCached(s.url) {
            do {
                try store(AudioDecoder.decode(s.url, to: currentFormat, maxSeconds: Self.maxClipSeconds), for: s.url)
            } catch {
                soundEngineLog.error("startLoop: \(AudioDecoder.describe(error), privacy: .public)")
                locked { loopBank.startFailed(slot: s.slot, generation: s.generation) }
                return
            }
        }
        // ensureRunning() may re-convert the cache (output rate changed while stopped): look up afterwards.
        guard ensureRunning(), let buffer = cachedOnQueue(s.url), AudioDecoder.sameLayout(buffer.format, currentFormat) else {
            soundEngineLog.error("startLoop: engine not running, \(s.url.lastPathComponent, privacy: .public) not started")
            locked { loopBank.startFailed(slot: s.slot, generation: s.generation) }
            return
        }
        let v = loopVoices[s.slot]
        v.player.stop()                          // the voice may have been taken over from a fading loop
        v.varispeed.bypass = s.rate == 1
        v.varispeed.rate = s.rate
        v.player.volume = s.volume
        v.player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        scheduledSinceRender = true
        v.player.play()
        v.generation = s.generation
        v.url = s.url
        v.buffer = buffer
        v.needsRestart = false
        noteUse(s.url)
        stats.loopStarts += 1
        activityEnd = max(activityEnd, now())
        armIdleTimer()                           // disarmed while a loop voice is in use
    }

    /// Advances the ramps to now and writes the changed node parameters (≤ every LoopBank.tickInterval).
    func loopTick() {
        guard !isShutDown else { return }
        let (t, commands) = locked {
            let t = nowLocked()
            return (t, loopBank.advance(now: t, master: _masterVolume))
        }
        stats.loopTicks += 1
        if let last = stats.lastLoopTick {
            stats.minLoopTickSpacing = min(stats.minLoopTickSpacing ?? .infinity, t - last)
        }
        stats.lastLoopTick = t
        apply(commands)
        armLoopTicker()
    }

    /// Offline virtual clock: runs the loop tick when it is due (called by render(frames:)).
    func tickLoopsIfDue(tolerance: Double) {
        guard let due = locked({ loopBank.nextTickDue }), due <= now() + tolerance else { return }
        loopTick()
    }

    func apply(_ commands: [LoopCommand]) {
        var released = false
        for c in commands {
            switch c {
            case let .params(slot, generation, volume, rate):
                let v = loopVoices[slot]
                guard v.generation == generation, v.url != nil else { continue }
                v.player.volume = volume
                if rate != 1, v.varispeed.bypass { v.varispeed.bypass = false }
                if v.varispeed.rate != rate { v.varispeed.rate = rate }
                stats.loopParamWrites += 1
            case let .release(slot, generation):
                let v = loopVoices[slot]
                guard v.generation == generation, v.url != nil else { continue }
                v.player.stop()
                v.varispeed.bypass = true
                v.varispeed.rate = 1
                v.clear()
                stats.loopReleases += 1
                released = true
            }
        }
        if released, !locked({ loopBank.inUse }) {
            activityEnd = max(activityEnd, now())   // idle policy: counts from the end of the last loop
            armIdleTimer()
        }
    }

    /// Real clock: arms the timer for the next tick, or disarms it while every loop is settled.
    func armLoopTicker() {
        guard !virtualClock, !isShutDown else { return }
        guard let due = locked({ loopBank.nextTickDue }) else {
            loopTimer?.disarm()
            return
        }
        if loopTimer == nil {
            loopTimer = DeadlineTimer(queue: q) { [weak self] in self?.loopTick() }
        }
        loopTimer?.arm(at: due)
    }

    /// After the engine was stopped under playing loops (device or rate change): schedules their buffers again
    /// (from the start, re-converted to the current format) with the current volume and rate.
    func restartLoopVoices() {
        for (i, v) in loopVoices.enumerated() where v.needsRestart {
            v.needsRestart = false
            guard let url = v.url else { continue }
            let slot: LoopSlot? = locked {
                let s = loopBank.slots[i]
                return s.phase == .playing && s.generation == v.generation ? s : nil
            }
            guard let slot else {                // released or taken over meanwhile
                v.clear()
                continue
            }
            var buffer = cachedOnQueue(url)
            if buffer == nil {
                buffer = try? AudioDecoder.decode(url, to: currentFormat, maxSeconds: Self.maxClipSeconds)
                if let buffer { try? store(buffer, for: url) }
            }
            guard let buffer, AudioDecoder.sameLayout(buffer.format, currentFormat) else {
                soundEngineLog.error("loop \(url.lastPathComponent, privacy: .public) could not be restarted")
                v.clear()
                locked { loopBank.startFailed(slot: i, generation: slot.generation) }
                continue
            }
            let volume = slot.volume, rate = slot.rate.value
            v.varispeed.bypass = rate == 1
            v.varispeed.rate = rate
            v.player.volume = volume
            v.player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            scheduledSinceRender = true
            v.player.play()
            v.buffer = buffer
            stats.loopRestarts += 1
        }
    }
}
