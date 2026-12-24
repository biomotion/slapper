// LoopBankTests.swift — the loop voices' policy (pure value types, no audio): one-pole ramps, slot assignment
// (start, retarget, revive, crossfade, take-over, refusal), release timing, ≤ 100 Hz ticks, ducking, audibility.
import Foundation
import Testing
@testable import SlapAudio

private let a = URL(fileURLWithPath: "/tmp/loop-a.caf")
private let b = URL(fileURLWithPath: "/tmp/loop-b.caf")
private let tick = LoopBank.tickInterval

@Suite struct OnePoleTests {
    @Test func reaches99PercentAfterTheRamp() {
        var p = OnePole(0, epsilon: 1e-4)
        p.ramp(to: 1, over: 0.1)
        var values: [Float] = []
        for _ in 0..<10 {
            p.advance(0.01)
            values.append(p.value)
        }
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })     // monotone
        #expect(abs(values[4] - 0.9) < 1e-4, "half the ramp: 1 − 100^(−½) = 0.9, got \(values[4])")
        #expect(abs(values[9] - 0.99) < 1e-4, "after the ramp: 99 %, got \(values[9])")
        #expect(!p.isSettled)
        p.advance(0.15)                                   // 99.999 %: within epsilon → snapped
        #expect(p.value == 1 && p.isSettled)
    }

    @Test func stepSizeDoesNotChangeTheCurve() {
        var coarse = OnePole(1, epsilon: 1e-6), fine = OnePole(1, epsilon: 1e-6)
        coarse.ramp(to: 0.2, over: 0.2)
        fine.ramp(to: 0.2, over: 0.2)
        coarse.advance(0.05)
        for _ in 0..<50 { fine.advance(0.001) }
        #expect(abs(coarse.value - fine.value) < 1e-5)
        #expect(abs(coarse.value - (0.2 + 0.8 * Float(exp(-0.05 * log(100.0) / 0.2)))) < 1e-5)
    }

    @Test func zeroRampJumpsAndOddSteps() {
        var p = OnePole(0.3, epsilon: 1e-4)
        p.ramp(to: 0.8, over: 0)
        #expect(p.value == 0.8 && p.isSettled)
        p.ramp(to: 0.1, over: 0.05)
        p.advance(0)
        p.advance(-1)
        #expect(p.value == 0.8)                           // no time passed
        p.advance(.infinity)
        #expect(p.value == 0.1)
        p.ramp(to: 0.10001, over: 1)                      // within epsilon: snaps at once
        #expect(p.isSettled)
        p.jump(to: 0.5)
        #expect(p.value == 0.5 && p.target == 0.5 && p.tau == 0)
    }

    @Test func rampsAreSanitized() {
        #expect(LoopBank.sanitizedRamp(.nan) == 0)
        #expect(LoopBank.sanitizedRamp(-1) == 0)
        #expect(LoopBank.sanitizedRamp(0) == 0)
        #expect(LoopBank.sanitizedRamp(0.05) == 0.05)
        #expect(LoopBank.sanitizedRamp(20) == LoopBank.maxRamp)
        #expect(LoopBank.sanitizedRamp(.infinity) == LoopBank.maxRamp)
    }
}

@Suite struct LoopBankTests {
    /// Runs advance() every tick from `from` for `seconds`, collecting the commands.
    @discardableResult
    func run(_ bank: inout LoopBank, from: Double, seconds: Double, master: Float = 1) -> [(t: Double, c: LoopCommand)] {
        var out: [(Double, LoopCommand)] = []
        var t = from
        while t <= from + seconds + 1e-9 {
            for c in bank.advance(now: t, master: master) { out.append((t, c)) }
            t += tick
        }
        return out
    }

