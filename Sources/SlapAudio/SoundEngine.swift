// SoundEngine.swift — low-latency, overlapping clip playback on one AVAudioEngine.
//
// Graph: N one-shot voices + loopVoiceCount loop voices, each AVAudioPlayerNode → AVAudioUnitVarispeed →
// mainMixerNode → outputNode.
// - Clips are decoded once and converted to the canonical format (Float32, deinterleaved, 2 ch, output
//   hardware rate), so neither the players nor the mixer resample at play time.
// - The engine starts lazily on the first play(); every voice is then pre-rolled with play(), so a trigger is a
//   single scheduleBuffer(.interrupts): ~17 ms to the first sample on this Air, vs ~51 ms for play() on a
//   stopped player and ~63 ms from a stopped engine (probe-kit/toolchain/audio).
// - Varispeed is bypassed whenever the voice's rate is 1 (a running unit costs ~0.45 % of a core even when silent).
// - Idle policy: pause() after idleSuspendSeconds without playback. isAutoShutdownEnabled never stops the device
//   on macOS 27.0.1; pause() does (within 300 ms) and start() resumes in ~10 ms.
// - Never touches engine.inputNode (it creates the input path: mic indicator / microphone TCC prompt).
// - SLAPPER_MUTE=1 in the environment forces mainMixerNode.outputVolume = 0, which renders bit-exact silence
//   (delayed plays go through the same mixer).
// - Delayed one-shots and cache eviction live in Scheduling/ (SoundEngine+Scheduling.swift): pending plays sit in
//   a DelayQueue under the lock and are started on the queue by a DeadlineTimer (offline: by render(frames:)
//   when the virtual clock reaches them).
// - Loops (Lid Creak, sirens) live in Loops/ (SoundEngine+Loops.swift, LoopBank.swift): dedicated voices outside
//   the one-shot pool, buffers scheduled with .loops, gain/rate/fade/duck one-pole ramps applied at ≤ 100 Hz by a
//   DeadlineTimer (offline: by render(frames:)). Loops never extend busyUntil (see loopsAudibleUntil) and keep the
//   idle policy from pausing the engine while a loop voice is in use.
//
// Threading: a private serial queue owns the engine, the voices and the buffer cache. Public members are
// thread-safe. play(), warmUp(), cancelDelayed() and the property setters return immediately; preload(),
// evictCache() and shutdown() block until their work is done. busyUntil, masterVolume, idleSuspendSeconds, the
// clip-duration index, the cache byte count, the pending delayed plays and the loop bank are guarded by a lock so
// any thread can use them without waiting for the queue.
import AVFAudio
import Foundation
import os
import SlapCore

let soundEngineLog = Logger(subsystem: "slapper", category: "SoundEngine")
private let log = soundEngineLog

/// Low-latency, overlapping playback: one AVAudioEngine, a pool of pre-rolled
/// AVAudioPlayerNode → AVAudioUnitVarispeed voices, clips pre-decoded to the output format.
/// All methods are thread-safe and non-blocking for the caller (work runs on an internal queue),
/// except preload() (decodes on the calling thread), evictCache() and shutdown() (wait for the queue).
public final class SoundEngine {
    static let fallbackSampleRate: Double = 48_000
    /// Added to busyUntil: covers output latency and the chassis ringing after our own sound.
    static let playbackTail: Double = 0.2
    /// Longer files are truncated (decoded stereo Float32 costs ~375 KB per second at 48 kHz).
    static let maxClipSeconds: Double = 60
    /// AVAudioUnitVarispeed's supported range.
    static let rateRange: ClosedRange<Float> = 0.25...4
    /// idleSuspendSeconds at or above this (including .infinity) never pauses the engine.
    static let neverSuspend: Double = 1e6
    /// Dedicated loop voices (creak, siren, and room for a crossfade).
    static let loopVoiceCount = 4

    private final class Voice {
        let player = AVAudioPlayerNode()
        let varispeed = AVAudioUnitVarispeed()
        var mixerBus: AVAudioNodeBus = 0
        var startedAt = -Double.infinity    // clock time of the last trigger: LRU and steal order
        var endsAt = -Double.infinity       // estimated end of the current sound (rate applied)
    }

