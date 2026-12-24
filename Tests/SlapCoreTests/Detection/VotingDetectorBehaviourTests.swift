// VotingImpactDetector semantics shared with ImpactDetector: event timing, peak hold, tiers, intensity, warm-up,
// gaps, restarts, timestamps, reset/flush, live config changes.
import Foundation
import Testing
@testable import SlapCore

private typealias DT = DetectionTraces

/// A quiet 800 Hz trace with one hit of the given thump amplitude at `t0` (s from the trace start).
private func oneHit(_ amplitude: Double, at t0: Double = 2, rate: Double = 800, seed: UInt64 = 7,
                    duration: Double = 3.5) -> (samples: [IMUSample], start: Double, hit: DT.Hit) {
    var g = DT.Generator(seed: seed, rate: rate)
    let hit = DT.Hit(t0: t0, thump: amplitude, thumpHz: 22, thumpDecay: 0.025, ring: amplitude * 0.5)
    let sig = DT.signal([hit])
    return (g.trace(duration: duration, extra: sig.extra, active: sig.active), g.start, hit)
}

@Suite("VotingImpactDetector — event semantics")
struct VotingDetectorSemanticsTests {
    @Test("an event carries the trigger time and is returned once the 50 ms peak hold has closed")
    func timingAndPeakHold() throws {
        let (samples, start, hit) = oneHit(0.6)
        let d = VotingImpactDetector(config: VotingConfig())
        var triggerSampleT: Double?
        var emitted: (event: ImpactEvent, at: Double)?
        var maxM = 0.0
        for s in samples {
            let pendingBefore = d.isImpactPending
            let e = d.process(s)
            if !pendingBefore && d.isImpactPending { triggerSampleT = s.t }
            if let t = triggerSampleT, s.t - t <= 0.05 + 1e-6 { maxM = max(maxM, d.lastLinearG) }
            if let e { emitted = (e, s.t) }
        }
        let (e, at) = try #require(emitted)
        #expect(e.time == triggerSampleT)
        #expect(e.time >= start + hit.t0 && e.time <= start + hit.t0 + 0.015)
        #expect(abs(at - e.time - 0.05) <= 0.00125 + 1e-6)
        #expect(e.peakG == maxM)
        #expect(e.peakG >= VotingConfig().minAmplitude)
        #expect(e.peakJerk > 0)
        #expect(d.flush() == nil)
    }