    @Test func startRetargetStopReviveAndCrossfade() {
        var bank = LoopBank(slots: 3)
        let r1 = bank.start("creak", url: a, gain: 0.8, rate: 0.9, fadeIn: 0.05, now: 1)
        #expect(r1 == .started(slot: 0))
        #expect(bank.isActive("creak") && bank.hasPendingStarts && bank.inUse)
        let r2 = bank.start("creak", url: a, gain: 0.5, rate: 1.1, fadeIn: 0.05, now: 1)
        #expect(r2 == .retargeted(slot: 0))
        let starts = bank.takePendingStarts(now: 1.002)
        #expect(starts == [LoopStart(slot: 0, generation: 1, url: a, volume: 0, rate: 1.1)])   // fade-in from 0
        #expect(bank.slots[0].phase == .playing && !bank.hasPendingStarts)

        let r3 = bank.stop("creak", fadeOut: 0.08, now: 1.1)
        #expect(r3)
        #expect(!bank.isActive("creak") && bank.inUse)                    // fading out, not active
        let r4 = bank.stop("creak", fadeOut: 0.08, now: 1.1)
        #expect(!r4)             // idempotent
        let r5 = bank.start("creak", url: a, gain: 0.5, rate: 1.1, fadeIn: 0.05, now: 1.12)
        #expect(r5 == .revived(slot: 0))
        #expect(bank.isActive("creak") && !bank.slots[0].releasing && bank.slots[0].fade.target == 1)

        let r6 = bank.start("creak", url: b, gain: 0.5, rate: 1, fadeIn: 0.1, now: 1.2)
        #expect(r6 == .crossfaded(old: 0, new: 1))
        #expect(bank.slots[0].releasing && bank.slots[0].owner == "creak")
        #expect(bank.currentSlot(of: "creak") == 1 && bank.slots[1].phase == .pending)
        #expect(bank.slots[1].generation == 2)
        // Back to the first file while it is still fading: it is revived and the second one fades out.
        _ = bank.takePendingStarts(now: 1.21)
        let r7 = bank.start("creak", url: a, gain: 0.5, rate: 1, fadeIn: 0.1, now: 1.25)
        #expect(r7 == .crossfaded(old: 1, new: 0))
        #expect(bank.currentSlot(of: "creak") == 0 && bank.slots[1].releasing)
        #expect(bank.counters.starts == 2 && bank.counters.retargets == 1 && bank.counters.revivals == 2)
        #expect(bank.counters.crossfades == 2)
    }