    private let engine: AVAudioEngine
    let q = DispatchQueue(label: "slapper.audio", qos: .userInteractive)
    private let voices: [Voice]
    let loopVoices: [LoopVoice]             // never in the one-shot pool (Loops/)
    private let offline: Bool               // manual-rendering test engine
    /// The clock only advances in render(frames:) (offline test engine, unless built with realTimeClock).
    let virtualClock: Bool
    private let forceMute: Bool

    // Owned by q.
    private var format: AVAudioFormat       // canonical buffer and player format
    private var cache: [URL: AVAudioPCMBuffer] = [:]
    private var lastUse: [URL: Double] = [:]  // clock time a cached clip was last stored or played (LRU)
    private var wantRunning = false         // started by us and neither idle-paused nor shut down
    private var pausedForIdle = false       // paused by the idle policy (players keep their pre-roll)
    private(set) var isShutDown = false
    var activityEnd = -Double.infinity      // the idle policy pauses idleSuspendSeconds after this
    private var idleTimer: DispatchSourceTimer?
    var delayTimer: DeadlineTimer?          // real clock: armed for delays.nextDue (Scheduling/)
    var loopTimer: DeadlineTimer?           // real clock: armed for loopBank.nextTickDue (Loops/)
    var scheduledSinceRender = false        // offline: a buffer was scheduled since the last renderOffline
    private var configObserver: NSObjectProtocol?
    var stats = Stats()

    struct Stats {
        var plays = 0, steals = 0, engineStarts = 0, idlePauses = 0, configChanges = 0
        var lastStartSeconds = 0.0
        var lastVoice: Int?
        /// Delayed plays started by the timer or render(frames:), and how late they started (clock seconds).
        var delayedPlays = 0
        var lastDelayLateness: Double?
        var maxDelayLateness: Double?
        /// Clips released because the cache went above cacheLimitBytes.
        var limitEvictions = 0
        /// Loops (Loops/): buffers scheduled, re-scheduled after an engine restart, voices released, ticks, node
        /// parameter writes, and the smallest spacing between two ticks (clock seconds).
        var loopStarts = 0, loopRestarts = 0, loopReleases = 0, loopTicks = 0, loopParamWrites = 0
        /// Voices stopped because the bank no longer assigns them (a taken-over voice whose new start was dropped).
        var loopOrphansStopped = 0
        var lastLoopTick: Double?
        var minLoopTickSpacing: Double?
    }

    // Guarded by lock (readable from any thread).
    private let lock = NSLock()
    var _masterVolume: Float = 1
    var _busyUntil: Double = 0              // committed: started sounds (and play()'s pre-announcement)
    private var _idleSuspendSeconds: Double = 30
    var _durations: [URL: Double] = [:]     // seconds per cached clip (rate 1)
    var _cachedBytes = 0
    private var _cacheLimitBytes = Int.max
    private var _targetFormat: AVAudioFormat
    var _shutDown = false
    private var _virtualNow: Double = 1000  // offline clock, advanced by render(frames:)
    var delays = DelayQueue()               // pending delayed plays (Scheduling/)
    var loopBank: LoopBank                  // loop voices' targets and ramps (Loops/)

    public convenience init(voices: Int = 8) {
        self.init(engine: AVAudioEngine(), voices: voices, loopVoices: Self.loopVoiceCount, offline: false,
                  virtualClock: false, mute: Self.isMutedByEnvironment)
    }

