// SoundEngine+Scheduling.swift — delayed one-shots (combo announcer lines at +200 ms), their cancellation, and
// cache eviction on pack switches. Runs on SoundEngine's audio queue.
//
// A delayed play is entered into `delays` (a DelayQueue under the engine lock) by the caller, so cancelDelayed()
// and busyUntil see it at once. The queue then decodes the clip ahead of time if it is not cached (so the start
// is not delayed by decoding, and busyUntil can be announced) and arms one DeadlineTimer for the earliest due
// play. When it fires, every play due within `timerTolerance` is popped under the lock — from then on it counts
// as started and can no longer be cancelled — and goes through the normal voice path (playOnQueue), so
// SLAPPER_MUTE, the master volume and voice stealing apply unchanged. The offline test engine with its virtual
// clock has no timer: render(frames:) splits its slices at due frames and starts the plays there.
import Foundation
import SlapCore

extension SoundEngine {
    /// Real clock: plays due within this window start together (the timer never fires early; this only covers
    /// the DispatchTime ↔ MonotonicClock conversion).
    static let timerTolerance: Double = 0.001
    /// Longer delays are clamped.
    static let maxDelaySeconds: Double = 3600
    /// More pending delayed plays than this are refused (logged): announcer lines need a handful.
    static let maxPendingDelayed = 64

    /// Plays `request` after `delay` seconds (DispatchSourceTimer on the audio queue, ≤ 5 ms leeway).
    /// busyUntil is extended when the delayed sound actually starts (and pre-announced at schedule time when the
    /// clip length is known, so the impact gate covers the announcer too). delay ≤ 0 behaves like play(_:).
    /// The delay counts from this call. An uncached clip is decoded right away, not when it is due. Delays are
    /// clamped to maxDelaySeconds; beyond maxPendingDelayed pending plays the request is dropped (logged).
    public func play(_ request: SoundRequest, after delay: Double, channel: SoundChannel) {
        guard delay > 0 else { return play(request) }        // also NaN
        let url = Self.cacheKey(request.url)
        let rate = Self.sanitizedRate(request.rate)
        let volume = Self.sanitizedVolume(request.volume)
        let wait = min(delay, Self.maxDelaySeconds)
        let entry: (id: UInt64, due: Double, known: Bool)? = locked {
            guard !_shutDown else { return nil }
            guard delays.count < Self.maxPendingDelayed else { return nil }
            let due = nowLocked() + wait
            let busyEnd = _durations[url].map { due + $0 / Double(rate) + Self.playbackTail }
            let id = delays.add(url: url, volume: volume, rate: rate, channel: channel, due: due, busyEnd: busyEnd)
            return (id, due, busyEnd != nil)
        }
        guard let entry else {
            if !locked({ _shutDown }) {
                soundEngineLog.error("""
                    play(after:): \(Self.maxPendingDelayed) delayed plays pending, \
                    \(url.lastPathComponent, privacy: .public) dropped
                    """)
            }
            return
        }
        q.async { [self] in prepareDelayed(entry.id, url: url, rate: rate, due: entry.due, announced: entry.known) }
    }

    /// Cancels delayed plays of `channel` (nil = all) that have not started yet (alarm start, pack switch, quit).
    /// Takes effect before it returns: a cancelled play never starts and its busyUntil announcement is retracted.
    /// Sounds that already started keep playing.
    public func cancelDelayed(channel: SoundChannel?) {
        let removed = locked { delays.cancel(channel: channel) }
        guard removed > 0 else { return }
        q.async { [self] in armDelayTimer() }
    }

    /// Releases cached buffers not in `keep` (pack switch; decoded audio costs ≈375 KB per second).
    /// Blocks until done. Evicted clips are decoded again on their next preload() or play(); a sound that is
    /// playing keeps its buffer until it ends.
    public func evictCache(keeping keep: Set<URL>) {
        let keys = Set(keep.map(Self.cacheKey))
        q.sync {
            guard !isShutDown else { return }
            for url in Array(cachedURLs) where !keys.contains(url) { setCached(nil, for: url) }
        }
    }

    /// Bytes currently held by decoded buffers (Settings › 關於 and the memory cap).
    public var cachedBytes: Int { locked { _cachedBytes } }

    // MARK: - Queue work

    /// Decodes the clip ahead of its start if needed, announces busyUntil, keeps the engine from idling out
    /// before the play, and (re)arms the timer.
    private func prepareDelayed(_ id: UInt64, url: URL, rate: Float, due: Double, announced: Bool) {
        guard !isShutDown else { return }
        if locked({ delays.contains(id) }) {
            if !isCached(url) {
                do {
                    try store(AudioDecoder.decode(url, to: currentFormat, maxSeconds: Self.maxClipSeconds), for: url)
                } catch {
                    soundEngineLog.error("play(after:): \(AudioDecoder.describe(error), privacy: .public)")
                    locked { _ = delays.drop(id) }
                    armDelayTimer()
                    return
                }
            }
            if !announced {
                locked {
                    if let seconds = _durations[url] {
                        delays.announce(id, busyEnd: due + seconds / Double(rate) + Self.playbackTail)
                    }
                }
            }
            activityEnd = max(activityEnd, due)              // the idle policy must not pause before the start
            armIdleTimer()
        }
        armDelayTimer()
    }

    /// Real clock: arms the timer for the earliest pending play, or disarms it.
    func armDelayTimer() {
        guard !virtualClock, !isShutDown else { return }
        guard let next = locked({ delays.nextDue }) else {
            delayTimer?.disarm()
            return
        }
        if delayTimer == nil {
            delayTimer = DeadlineTimer(queue: q) { [weak self] in self?.delayTimerFired() }
        }
        delayTimer?.arm(at: next)
    }

    private func delayTimerFired() {
        guard !isShutDown else { return }
        startDueDelayed(tolerance: Self.timerTolerance)
        armDelayTimer()
    }

    /// Starts every pending play due within `tolerance`, in due order. The pre-announced busyUntil is committed
    /// as the play is popped, so busyUntil never dips between the pop and the start.
    @discardableResult
    func startDueDelayed(tolerance: Double) -> Int {
        guard !isShutDown else { return 0 }
        let due: [DelayedPlay] = locked {
            let plays = delays.popDue(now: nowLocked(), tolerance: tolerance)
            for p in plays { if let b = p.busyEnd { _busyUntil = max(_busyUntil, b) } }
            return plays
        }
        for p in due {
            let lateness = now() - p.due
            stats.delayedPlays += 1
            stats.lastDelayLateness = lateness
            stats.maxDelayLateness = max(stats.maxDelayLateness ?? lateness, lateness)
            playOnQueue(p.url, volume: p.volume, rate: p.rate)
        }
        return due.count
    }
}