    @Test func stopBeforeTheQueueScheduledDropsTheStart() {
        var bank = LoopBank(slots: 2)
        bank.start("siren", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        let r8 = bank.stop("siren", fadeOut: 0.08, now: 0)
        #expect(r8)
        #expect(!bank.inUse && bank.takePendingStarts(now: 0).isEmpty)
        #expect(bank.counters.releases == 1)
    }

    @Test func voicesAreTakenOverOnlyWhenFadingOut() {
        var bank = LoopBank(slots: 2)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        bank.start("siren", url: b, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        let r9 = bank.start("other", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0.1)
        #expect(r9 == .refused)
        #expect(!bank.isActive("other") && bank.isActive("creak") && bank.isActive("siren"))
        // Retargeting a running loop never needs a voice, even when all are busy.
        let r10 = bank.start("siren", url: b, gain: 0.5, rate: 1, fadeIn: 0, now: 0.1)
        #expect(r10 == .retargeted(slot: 1))
        // A different file for a running loop needs a second voice: refused, the old one keeps playing.
        let r11 = bank.start("siren", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0.1)
        #expect(r11 == .refused)
        #expect(bank.isActive("siren") && !bank.slots[1].releasing)

        bank.stop("creak", fadeOut: 1, now: 0.2)
        let r12 = bank.start("other", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0.3)
        #expect(r12 == .started(slot: 0))
        #expect(bank.counters.steals == 1 && bank.counters.refused == 2)
        #expect(bank.slots[0].owner == "other" && bank.slots[0].phase == .pending && !bank.isActive("creak"))
    }

    @Test func releaseFollowsTheFadeAndTheSettleTime() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        _ = run(&bank, from: 0, seconds: 0.05)
        #expect(bank.nextTickDue == nil)                                  // settled: no ticks
        bank.stop("creak", fadeOut: 0.08, now: 0.1)
        #expect(bank.nextTickDue == 0.1)
        let log = run(&bank, from: 0.1, seconds: 0.3)
        let volumes = log.compactMap { entry -> (Double, Float)? in
            if case let .params(_, _, v, _) = entry.c { return (entry.t, v) } else { return nil }
        }
        let release = log.first { if case .release = $0.c { return true } else { return false } }
        #expect(zip(volumes, volumes.dropFirst()).allSatisfy { $0.1 >= $1.1 })   // monotone fade
        // 99 % of the fade at 0.08 s → volume set to 0 at the first tick after it, released releaseSettle later.
        let zeroAt = volumes.first { $0.1 == 0 }?.0
        #expect(zeroAt.map { abs($0 - 0.18) < 1e-6 } == true, "volume 0 at \(String(describing: zeroAt))")
        #expect(release.map { abs($0.t - 0.20) < 1e-6 } == true, "released at \(String(describing: release?.t))")
        #expect(!bank.inUse && bank.nextTickDue == nil && bank.counters.releases == 1)
        #expect(volumes.allSatisfy { $0.0 < 0.2 + 1e-9 })                 // nothing after the release
    }

    @Test func silentLoopIsReleasedWithoutWaitingForTheFade() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 0, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        bank.stop("creak", fadeOut: 5, now: 0)
        let log = run(&bank, from: 0, seconds: 0.1)
        let release = log.first { if case .release = $0.c { return true } else { return false } }
        #expect(release.map { abs($0.t - 0.02) < 1e-6 } == true)
    }