    @Test("tiers use the jerk engine's peak-g bands; .punch also needs all four families (detector.go major shock)")
    func tiers() throws {
        let d = VotingImpactDetector(config: VotingConfig())
        #expect(d.tapMax == 0.5 && d.slapMax == 1.5)
        for (amp, tier) in [(0.25, ImpactTier.tap), (1.0, .slap), (3.0, .punch)] {
            let (samples, _, _) = oneHit(amp)
            let events = DT.run(d, samples)
            let e = try #require(events.first)
            #expect(events.count == 1)
            #expect(e.tier == tier, "thump \(amp) g → peak \(e.peakG) g")
            if tier == .punch { #expect(d.lastEventVotes == [true, true, true, true]) }
        }
        // Without the kurtosis family at most three families vote: a 3 g hit is reported as .slap.
        var c = VotingConfig()
        c.kurtosisThreshold = .infinity
        let (samples, _, _) = oneHit(3.0)
        let strong = VotingImpactDetector(config: c)
        let e = try #require(DT.run(strong, samples).first)
        #expect(e.peakG >= 1.5)
        #expect(e.tier == .slap)
        #expect(strong.lastEventVotes[2] == false)
    }

    @Test("intensity = (peak − minAmplitude)/(intensityCeiling − minAmplitude), clamped; grows with force")
    func intensity() throws {
        var last = -1.0
        for amp in [0.12, 0.2, 0.35, 0.6, 1.0, 1.6, 3] {
            let (samples, _, _) = oneHit(amp)
            let c = VotingConfig()
            let e = try #require(DT.vote(samples, slider: 0.25).first)
            let thr = SensitivityScale.votingConfig(slider: 0.25).minAmplitude
            let expected = min(max((e.peakG - thr) / (c.intensityCeiling - thr), 0), 1)
            #expect(abs(e.intensity - expected) < 1e-12)
            #expect(e.intensity >= last)
            last = e.intensity
        }
        #expect(last == 1)
    }

    @Test("toward 全力一擊 the ceiling follows the threshold: intensity still grows with force (no constant full volume)")
    func intensityAtTheInsensitiveEnd() throws {
        // The default position keeps the fixed 0.8 g ceiling.
        let def = SensitivityScale.votingConfig(slider: 0.25)
        #expect(VotingImpactDetector.intensityCeiling(def.intensityCeiling, minAmplitude: def.minAmplitude) == def.intensityCeiling)
        for slider in [0.8, 0.9, 0.95, 1.0] {
            let c = SensitivityScale.votingConfig(slider: slider)
            let ceiling = VotingImpactDetector.intensityCeiling(c.intensityCeiling, minAmplitude: c.minAmplitude)
            #expect(ceiling >= 3 * c.minAmplitude - 1e-12 && ceiling - c.minAmplitude > 0.5, "slider \(slider)")
        }
        // Real detector at slider 1 (threshold 1 g): a hit just above it is far from full intensity, harder hits
        // score higher, and only a very hard one reaches 1.
        var values: [Double] = []
        for amp in [1.6, 2.4, 3.5, 6] {
            let (samples, _, _) = oneHit(amp)
            let e = try #require(DT.vote(samples, slider: 1).first, "amp \(amp)")
            let thr = SensitivityScale.votingConfig(slider: 1).minAmplitude
            let expected = min(max((e.peakG - thr) / (3 * thr - thr), 0), 1)
            #expect(abs(e.intensity - expected) < 1e-12)
            values.append(e.intensity)
        }
        print("vote slider 1 intensities: \(values.map { String(format: "%.2f", $0) })")
        #expect(values[0] < 0.6)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 } && values.first! < values.last!)
    }

    @Test("one hit gives one event (ringing does not re-trigger); refractory spans peakHold + refractory")
    func singleEventPerHit() {
        let (samples, _, _) = oneHit(2.0, duration: 4)
        #expect(DT.vote(samples).count == 1)
        // A second hit 100 ms after the first falls inside peakHold + refractory (190 ms) and has decayed by
        // the time it ends: swallowed. A third hit 400 ms after the first is a new event.
        var g = DT.Generator(seed: 3, rate: 800)
        let a = DT.Hit(t0: 2, thump: 0.5, thumpHz: 22, ring: 0.2)
        let b = DT.Hit(t0: 2.10, thump: 0.5, thumpHz: 22, ring: 0.2)
        let c = DT.Hit(t0: 2.4, thump: 0.5, thumpHz: 22, ring: 0.2)
        let sig = DT.signal([a, b, c])
        let near = DT.vote(g.trace(duration: 3.5, extra: sig.extra, active: sig.active))
        #expect(near.map { ($0.time - g.start).rounded(toPlaces: 1) } == [2.0, 2.4])
    }

    @Test("usable through the ImpactDetecting seam")
    func protocolSeam() {
        let (samples, _, _) = oneHit(0.6)
        let engines: [any ImpactDetecting] = [VotingImpactDetector(config: VotingConfig()), ImpactDetector(config: .preset(.high))]
        for d in engines {
            #expect(d.isWarmingUp)
            let events = DT.run(d, samples)
            #expect(events.count == 1)
            #expect(!d.isWarmingUp)
            #expect(d.lastLinearG < 0.01)
        }
    }
}

@Suite("VotingImpactDetector — warm-up, gaps, timestamps, reset")
struct VotingDetectorStreamTests {
    @Test("no trigger during the 0.5 s warm-up; votes are all false until it ends")
    func warmup() {
        let d = VotingImpactDetector(config: VotingConfig())
        #expect(d.isWarmingUp)
        #expect(d.lastVotes == [false, false, false, false])
        var g = DT.Generator(seed: 5, rate: 800)
        let early = DT.Hit(t0: 0.25, thump: 1.0, thumpHz: 22, ring: 0.5)
        let late = DT.Hit(t0: 1.0, thump: 1.0, thumpHz: 22, ring: 0.5)
        let sig = DT.signal([early, late])
        let samples = g.trace(duration: 2, extra: sig.extra, active: sig.active)
        var events: [ImpactEvent] = []
        for s in samples {
            if let e = d.process(s) { events.append(e) }
            if s.t - samples[0].t < 0.5 - 0.002 {
                #expect(d.isWarmingUp)
                #expect(d.lastVotes == [false, false, false, false])
            }
        }
        #expect(!d.isWarmingUp)
        #expect(events.count == 1)
        #expect(abs(events[0].time - (g.start + 1.0)) < 0.015)
    }