    private init(engine: AVAudioEngine, voices count: Int, loopVoices loopCount: Int, offline: Bool,
                 virtualClock: Bool, mute: Bool) {
        self.engine = engine
        self.offline = offline
        self.virtualClock = virtualClock
        self.forceMute = mute
        self.voices = (0..<max(1, count)).map { _ in Voice() }
        self.loopVoices = (0..<max(1, loopCount)).map { _ in LoopVoice() }
        self.loopBank = LoopBank(slots: max(1, loopCount))
        let hw = Self.outputFormat(of: engine)
        let format = AudioDecoder.canonicalFormat(sampleRate: hw?.sampleRate ?? Self.fallbackSampleRate)
        self.format = format
        self._targetFormat = format

        let mixer = engine.mainMixerNode       // implicitly connects mixer -> outputNode; inputNode is never touched
        mixer.outputVolume = forceMute ? 0 : 1  // before anything can render
        if let hw { engine.connect(mixer, to: engine.outputNode, format: hw) }
        for v in voices {
            engine.attach(v.player)
            engine.attach(v.varispeed)
            v.varispeed.bypass = true
            v.mixerBus = mixer.nextAvailableInputBus
            connect(v)
        }
        for v in loopVoices {
            engine.attach(v.player)
            engine.attach(v.varispeed)
            v.varispeed.bypass = true
            v.mixerBus = mixer.nextAvailableInputBus
            connect(v)
            // The mixer slews an input's volume from its previous value (≈ 25 ms for a full-scale step): a loop
            // voice idles at 0 so every fade-in starts from silence. Released voices are left at 0 as well.
            v.player.volume = 0
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Never rebuild (or release the engine) inside the notification: hop to our queue.
            self?.q.async { self?.handleConfigurationChange() }
        }
    }

    deinit { teardown() }

    // MARK: - Public API

    /// True when SLAPPER_MUTE is set (non-empty, not "0"): the engine then renders bit-exact silence.
    public static var isMutedByEnvironment: Bool {
        muteRequested(ProcessInfo.processInfo.environment["SLAPPER_MUTE"])
    }

    /// 0...1, applied on the main mixer.
    public var masterVolume: Float {
        get { locked { _masterVolume } }
        set {
            let v = newValue.isNaN ? 0 : min(max(newValue, 0), 1)
            locked {
                loopBank.noteAudible(now: nowLocked(), master: _masterVolume)   // loopsAudibleUntil stays exact
                _masterVolume = v
            }
            q.async { [self] in applyMixerVolume() }
        }
    }

    /// Seconds without playback after which the engine is paused (the output device stops; the next play()
    /// restarts it: ~29 ms to the first sample vs ~17 ms warm). `.infinity` keeps it running. Default 30.
    /// The engine does not look at the power source: e.g. set .infinity on AC and 30 on battery.
    public var idleSuspendSeconds: Double {
        get { locked { _idleSuspendSeconds } }
        set {
            let v = newValue.isNaN ? 30 : max(newValue, 0)
            locked { _idleSuspendSeconds = v }
            q.async { [self] in armIdleTimer() }
        }
    }

    /// Upper bound for decoded audio in bytes (≈375 KB per second of clip). When a decode — preload(), a play()
    /// or a delayed play of an uncached clip — takes the cache above it, the least recently stored or played
    /// clips are released until it fits again, except the clip just decoded and clips a pending delayed play
    /// needs; a released clip that is playing keeps its buffer until it ends and is decoded again when next
    /// used. Default Int.max (no limit). Lowering it trims at the next decode.
    public var cacheLimitBytes: Int {
        get { locked { _cacheLimitBytes } }
        set { locked { _cacheLimitBytes = max(0, newValue) } }
    }

    /// Length in seconds (at rate 1) of a decoded clip; nil when it is not cached.
    public func clipDuration(_ url: URL) -> Double? {
        let key = Self.cacheKey(url)
        return locked { _durations[key] }
    }

