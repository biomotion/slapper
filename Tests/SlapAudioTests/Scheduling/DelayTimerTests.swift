// DelayTimerTests.swift — DelayQueue (pure), DeadlineTimer (a real DispatchSourceTimer, no audio), and the
// production timer path of SoundEngine on an offline engine with the real clock (manual rendering: no device).
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let x = URL(fileURLWithPath: "/tmp/x.wav")

@Suite struct DelayQueueTests {
    @Test func itemsStayInDueOrderAndTiesKeepSchedulingOrder() {
        var q = DelayQueue()
        let a = q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 3)
        let b = q.add(url: x, volume: 1, rate: 1, channel: .event, due: 1)
        let c = q.add(url: x, volume: 1, rate: 1, channel: .slap, due: 3)
        let d = q.add(url: x, volume: 1, rate: 1, channel: .alarm, due: 2)
        #expect(q.items.map(\.id) == [b, d, a, c])
        #expect(q.nextDue == 1 && q.count == 4 && !q.isEmpty)
        #expect(Set([a, b, c, d]).count == 4)
    }

    @Test func popDueHonoursTheTolerance() {
        var q = DelayQueue()
        q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 1.0)
        q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 1.0005)
        q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 1.01)
        let early = q.popDue(now: 0.99, tolerance: 0.001)
        let first = q.popDue(now: 1.0, tolerance: 0.001)
        let none = q.popDue(now: 1.0, tolerance: -5)                       // negative tolerance counts as 0
        let last = q.popDue(now: 2, tolerance: 0)
        #expect(early.isEmpty)
        #expect(first.map(\.due) == [1.0, 1.0005])
        #expect(none.isEmpty)
        #expect(last.map(\.due) == [1.01])
        #expect(q.isEmpty && q.nextDue == nil)
        #expect(q.counters == .init(scheduled: 3, fired: 3, cancelled: 0, dropped: 0))
    }

    @Test func cancelByChannelAndAll() {
        var q = DelayQueue()
        q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 1)
        q.add(url: x, volume: 1, rate: 1, channel: .event, due: 2)
        q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 3)
        let loops = q.cancel(channel: .loop)
        let announcers = q.cancel(channel: .announcer)
        #expect(loops == 0 && announcers == 2)
        #expect(q.items.map(\.channel) == [.event])
        let rest = q.cancel(channel: nil)
        let again = q.cancel(channel: nil)
        #expect(rest == 1 && again == 0)
        #expect(q.counters.cancelled == 3)
    }

    @Test func announcedBusyFollowsThePendingItems() {
        var q = DelayQueue()
        #expect(q.announcedBusy == -.infinity)
        let a = q.add(url: x, volume: 1, rate: 1, channel: .announcer, due: 1, busyEnd: 5)
        let b = q.add(url: x, volume: 1, rate: 1, channel: .event, due: 2)
        #expect(q.announcedBusy == 5)
        let announced = q.announce(b, busyEnd: 7)
        #expect(announced && q.announcedBusy == 7)
        let dropped = q.drop(b)
        let droppedAgain = q.drop(b), announcedAgain = q.announce(b, busyEnd: 9)
        #expect(dropped && !droppedAgain && !announcedAgain)               // no longer pending
        #expect(q.announcedBusy == 5)
        _ = q.popDue(now: 1, tolerance: 0)
        #expect(q.announcedBusy == -.infinity)
        #expect(!q.contains(a))
        #expect(q.counters == .init(scheduled: 2, fired: 1, cancelled: 0, dropped: 1))
    }
}

/// Fire times of a DeadlineTimer (MonotonicClock seconds).
final class FireLog: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [Double] = []
    func record() { lock.lock(); times.append(MonotonicClock.now()); lock.unlock() }
    var all: [Double] { lock.lock(); defer { lock.unlock() }; return times }
}

@Suite struct DeadlineTimerTests {
    let queue = DispatchQueue(label: "test.deadline-timer", qos: .userInteractive)

    func makeTimer(_ log: FireLog) -> DeadlineTimer {
        queue.sync { DeadlineTimer(queue: queue) { log.record() } }
    }

    @Test(.timeLimit(.minutes(1)))
    func firesOnceAtTheDeadlineNeverEarly() {
        let log = FireLog()
        let timer = makeTimer(log)
        var lateness: [Double] = []
        for _ in 0..<5 {
            let before = log.all.count
            let deadline = MonotonicClock.now() + 0.2
            queue.sync { timer.arm(at: deadline) }
            #expect(waitFor(2) { log.all.count > before })
            if let t = log.all.last { lateness.append(t - deadline) }
        }
        usleep(100_000)
        #expect(log.all.count == 5)                                         // one-shot: no repeats
        let sorted = lateness.sorted()
        print(String(format: "DeadlineTimer lateness over 5 × 200 ms: min %.3f median %.3f max %.3f ms",
                     sorted.first! * 1000, sorted[2] * 1000, sorted.last! * 1000))
        #expect(sorted.first! >= -0.0001, "fired early")
        #expect(sorted[2] <= 0.005, "median lateness \(sorted[2] * 1000) ms")
        #expect(sorted.last! <= 0.025, "max lateness \(sorted.last! * 1000) ms")
        queue.sync { timer.cancel() }
    }