    @Test("a 0.3 s gap with the Mac re-oriented across it: filter re-anchored, no trigger, no restart")
    func gapWithOrientationChange() {
        var g = DT.Generator(seed: 6, rate: 800)
        let before = g.trace(duration: 2)
        var after = g.trace(duration: 3, gravity: DT.tilted { _ in 30 })
        let shift = before.last!.t + 0.3 - after[0].t
        after = after.map { IMUSample(t: $0.t + shift, x: $0.x, y: $0.y, z: $0.z) }
        let d = VotingImpactDetector(config: SensitivityScale.votingConfig(slider: 0))
        let events = DT.run(d, before + after)
        #expect(events.isEmpty)
        #expect(!d.isWarmingUp)
        #expect(d.lastLinearG < 0.01)
    }

    @Test("a stall longer than restartGap restarts warm-up and reports the hit that was pending before it")
    func restartGapFlushesPending() {
        let (samples, start, hit) = oneHit(0.6, duration: 3)
        // Cut the trace 20 ms after the hit (inside the 50 ms peak hold), then resume 2 s later.
        let cut = samples.firstIndex { $0.t > start + hit.t0 + 0.02 }!
        let head = Array(samples[..<cut])
        var g = DT.Generator(seed: 8, rate: 800)
        g.start = head.last!.t + 2
        let tail = g.trace(duration: 1)
        let d = VotingImpactDetector(config: VotingConfig())
        var events: [(ImpactEvent, Int)] = []
        for (i, s) in (head + tail).enumerated() { if let e = d.process(s) { events.append((e, i)) } }
        #expect(events.count == 1)
        #expect(events.first?.1 == head.count)          // returned by the first sample after the stall
        #expect(abs((events.first?.0.time ?? 0) - (start + hit.t0)) < 0.015)
        #expect(d.lastEventVotes.filter { $0 }.count >= 2)   // still readable after the restart's reset
        // Restarted: warm-up again right after the stall.
        let d2 = VotingImpactDetector(config: VotingConfig())
        for s in head { _ = d2.process(s) }
        _ = d2.process(tail[0])
        #expect(d2.isWarmingUp)
    }

    @Test("a backwards clock jump larger than restartGap restarts instead of stalling the detector")
    func backwardJump() {
        var g = DT.Generator(seed: 9, rate: 800)
        let first = g.trace(duration: 2)
        g.start = first[0].t - 100
        let hit = DT.Hit(t0: 1.5, thump: 0.6, thumpHz: 22, ring: 0.3)
        let sig = DT.signal([hit])
        let second = g.trace(duration: 2.5, extra: sig.extra, active: sig.active)
        let d = VotingImpactDetector(config: VotingConfig())
        for s in first { _ = d.process(s) }
        _ = d.process(second[0])
        #expect(d.isWarmingUp)
        let events = second.dropFirst().compactMap { d.process($0) }
        #expect(events.count == 1)
    }

