// AnnouncerQueueTests.swift — one announcer line at a time: waiting, latest-wins superseding, and the real
// combo pack (Resources/Packs/combo, read-only) driven the way SlapPipeline drives it.
import AVFAudio
import Foundation
import Testing
@testable import SlapCore

private let packsRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Packs", isDirectory: true)

private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

@Suite("AnnouncerQueue")
struct AnnouncerQueueTests {
    @Test("a line waits for the one in progress; a waiting line is superseded by a newer one")
    func waitAndSupersede() {
        var q = AnnouncerQueue(gap: 0.05)
        let a = q.schedule(requestedDelay: 0.2, duration: 1.5, now: 0)          // plays 0.2 … 1.7
        #expect(a == AnnouncerQueue.Decision(delay: 0.2, cancelsPending: false))
        #expect(q.pending == AnnouncerQueue.Line(start: 0.2, end: 1.7))
        let b = q.schedule(requestedDelay: 0.2, duration: 2.0, now: 1.0)        // a has started: b waits
        #expect(near(b.delay, 0.75) && !b.cancelsPending)
        #expect(q.current == AnnouncerQueue.Line(start: 0.2, end: 1.7))
        let c = q.schedule(requestedDelay: 0.2, duration: 1.0, now: 1.4)        // b still waiting: superseded
        #expect(near(c.delay, 0.35) && c.cancelsPending)
        #expect(q.pending == AnnouncerQueue.Line(start: 1.75, end: 2.75))
        let ko = q.schedule(requestedDelay: 0, duration: 0.8, now: 3.0)         // nothing in the way: at once
        #expect(ko == AnnouncerQueue.Decision(delay: 0, cancelsPending: false))
        #expect(q.current == AnnouncerQueue.Line(start: 3.0, end: 3.8) && q.pending == nil)
    }

    @Test("a waiting line about to start counts as started (never cancelled late); reset forgets everything")
    func startMarginAndReset() {
        var q = AnnouncerQueue(gap: 0.05, startMargin: 0.02)
        _ = q.schedule(requestedDelay: 0.2, duration: 1.0, now: 0)
        let next = q.schedule(requestedDelay: 0.2, duration: 1.0, now: 0.19)   // 10 ms before the first starts
        #expect(!next.cancelsPending && near(next.delay, 1.06))
        q.reset()
        #expect(q.current == nil && q.pending == nil)
        let fresh = q.schedule(requestedDelay: 0.2, duration: 1, now: 0.5)
        #expect(near(fresh.delay, 0.2) && !fresh.cancelsPending)
        // Garbage inputs count as 0.
        var g = AnnouncerQueue()
        #expect(g.schedule(requestedDelay: .nan, duration: -.infinity, now: 1) == AnnouncerQueue.Decision(delay: 0, cancelsPending: false))
    }

    /// Hits every `spacing` seconds through SlapPlanner (combo pack), lines through the queue as the pipeline
    /// does (cancel the waiting one when told), K.O. from tick after the chain. Returns the lines that play.
    private func run(spacing: Double, hits: Int, seed: UInt64, pack: SoundPack,
                     seconds: [URL: Double]) -> [(key: String, start: Double, end: Double)] {
        var planner = SlapPlanner(pack: pack, options: SlapPlannerOptions(playMode: .combo, masterVolume: 0.8, cooldown: 0.1),
                                  seed: seed)
        var queue = AnnouncerQueue()
        var played: [(key: String, start: Double, end: Double)] = []
        func perform(_ plan: SlapPlan, now: Double) {
            for s in plan.sounds where s.channel == .announcer {
                let duration = (seconds[s.request.url] ?? 2) / Double(s.request.rate)
                let d = queue.schedule(requestedDelay: s.delay, duration: duration, now: now)
                if d.cancelsPending, let last = played.last, last.start > now { played.removeLast() }
                played.append((s.key, now + d.delay, now + d.delay + duration))
            }
        }
        var t = 0.0
        for i in 0..<hits {
            t = Double(i) * spacing
            perform(planner.plan(for: ImpactEvent(time: t, peakG: 0.8, peakJerk: 50, tier: .slap, intensity: 0.5)), now: t)
        }
        var now = t
        while now < t + 3 {
            now += 0.02
            if let plan = planner.tick(now: now) { perform(plan, now: now) }
        }
        return played
    }

    @Test("real combo pack: never two announcer lines at once (1 s and 0.5 s between hits, 40 seeds); K.O. kept")
    func realComboPackNoOverlap() throws {
        let lib = PackLibrary(roots: [PackRoot(url: packsRoot, source: .builtIn)])
        let pack = try lib.pack(id: "combo")
        var seconds: [URL: Double] = [:]
        for url in pack.allURLs {
            let f = try AVAudioFile(forReading: url)
            seconds[url] = Double(f.length) / f.processingFormat.sampleRate
        }
        for spacing in [1.0, 0.5] {
            var worst = 0
            var tiersHeard: Set<String> = []
            for seed in UInt64(1)...40 {
                let lines = run(spacing: spacing, hits: 10, seed: seed, pack: pack, seconds: seconds)
                for line in lines {
                    let overlapping = lines.filter { $0.start <= line.start && line.start < $0.end }.count
                    worst = max(worst, overlapping)
                }
                #expect(lines.last?.key == EventKey.comboKO, "spacing \(spacing) seed \(seed): the K.O. is kept")
                #expect(zip(lines, lines.dropFirst()).allSatisfy { $0.end <= $1.start }, "in order, no overlap")
                tiersHeard.formUnion(lines.map(\.key))
            }
            print(String(format: "ANNOUNCER spacing=%.1fs: max simultaneous lines over 40 seeds = %d; keys heard %@",
                         spacing, worst, tiersHeard.sorted().joined(separator: ",")))
            #expect(worst == 1)
            #expect(tiersHeard.contains(EventKey.comboTier(1)) && tiersHeard.contains(EventKey.comboTier(8)))
        }
    }
}