    @Test(.timeLimit(.minutes(1)))
    func rearmingReplacesTheDeadline() {
        let log = FireLog()
        let timer = makeTimer(log)
        let t0 = MonotonicClock.now()
        queue.sync { timer.arm(at: t0 + 0.5) }
        queue.sync { timer.arm(at: t0 + 0.1) }
        #expect(waitFor(2) { !log.all.isEmpty })
        usleep(600_000)                                                     // past the replaced 0.5 s deadline
        #expect(log.all.count == 1)
        #expect(abs(log.all[0] - (t0 + 0.1)) < 0.03)
        queue.sync { timer.cancel() }
    }

    @Test(.timeLimit(.minutes(1)))
    func disarmCancelAndPastDeadlines() {
        let log = FireLog()
        let timer = makeTimer(log)
        queue.sync { timer.arm(at: MonotonicClock.now() + 0.1); timer.disarm() }
        usleep(250_000)
        #expect(log.all.isEmpty)
        queue.sync { timer.arm(at: MonotonicClock.now() - 10) }              // past: fires right away
        #expect(waitFor(1) { log.all.count == 1 })
        queue.sync { timer.arm(at: MonotonicClock.now() + 1e12) }            // clamped, no DispatchTime overflow
        queue.sync { timer.cancel(); timer.cancel() }                        // idempotent
        queue.sync { timer.arm(at: MonotonicClock.now()) }                   // ignored after cancel
        usleep(100_000)
        #expect(log.all.count == 1)
    }
}

/// SoundEngine's timer path: offline manual rendering (no device) with the real clock, so play(after:) is
/// started by the DeadlineTimer exactly as in the app.
@Suite struct RealClockDelayTests {
    let dir: FixtureDir
    let click: URL

    init() throws {
        dir = try FixtureDir()
        click = try dir.sine("click.wav", sampleRate: 48_000, seconds: 0.05, freqs: [1000, 1000], amps: [0.5, 0.5],
                             onsetClick: true)
    }

    func makeEngine() throws -> SoundEngine {
        let engine = try SoundEngine(offlineSampleRate: 48_000, realTimeClock: true)
        try engine.preload([click])
        return engine
    }

    @Test(.timeLimit(.minutes(1)))
    func timerStartsTheDelayedPlayOnTime() throws {
        let engine = try makeEngine()
        let t0 = MonotonicClock.now()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.2, channel: .announcer)
        let busy = engine.busyUntil
        #expect(busy >= t0 + 0.2 + 0.05 + SoundEngine.playbackTail - 1e-6)   // announced at the call
        #expect(waitFor(2) { engine.statistics.delayedPlays == 1 })
        let elapsed = MonotonicClock.now() - t0
        let stats = engine.statistics
        let lateness = try #require(stats.lastDelayLateness)
        print(String(format: "real clock: delayed play started %.3f ms after its due time", lateness * 1000))
        #expect(lateness >= -SoundEngine.timerTolerance)
        #expect(lateness <= 0.025, "started \(lateness * 1000) ms late")
        #expect(elapsed >= 0.2 - SoundEngine.timerTolerance)
        #expect(stats.plays == 1)
        #expect(Measure.peak(try engine.render(frames: 4_800)) > 0.49)       // the play really reached a voice
        #expect(engine.busyUntil >= busy)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelBeforeTheDeadlineStopsTheTimer() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.15, channel: .announcer)
        engine.cancelDelayed(channel: .announcer)
        usleep(350_000)
        #expect(engine.statistics.plays == 0)
        #expect(engine.delayCounters == .init(scheduled: 1, fired: 0, cancelled: 1, dropped: 0))
        #expect(!engine.isEngineRunning)
    }

    @Test(.timeLimit(.minutes(1)))
    func timerRearmsForEachPendingPlay() throws {
        let engine = try makeEngine()
        let t0 = MonotonicClock.now()
        engine.play(SoundRequest(url: click, volume: 0.1), after: 0.30, channel: .event)
        engine.play(SoundRequest(url: click, volume: 0.1), after: 0.10, channel: .announcer)
        engine.play(SoundRequest(url: click, volume: 0.1), after: 0.20, channel: .announcer)
        engine.play(SoundRequest(url: click, volume: 0.1), after: 0.25, channel: .loop)
        engine.cancelDelayed(channel: .loop)
        #expect(waitFor(0.19) { engine.statistics.delayedPlays == 1 })
        #expect(engine.statistics.delayedPlays == 1)                         // only the 0.1 s one so far
        #expect(waitFor(2) { engine.statistics.delayedPlays == 3 })
        let stats = engine.statistics
        #expect(MonotonicClock.now() - t0 >= 0.3 - SoundEngine.timerTolerance)
        let worst = try #require(stats.maxDelayLateness)
        print(String(format: "real clock: worst start lateness over 3 delayed plays %.3f ms", worst * 1000))
        #expect(worst <= 0.025)
        #expect(engine.delayCounters == .init(scheduled: 4, fired: 3, cancelled: 1, dropped: 0))
        usleep(100_000)
        #expect(engine.statistics.delayedPlays == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownWithAnArmedTimerIsSafe() throws {
        let engine = try makeEngine()
        engine.play(SoundRequest(url: click, volume: 1), after: 0.1, channel: .announcer)
        engine.flush()
        engine.shutdown()
        usleep(200_000)
        #expect(engine.statistics.plays == 0)
        #expect(engine.pendingDelayed.isEmpty)
    }
}