    @Test("duplicate and swapped timestamps (batched delivery) neither crash, add triggers nor lose slaps")
    func nonMonotonicTimestamps() {
        let thr = SensitivityScale.votingConfig(slider: 0.25).minAmplitude
        var g = DT.Generator(seed: 10, rate: 800)
        let hits = g.slaps(count: 15, first: 2, spacing: 1.2...1.6, amplitude: (3 * thr)...(15 * thr))
        let sig = DT.signal(hits)
        var samples = g.trace(duration: 26, extra: sig.extra, active: sig.active)
        for i in stride(from: 7, to: samples.count, by: 7) { samples[i].t = samples[i - 1].t }       // duplicates
        for i in stride(from: 50, to: samples.count - 1, by: 97) { samples.swapAt(i, i + 1) }      // out of order
        let d = VotingImpactDetector(config: SensitivityScale.votingConfig(slider: 0.25))
        let events = DT.run(d, samples)
        let score = DT.score(events, hits: hits, start: g.start)
        #expect(score.found >= 15)
        #expect(score.extra == 0)
        #expect(zip(events, events.dropFirst()).allSatisfy { $0.time < $1.time })
    }

    @Test("non-finite samples are ignored")
    func nonFinite() {
        let (samples, _, _) = oneHit(0.6)
        var dirty: [IMUSample] = []
        for (i, s) in samples.enumerated() {
            dirty.append(s)
            if i % 50 == 0 {
                dirty.append(IMUSample(t: s.t, x: .nan, y: 0, z: -1))
                dirty.append(IMUSample(t: .infinity, x: 0, y: 0, z: -1))
            }
        }
        #expect(DT.vote(dirty) == DT.vote(samples))
    }

    @Test("reset forgets a pending event and restarts warm-up; flush closes a pending window once")
    func resetAndFlush() throws {
        let (samples, start, hit) = oneHit(0.6)
        let cut = samples.firstIndex { $0.t > start + hit.t0 + 0.02 }!
        let d = VotingImpactDetector(config: VotingConfig())
        for s in samples[..<cut] { #expect(d.process(s) == nil) }
        #expect(d.isImpactPending)
        d.reset()
        #expect(!d.isImpactPending)
        #expect(d.flush() == nil)
        #expect(d.isWarmingUp)
        #expect(d.lastLinearG == 0)
        #expect(d.lastVotes == [false, false, false, false])
        #expect(d.estimatedRateHz == 0)

        let d2 = VotingImpactDetector(config: VotingConfig())
        for s in samples[..<cut] { _ = d2.process(s) }
        let e = try #require(d2.flush())
        #expect(abs(e.time - (start + hit.t0)) < 0.015)
        #expect(d2.flush() == nil)
        // After reset the same detector works again from scratch.
        d2.reset()
        #expect(DT.run(d2, samples).count == 1)
    }

    @Test("lastVotes has one flag per family; a hard slap gets all four, rest noise mostly none")
    func lastVotes() {
        let (samples, start, hit) = oneHit(1.0)
        let d = VotingImpactDetector(config: VotingConfig())
        var seenAll = false
        var restVotes = 0, restSamples = 0
        for s in samples {
            _ = d.process(s)
            #expect(d.lastVotes.count == VotingImpactDetector.familyNames.count)
            if d.lastVotes.allSatisfy({ $0 }) { seenAll = true }
            if s.t - start > 0.6 && s.t < start + hit.t0 - 0.1 {
                restSamples += 1
                restVotes += d.lastVotes.filter { $0 }.count
            }
        }
        #expect(seenAll)
        #expect(Double(restVotes) / Double(restSamples) < 0.2)
        #expect(VotingImpactDetector.familyNames == ["STA/LTA", "CUSUM", "kurtosis", "peak/MAD"])
    }
}

@Suite("VotingImpactDetector — configuration")
struct VotingDetectorConfigTests {
    @Test("config changes apply live: raising minAmplitude mid-stream silences small hits without a restart")
    func liveThreshold() {
        var g = DT.Generator(seed: 12, rate: 800)
        let hits = (0..<6).map { DT.Hit(t0: 1 + Double($0), thump: 0.3, thumpHz: 22, ring: 0.1) }
        let sig = DT.signal(hits)
        let samples = g.trace(duration: 7.5, extra: sig.extra, active: sig.active)
        let d = VotingImpactDetector(config: VotingConfig())
        var events: [ImpactEvent] = []
        for s in samples {
            if s.t - g.start > 3.5 && d.config.minAmplitude < 1 { d.config.minAmplitude = 1.0 }
            if let e = d.process(s) { events.append(e) }
        }
        #expect(events.count == 3)
        #expect(!d.isWarmingUp)
    }