    /// Decodes and caches the files (output-rate stereo Float32). Blocks while decoding. Already cached URLs
    /// are skipped. Every readable file is cached; afterwards the first failure is thrown (SoundEngineError).
    public func preload(_ urls: [URL]) throws {
        var firstError: Error?
        for raw in urls {
            let url = Self.cacheKey(raw)
            let (target, cached, dead) = locked { (_targetFormat, _durations[url] != nil, _shutDown) }
            if dead { throw SoundEngineError.shutDown }
            if cached { continue }
            do {
                let buffer = try AudioDecoder.decode(url, to: target, maxSeconds: Self.maxClipSeconds)
                try q.sync { try store(buffer, for: url) }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    /// Plays on a free voice (steals the oldest if all busy); lazily (re)starts the engine.
    /// Uncached URLs are decoded on first use.
    public func play(_ request: SoundRequest) {
        let url = Self.cacheKey(request.url)
        let rate = Self.sanitizedRate(request.rate)
        let volume = Self.sanitizedVolume(request.volume)
        // Publish busyUntil before returning when the clip length is known, so an impact evaluated right
        // after play() already sees our own playback.
        locked {
            guard !_shutDown, let d = _durations[url] else { return }
            _busyUntil = max(_busyUntil, nowLocked() + d / Double(rate) + Self.playbackTail)
        }
        q.async { [self] in playOnQueue(url, volume: volume, rate: rate) }
    }

    /// Starts the engine ahead of an expected sound (e.g. the lid is closing) so the next play() skips the
    /// cold start. The idle policy pauses it again after idleSuspendSeconds.
    public func warmUp() {
        q.async { [self] in
            guard !isShutDown, ensureRunning() else { return }
            activityEnd = max(activityEnd, now())
            armIdleTimer()
        }
    }

    /// MonotonicClock seconds until which our own output is (or was last) audible, including a
    /// short tail — used by the impact gate to ignore speaker vibration. Includes the pre-announced end of
    /// pending delayed plays whose clip length is known (retracted when they are cancelled).
    public var busyUntil: Double { locked { max(_busyUntil, delays.announcedBusy) } }

    /// Stops the engine and releases audio resources (idempotent; waits for the queue). Pending delayed plays
    /// are dropped and loops stop at once. The engine cannot be restarted afterwards: create a new SoundEngine.
    public func shutdown() {
        locked {
            _shutDown = true
            _durations.removeAll()
            delays.cancel(channel: nil)
            _ = loopBank.releaseAll()
        }
        q.sync { teardown() }
    }

    // MARK: - Queue work

    func playOnQueue(_ url: URL, volume: Float, rate: Float) {
        guard !isShutDown else { return }
        if cache[url] == nil {
            do {
                try store(AudioDecoder.decode(url, to: format, maxSeconds: Self.maxClipSeconds), for: url)
            } catch {
                log.error("play: \(AudioDecoder.describe(error), privacy: .public)")
                return
            }
        }
        // ensureRunning() may re-convert the cache (output rate changed while stopped): look up afterwards.
        guard ensureRunning(), var buffer = cache[url] else { return }
        if !AudioDecoder.sameLayout(buffer.format, format) {
            // Never expected; scheduleBuffer would raise an ObjC exception on a rate/channel mismatch.
            guard let fixed = try? AudioDecoder.convert(buffer, to: format) else { return }
            buffer = fixed
            setCached(fixed, for: url)
        }

        let t = now()
        let idle = voices.indices.filter { voices[$0].endsAt <= t }
        let pool = idle.isEmpty ? Array(voices.indices) : idle
        let i = pool.min { voices[$0].startedAt < voices[$1].startedAt }!   // LRU idle voice, else the oldest
        let voice = voices[i]
        if voice.endsAt > t { stats.steals += 1 }
        let duration = Double(buffer.frameLength) / buffer.format.sampleRate / Double(rate)

        voice.varispeed.rate = rate
        voice.varispeed.bypass = rate == 1
        voice.player.volume = volume
        voice.player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        scheduledSinceRender = true
        if !voice.player.isPlaying { voice.player.play() }   // normally pre-rolled by ensureRunning()
        voice.startedAt = t
        voice.endsAt = t + duration
        lastUse[url] = t
        activityEnd = max(activityEnd, voice.endsAt)
        stats.plays += 1
        stats.lastVoice = i
        locked { _busyUntil = max(_busyUntil, t + duration + Self.playbackTail) }
        armIdleTimer()
    }

    /// Caches `buffer` (converted to the current format if the output rate changed since it was decoded), then
    /// enforces cacheLimitBytes.
    func store(_ buffer: AVAudioPCMBuffer, for url: URL) throws {
        if isShutDown { throw SoundEngineError.shutDown }
        var buffer = buffer
        if !AudioDecoder.sameLayout(buffer.format, format) {
            do { buffer = try AudioDecoder.convert(buffer, to: format) } catch {
                throw SoundEngineError.conversionFailed(url, AudioDecoder.describe(error))
            }
        }
        setCached(buffer, for: url)
        lastUse[url] = now()
        trimToLimit(protecting: url)
    }

    /// Releases least recently used clips while the cache is above cacheLimitBytes (never `protected`, never a
    /// clip a pending delayed play will start or a loop voice plays).
    private func trimToLimit(protecting protected: URL) {
        let (limit, bytes) = locked { (_cacheLimitBytes, _cachedBytes) }
        guard bytes > limit else { return }
        let needed = locked { Set(delays.items.map(\.url)).union(loopBank.urlsInUse) }
        let candidates = cache.keys.filter { $0 != protected && !needed.contains($0) }
            .sorted { (lastUse[$0] ?? -.infinity) < (lastUse[$1] ?? -.infinity) }
        for url in candidates {
            guard locked({ _cachedBytes }) > limit else { break }
            setCached(nil, for: url)
            stats.limitEvictions += 1
        }
    }

    /// The only writer of `cache`: keeps the duration index and the byte count (both under the lock) in step.
    func setCached(_ buffer: AVAudioPCMBuffer?, for url: URL) {
        let old = cache[url].map(AudioDecoder.byteCount) ?? 0
        cache[url] = buffer
        if buffer == nil { lastUse.removeValue(forKey: url) }
        let new = buffer.map(AudioDecoder.byteCount) ?? 0
        let seconds = buffer.map { Double($0.frameLength) / $0.format.sampleRate }
        locked {
            _cachedBytes += new - old
            if let seconds { _durations[url] = seconds } else { _durations.removeValue(forKey: url) }
        }
    }

    // Queue-owned state for Scheduling/ and Loops/ (call on q).
    var cachedURLs: Dictionary<URL, AVAudioPCMBuffer>.Keys { cache.keys }
    func isCached(_ url: URL) -> Bool { cache[url] != nil }
    func cachedOnQueue(_ url: URL) -> AVAudioPCMBuffer? { cache[url] }
    func noteUse(_ url: URL) { if cache[url] != nil { lastUse[url] = now() } }
    var currentFormat: AVAudioFormat { format }

    /// Starts the engine if needed and pre-rolls every one-shot voice; loop voices stopped by a restart are
    /// re-scheduled. Returns false if the engine cannot start.
    @discardableResult
    func ensureRunning() -> Bool {
        if engine.isRunning { return true }
        matchOutputFormat()                     // the output device may have changed while we were stopped
        if !pausedForIdle { resetVoices() }     // players of a stopped engine still report isPlaying
        let t0 = MonotonicClock.now()
        do { try engine.start() } catch {
            log.error("engine.start failed: \(AudioDecoder.describe(error), privacy: .public)")
            wantRunning = false
            return false
        }
        stats.lastStartSeconds = MonotonicClock.now() - t0
        stats.engineStarts += 1
        for v in voices { v.player.play() }     // pre-roll: a trigger is then only scheduleBuffer(.interrupts)
        pausedForIdle = false
        wantRunning = true
        activityEnd = max(activityEnd, now())
        restartLoopVoices()
        return true
    }

    /// Re-targets the graph and the cache when the output format no longer matches. Stops the engine if it must.
    private func matchOutputFormat() {
        guard let hw = Self.outputFormat(of: engine) else { return }
        let mixerOut = engine.mainMixerNode.outputFormat(forBus: 0)
        let rateChanged = hw.sampleRate != format.sampleRate
        let outputChanged = mixerOut.sampleRate != hw.sampleRate || mixerOut.channelCount != hw.channelCount
        guard rateChanged || outputChanged else { return }
        engine.stop()
        resetVoices()
        pausedForIdle = false
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: hw)
        guard rateChanged else { return }
        log.info("output rate \(self.format.sampleRate) -> \(hw.sampleRate): re-converting \(self.cache.count) clips")
        format = AudioDecoder.canonicalFormat(sampleRate: hw.sampleRate)
        for v in voices { connect(v) }
        for v in loopVoices { connect(v) }
        for (url, old) in cache {
            // Re-decode from the file (one resampling step); fall back to converting the cached buffer.
            if let fresh = try? AudioDecoder.decode(url, to: format, maxSeconds: Self.maxClipSeconds) {
                setCached(fresh, for: url)
            } else if let converted = try? AudioDecoder.convert(old, to: format) {
                setCached(converted, for: url)
            } else {
                setCached(nil, for: url)
            }
        }
        let target = format
        locked { _targetFormat = target }
    }

    /// AVAudioEngineConfigurationChange: the engine has stopped itself (device, rate or channel change).
    private func handleConfigurationChange() {
        guard !isShutDown else { return }
        stats.configChanges += 1
        let resume = wantRunning || locked { loopBank.inUse }
        engine.stop()
        resetVoices()
        pausedForIdle = false
        wantRunning = false
        if let hw = Self.outputFormat(of: engine) {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: hw)
        }
        matchOutputFormat()
        log.info("configuration change: rate \(self.format.sampleRate), restart=\(resume)")
        if resume, ensureRunning() { armIdleTimer() }
    }

    private func connect(_ v: Voice) { connect(v.player, v.varispeed, bus: v.mixerBus) }
    private func connect(_ v: LoopVoice) { connect(v.player, v.varispeed, bus: v.mixerBus) }

    private func connect(_ player: AVAudioPlayerNode, _ varispeed: AVAudioUnitVarispeed, bus: AVAudioNodeBus) {
        engine.connect(player, to: varispeed, format: format)
        engine.connect(varispeed, to: engine.mainMixerNode, fromBus: 0, toBus: bus, format: format)
    }

    /// Stops every player. Loop voices keep their assignment and are re-scheduled by the next ensureRunning().
    private func resetVoices() {
        for v in voices {
            v.player.stop()
            v.startedAt = -.infinity
            v.endsAt = -.infinity
        }
        for v in loopVoices {
            v.player.stop()
            if v.url != nil { v.needsRestart = true }
        }
    }

    private func applyMixerVolume() {
        guard !isShutDown else { return }
        engine.mainMixerNode.outputVolume = forceMute ? 0 : masterVolume
    }

    // MARK: Idle policy

    func armIdleTimer() {
        guard !offline, !isShutDown else { return }   // the offline test engine is suspended explicitly
        let idle = idleSuspendSeconds
        if idleTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: q)
            timer.setEventHandler { [weak self] in self?.idleTimerFired() }
            timer.schedule(deadline: .distantFuture)
            timer.resume()
            idleTimer = timer
        }
        // A loop voice in use keeps the engine running; releasing the last one re-arms this timer.
        guard engine.isRunning, idle < Self.neverSuspend, !locked({ loopBank.inUse }) else {
            idleTimer?.schedule(deadline: .distantFuture)   // also avoids DispatchTime overflow
            return
        }
        let delay = min(max(0, activityEnd + idle - now()), Self.neverSuspend)
        let leeway = DispatchTimeInterval.milliseconds(Int(min(1000, max(10, idle * 50))))   // 5 %, 10 ms...1 s
        idleTimer?.schedule(deadline: .now() + delay, leeway: leeway)
    }

    private func idleTimerFired() {
        guard !isShutDown, engine.isRunning else { return }
        if !suspendIfIdle() { armIdleTimer() }
    }

    @discardableResult
    private func suspendIfIdle() -> Bool {
        let idle = idleSuspendSeconds
        guard !isShutDown, engine.isRunning, idle < Self.neverSuspend, now() + 0.001 >= activityEnd + idle,
              !locked({ loopBank.inUse }) else { return false }
        engine.pause()                          // keeps the graph and the players' pre-roll; device IO stops
        pausedForIdle = true
        wantRunning = false
        stats.idlePauses += 1
        log.info("idle for \(idle) s: engine paused")
        return true
    }

    // MARK: Teardown

    private func teardown() {
        guard !isShutDown else { return }
        isShutDown = true
        idleTimer?.cancel()
        idleTimer = nil
        delayTimer?.cancel()
        delayTimer = nil
        loopTimer?.cancel()
        loopTimer = nil
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        engine.stop()
        for v in voices {
            v.player.stop()
            engine.detach(v.player)
            engine.detach(v.varispeed)
        }
        for v in loopVoices {
            v.player.stop()
            v.clear()
            engine.detach(v.player)
            engine.detach(v.varispeed)
        }
        cache.removeAll()
        lastUse.removeAll()
        locked { _cachedBytes = 0 }
        wantRunning = false
    }

    // MARK: - Helpers

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func nowLocked() -> Double { virtualClock ? _virtualNow : MonotonicClock.now() }
    func now() -> Double { virtualClock ? locked { _virtualNow } : MonotonicClock.now() }

    /// Output hardware format (manual rendering format for the offline engine); nil without an output device.
    private static func outputFormat(of engine: AVAudioEngine) -> AVAudioFormat? {
        let f = engine.isInManualRenderingMode ? engine.manualRenderingFormat : engine.outputNode.outputFormat(forBus: 0)
        return f.sampleRate > 0 && f.channelCount > 0 ? f : nil
    }

    static func cacheKey(_ url: URL) -> URL { url.isFileURL ? url.standardizedFileURL : url }

    static func sanitizedRate(_ r: Float) -> Float {
        guard r.isFinite, r > 0 else { return 1 }
        return min(max(r, rateRange.lowerBound), rateRange.upperBound)
    }

    static func sanitizedVolume(_ v: Float) -> Float { v.isNaN ? 0 : min(max(v, 0), 1) }

    static func muteRequested(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return false }
        return v != "0" && v.lowercased() != "false" && v.lowercased() != "no"
    }
}