    @Test func ticksAreNeverCloserThanTheTickInterval() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0.2, now: 0)
        _ = bank.takePendingStarts(now: 0)
        #expect(bank.nextTickDue == 0)
        _ = bank.advance(now: 0, master: 1)
        #expect(bank.nextTickDue == tick)
        bank.update("creak", gain: 0.5, rate: 1, ramp: 0.1, now: 0.003)  // a call between ticks: no extra tick
        #expect(bank.nextTickDue == tick)
        _ = run(&bank, from: tick, seconds: 1)
        #expect(bank.nextTickDue == nil)
        bank.update("creak", gain: 0.7, rate: 1, ramp: 0.1, now: bank.lastTickAt + 0.004)
        #expect(abs(bank.nextTickDue! - (bank.lastTickAt + tick)) < 1e-12)
        bank.update("creak", gain: 0.7, rate: 1, ramp: 0.1, now: bank.lastTickAt + 5)
        #expect(bank.nextTickDue == bank.lastTickAt + tick)               // the earliest pending due stays
    }

    @Test func aRampStartsAtTheCallNotAtTheLastTick() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        _ = bank.advance(now: 0, master: 1)                               // settled at t = 0, no more ticks
        bank.update("creak", gain: 0, rate: 2, ramp: 0.1, now: 5)         // 5 s later
        _ = bank.advance(now: 5, master: 1)
        #expect(bank.slots[0].gain.value == 1 && bank.slots[0].rate.value == 1)
        _ = bank.advance(now: 5.05, master: 1)
        #expect(abs(bank.slots[0].gain.value - 0.1) < 1e-4)               // half the ramp: 10 % left
        #expect(abs(bank.slots[0].rate.value - 1.9) < 1e-4)
    }

    @Test func paramsAreEmittedOnlyWhenSomethingChanged() {
        var bank = LoopBank(slots: 1)
        bank.start("siren", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        let steady = run(&bank, from: 0, seconds: 0.2)
        #expect(steady.isEmpty)
        bank.update("siren", gain: 1, rate: 1, ramp: 0.05, now: 0.3)      // same targets
        #expect(bank.advance(now: 0.3, master: 1).isEmpty)
        #expect(bank.nextTickDue == nil)
        bank.update("siren", gain: 0.5, rate: 1, ramp: 0.05, now: 0.4)
        let ramp = run(&bank, from: 0.4, seconds: 0.2)
        #expect(!ramp.isEmpty && ramp.count == bank.counters.paramCommands)
        #expect(bank.nextTickDue == nil)
    }

    @Test func updateOfAStoppedOrUnknownLoopIsANoOp() {
        var bank = LoopBank(slots: 1)
        let r13 = bank.update("creak", gain: 1, rate: 1, ramp: 0.05, now: 0)
        #expect(!r13)
        #expect(bank.nextTickDue == nil && !bank.inUse)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        bank.stop("creak", fadeOut: 0.08, now: 0)
        let r14 = bank.update("creak", gain: 1, rate: 1, ramp: 0.05, now: 0.01)
        #expect(!r14)
        #expect(bank.slots[0].fade.target == 0)
    }

    @Test func duckWindowsMergeAndExpire() {
        var bank = LoopBank(slots: 1)
        let r15 = bank.duck("creak", factor: 0.5, duration: 1, now: 0)
        #expect(!r15)   // stored, but no loop to touch
        #expect(bank.duckFactor("creak", at: 0.5) == 0.5)
        bank.duck("creak", factor: 0.3, duration: 0.2, now: 0.1)          // deeper, shorter
        #expect(bank.ducks["creak"] == LoopBank.Duck(factor: 0.3, until: 1))
        bank.duck("creak", factor: 0.8, duration: 2, now: 0.2)            // shallower, longer
        #expect(bank.ducks["creak"] == LoopBank.Duck(factor: 0.3, until: 0.2 + 2))
        #expect(bank.duckFactor("creak", at: 2.2) == 1)
        bank.duck("creak", factor: 0.6, duration: 0.5, now: 3)            // after expiry: fresh window
        #expect(bank.ducks["creak"] == LoopBank.Duck(factor: 0.6, until: 3.5))
        bank.duck("siren", factor: 1, duration: 1, now: 3)                // factor 1 alone: nothing to do
        bank.duck("siren", factor: .nan, duration: 1, now: 3)
        bank.duck("siren", factor: 0.5, duration: 0, now: 3)
        bank.duck("siren", factor: 0.5, duration: .nan, now: 3)
        #expect(bank.ducks["siren"] == nil)
        bank.duck("siren", factor: -3, duration: 1, now: 3)
        #expect(bank.ducks["siren"]?.factor == 0)
    }

    @Test func loopStartedInsideADuckWindowStartsDucked() {
        var bank = LoopBank(slots: 1)
        bank.duck("creak", factor: 0.3, duration: 0.5, now: 0)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0.1)
        let start = bank.takePendingStarts(now: 0.1)
        #expect(start.first.map { abs($0.volume - 0.3) < 1e-6 } == true)
        _ = run(&bank, from: 0.1, seconds: 0.39)
        #expect(abs(bank.slots[0].volume - 0.3) < 1e-6)
        _ = run(&bank, from: 0.5, seconds: 0.7)                           // window over: back to 1 (0.3 s release)
        #expect(bank.slots[0].volume == 1)
        #expect(bank.nextTickDue == nil && bank.ducks.isEmpty)
    }

    @Test func duckRampsDownFastAndBackGently() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        _ = bank.advance(now: 0, master: 1)
        let r16 = bank.duck("creak", factor: 0.3, duration: 0.5, now: 1)
        #expect(r16)
        #expect(bank.nextTickDue == 1)
        _ = bank.advance(now: 1 + LoopBank.duckAttack, master: 1)
        #expect(abs(bank.slots[0].volume - (0.3 + 0.7 * 0.01)) < 1e-4)    // 99 % after the attack
        _ = run(&bank, from: 1.05, seconds: 0.44)
        #expect(abs(bank.slots[0].volume - 0.3) < 1e-6)
        _ = bank.advance(now: 1.5, master: 1)                             // window ends: release ramp starts
        _ = bank.advance(now: 1.5 + LoopBank.duckRelease / 2, master: 1)
        #expect(abs(bank.slots[0].volume - (1 - 0.7 * 0.1)) < 1e-3)
        _ = bank.advance(now: 1.5 + LoopBank.duckRelease, master: 1)
        #expect(abs(bank.slots[0].volume - (1 - 0.7 * 0.01)) < 1e-3)
    }

    @Test func audibleUntilCoversStartsFadesAndMaster() {
        let tail = 0.2
        var bank = LoopBank(slots: 2)
        #expect(bank.audibleUntil(now: 5, master: 1, tail: tail) == 0)    // never audible
        bank.start("creak", url: a, gain: 0.5, rate: 1, fadeIn: 0.05, now: 5)
        #expect(bank.audibleUntil(now: 5, master: 1, tail: tail) == 5 + tail)   // pending, heading to 0.5
        #expect(bank.audibleUntil(now: 5, master: 0.01, tail: tail) == 0)       // 0.005 after the master
        _ = bank.takePendingStarts(now: 5)
        _ = run(&bank, from: 5, seconds: 1)
        #expect(bank.audibleUntil(now: 6.5, master: 1, tail: tail) == 6.5 + tail)
        bank.update("creak", gain: 0.005, rate: 1, ramp: 0, now: 6.5)
        _ = bank.advance(now: 6.5, master: 1)
        #expect(bank.audibleUntil(now: 7, master: 1, tail: tail) == bank.lastAudible + tail)
        #expect(abs(bank.lastAudible - 6.0) < 0.011)                      // the last tick that was audible
        bank.update("creak", gain: 1, rate: 1, ramp: 0, now: 7)
        _ = bank.advance(now: 7, master: 1)
        bank.noteAudible(now: 7.5, master: 1)                             // before a master change
        #expect(bank.lastAudible == 7.5)
        #expect(bank.audibleUntil(now: 7.6, master: 0, tail: tail) == 7.5 + tail)
        bank.stop("creak", fadeOut: 0.08, now: 8)
        _ = run(&bank, from: 8, seconds: 0.3)
        #expect(!bank.inUse)
        let until = bank.audibleUntil(now: 9, master: 1, tail: tail)
        #expect(until > 8 + tail && until < 8.1 + tail, "faded below 1 % at about 8.08 s, until = \(until)")
    }

    @Test func startFailureFreesTheSlotOnlyForItsGeneration() {
        var bank = LoopBank(slots: 1)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        let s = bank.takePendingStarts(now: 0)[0]
        bank.startFailed(slot: 0, generation: s.generation + 1)           // stale: ignored
        #expect(bank.isActive("creak"))
        bank.startFailed(slot: 0, generation: s.generation)
        #expect(!bank.isActive("creak") && !bank.inUse && bank.counters.failed == 1)
        bank.startFailed(slot: 7, generation: 1)                          // out of range: ignored
    }

    @Test func releaseAllFreesEverything() {
        var bank = LoopBank(slots: 3)
        bank.start("creak", url: a, gain: 1, rate: 1, fadeIn: 0, now: 0)
        _ = bank.takePendingStarts(now: 0)
        bank.start("siren", url: b, gain: 1, rate: 1, fadeIn: 0, now: 0)  // still pending
        bank.duck("creak", factor: 0.3, duration: 9, now: 0)
        let commands = bank.releaseAll()
        #expect(commands == [.release(slot: 0, generation: 1)])
        #expect(!bank.inUse && bank.ducks.isEmpty && bank.nextTickDue == nil)
        #expect(bank.urlsInUse.isEmpty)
    }
}