    @Test("votesNeeded: 5 never triggers (only 4 families), 0 is amplitude alone (rest still silent)")
    func votesNeeded() {
        let (samples, _, _) = oneHit(0.6)
        #expect(DT.vote(samples) { $0.votesNeeded = 5 }.isEmpty)
        #expect(DT.vote(samples) { $0.votesNeeded = 4 }.count == 1)
        #expect(DT.vote(samples) { $0.votesNeeded = 0 }.count == 1)
        var g = DT.Generator(seed: 13, rate: 800)
        #expect(DT.vote(g.trace(duration: 30), slider: 0) { $0.votesNeeded = 0 }.isEmpty)
    }

    @Test("fewer STA/LTA scales, or changing them mid-stream, is handled")
    func scaleCount() {
        let (samples, _, _) = oneHit(0.6)
        #expect(DT.vote(samples) { $0.staSeconds = [0.03] }.count == 1)
        #expect(DT.vote(samples) { $0.staSeconds = []; $0.ltaSeconds = [] }.count == 1)
        let d = VotingImpactDetector(config: VotingConfig())
        var events = 0
        for (i, s) in samples.enumerated() {
            if i == 300 { d.config.staSeconds = [0.03] }
            if i == 900 { d.config.staSeconds = [0.03, 0.15, 0.5, 1.0]; d.config.ltaSeconds = [1, 5, 20, 40]
                          d.config.staLtaOn = [3, 2.5, 2, 2]; d.config.staLtaOff = [1.5, 1.3, 1.2, 1.2] }
            if d.process(s) != nil { events += 1 }
        }
        #expect(events == 1)
    }

    @Test("invalid parameters fall back to the defaults instead of breaking detection")
    func invalidParameters() {
        let (samples, _, _) = oneHit(0.6)
        let reference = DT.vote(samples)
        #expect(reference.count == 1)
        let broken = DT.vote(samples) { c in
            c.minAmplitude = .nan
            c.hpfAlpha100Hz = .infinity
            c.kurtosisWindowSeconds = -1
            c.peakHold = .nan
            c.refractory = -5
            c.cusumH = .nan
            c.staSeconds = [0.03, -1, .nan]
        }
        #expect(broken.count == 1)
        #expect(abs((broken.first?.time ?? 0) - reference[0].time) < 0.005)
        let p = VoteParameters({ var c = VotingConfig(); c.minAmplitude = -1; c.intensityCeiling = .nan; return c }())
        #expect(p.minAmplitude == VotingConfig().minAmplitude)
        #expect(p.intensityCeiling == VotingConfig().intensityCeiling)
        #expect(VoteParameters(VotingConfig()).scales.count == 3)
    }
}

private extension Double {
    func rounded(toPlaces n: Int) -> Double {
        let f = pow(10, Double(n))
        return (self * f).rounded() / f
    }
}