// Thread-safe by construction: all mutable state is owned by the serial queue or guarded by the lock.
extension SoundEngine: @unchecked Sendable {}

// MARK: - Test hooks (internal; used by SlapAudioTests via @testable import)

extension SoundEngine {
    /// Offline engine for tests: manual rendering at `offlineSampleRate`, no idle timer (call suspendIfIdleNow()),
    /// SLAPPER_MUTE ignored (nothing reaches a device; `forceMute` simulates it). By default the clock is
    /// virtual: it advances only in render(frames:), which also starts delayed plays when they fall due.
    /// `realTimeClock` uses MonotonicClock and the production DeadlineTimer for delayed plays instead.
    convenience init(offlineSampleRate: Double, voices: Int = 8, loopVoices: Int = SoundEngine.loopVoiceCount,
                     maximumFrameCount: AVAudioFrameCount = 4096, forceMute: Bool = false,
                     realTimeClock: Bool = false) throws {
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: AudioDecoder.canonicalFormat(sampleRate: offlineSampleRate),
                                             maximumFrameCount: maximumFrameCount)
        self.init(engine: engine, voices: voices, loopVoices: loopVoices, offline: true,
                  virtualClock: !realTimeClock, mute: forceMute)
    }

    /// Offline engine: pause before renderOffline when a buffer was scheduled since the last one (see render).
    static let offlineScheduleSettleMicros: useconds_t = 2_000

    /// Offline engine only: renders `frames` frames and advances the virtual clock. A paused or never-started
    /// engine renders silence (time still passes); play() starts it. With the virtual clock, render slices end
    /// exactly on the due frame of pending delayed plays, which start there (sample-accurate to ½ frame), and on
    /// the loop ticks (every LoopBank.tickInterval while a loop ramps), which run there.
    func render(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        precondition(offline, "render(frames:) needs the offline test engine")
        return try q.sync {
            if isShutDown { throw SoundEngineError.shutDown }
            let fmt = engine.manualRenderingFormat
            let maxChunk = engine.manualRenderingMaximumFrameCount
            guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: max(frames, 1)),
                  let chunk = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxChunk) else {
                throw NSError(domain: "SlapAudio.render", code: -1)
            }
            let halfFrame = 0.5 / fmt.sampleRate
            while out.frameLength < frames {
                var n = min(maxChunk, frames - out.frameLength)
                if virtualClock {
                    startDueDelayed(tolerance: halfFrame)
                    tickLoopsIfDue(tolerance: halfFrame)
                    let (nextPlay, nextTick) = locked {
                        (delays.nextDue.map { ($0 - _virtualNow) * fmt.sampleRate },
                         loopBank.nextTickDue.map { ($0 - _virtualNow) * fmt.sampleRate })
                    }
                    for next in [nextPlay, nextTick].compactMap({ $0 }) {
                        n = min(n, AVAudioFrameCount(max(1, min(Double(n), next.rounded()))))
                    }
                }
                if engine.isRunning {
                    // AVAudioPlayerNode hands a newly scheduled buffer to the render side asynchronously: a
                    // renderOffline call right after scheduleBuffer sometimes misses it and the start slips by one
                    // slice (measured: about half the time for a delayed start inside render(); a 0.3 ms pause was
                    // always enough when idle). The real IO thread renders on its own cycle, so pause here.
                    if scheduledSinceRender {
                        usleep(Self.offlineScheduleSettleMicros)
                        scheduledSinceRender = false
                    }
                    let status = try engine.renderOffline(n, to: chunk)
                    guard status == .success else { throw NSError(domain: "SlapAudio.render", code: status.rawValue) }
                } else {
                    chunk.frameLength = n
                    for c in 0..<Int(fmt.channelCount) { chunk.floatChannelData![c].update(repeating: 0, count: Int(n)) }
                }
                AudioDecoder.append(chunk, to: out)
                let advance = Double(chunk.frameLength) / fmt.sampleRate
                locked { _virtualNow += advance }
            }
            if virtualClock { startDueDelayed(tolerance: halfFrame) }   // due at the end: starts with the next slice
            return out
        }
    }

    /// Offline engine only: switches the manual rendering format the way a device change would, then delivers
    /// AVAudioEngineConfigurationChange and waits for the rebuild.
    func simulateOutputChange(sampleRate: Double) throws {
        precondition(offline, "simulateOutputChange needs the offline test engine")
        try q.sync {
            let maxFrames = engine.manualRenderingMaximumFrameCount
            engine.stop()                       // a real change stops the engine before the notification
            engine.disableManualRenderingMode()
            try engine.enableManualRenderingMode(.offline, format: AudioDecoder.canonicalFormat(sampleRate: sampleRate),
                                                 maximumFrameCount: maxFrames)
        }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        q.sync {}
    }

    /// Runs the idle check now (what the idle timer does). Returns true if the engine was paused.
    func suspendIfIdleNow() -> Bool { q.sync { suspendIfIdle() } }

    /// Waits until all queued work (play, volume changes) has run.
    func flush() { q.sync {} }

    var clockNow: Double { now() }
    var statistics: Stats { q.sync { stats } }
    var isEngineRunning: Bool { q.sync { engine.isRunning } }
    var canonicalFormat: AVAudioFormat { q.sync { format } }
    var cachedCount: Int { q.sync { cache.count } }
    var mixerOutputVolume: Float { q.sync { engine.mainMixerNode.outputVolume } }
    var mixerNode: AVAudioMixerNode { engine.mainMixerNode }
    var activeVoiceCount: Int { q.sync { let t = now(); return voices.filter { $0.endsAt > t }.count } }
    var voiceNodes: [(player: AVAudioPlayerNode, varispeed: AVAudioUnitVarispeed)] { voices.map { ($0.player, $0.varispeed) } }
    var loopVoiceNodes: [(player: AVAudioPlayerNode, varispeed: AVAudioUnitVarispeed)] {
        loopVoices.map { ($0.player, $0.varispeed) }
    }
    /// Copy of the loop bank (slots, ducks, counters, next tick).
    var loopSnapshot: LoopBank { locked { loopBank } }
    /// Loop voices with a buffer scheduled (queue view).
    var scheduledLoopVoices: Int { q.sync { loopVoices.filter { $0.url != nil }.count } }
    func cachedBuffer(for url: URL) -> AVAudioPCMBuffer? { q.sync { cache[Self.cacheKey(url)] } }
    /// Pending delayed plays and the scheduling counters.
    var pendingDelayed: [DelayedPlay] { locked { delays.items } }
    var delayCounters: DelayQueue.Counters { locked { delays.counters } }
    /// Sum of the cached buffers' sizes, computed on the queue (cross-check for the cachedBytes mirror).
    var cachedBytesOnQueue: Int { q.sync { cache.values.reduce(0) { $0 + AudioDecoder.byteCount($1) } } }
}
