// LidAngleServiceTests.swift — LidAngleService against a scripted fake las device (FakeLidBackend): polling,
// report-1 fallback, 2 s failure → .failed → re-match with backoff, the 1 Hz input-report wake signal, removal,
// synchronous stop() with no callback afterwards, readOnce, rate changes. Timing is scaled down
// (fastLidTiming); waits are condition polls with generous timeouts, and timing assertions are lower bounds
// only, so the suite stays deterministic under full parallel load.
import Foundation
import Testing
import IOKit
import SlapCore
@_spi(Testing) @testable import SlapHardware

private func makeService(_ backend: FakeLidBackend, timing: LidAngleService.Timing = fastLidTiming())
    -> (LidAngleService, LidRecorder) {
    let s = LidAngleService(backend: backend, timing: timing)
    let rec = LidRecorder()
    rec.attach(to: s)
    return (s, rec)
}

@Suite("LidAngleService (fake las device)")
struct LidAngleServiceTests {
    // MARK: polling

    @Test("polls report 7 and delivers every reading")
    func pollsFineReadings() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 8 })
        #expect(s.state == .polling(hz: 100))
        s.stop()
        let rs = rec.readings
        #expect(rs.allSatisfy { $0.reportID == 7 && abs($0.angle - 114.36) < 1e-9 })
        #expect(zip(rs, rs.dropFirst()).allSatisfy { $0.t < $1.t }, "MonotonicClock times must increase")
        #expect(rec.states.first == .polling(hz: 100) && rec.states.last == .stopped)
        let st = s.stats
        #expect(st.polls >= rs.count && st.fineReadings >= rs.count && st.coarseReadings == 0 && st.failedPolls == 0)
        #expect(fake.coarseCalls == 0, "report 1 is only the fallback")
        let dev = try #require(fake.devices.first)
        #expect(dev.activated && dev.closed && fake.opens == 1)
    }

    @Test("onReading and onStateChange run on the service queue")
    func callbacksOnQueue() {
        let fake = FakeLidBackend()
        let s = LidAngleService(backend: fake, timing: fastLidTiming())
        s.queue.setSpecific(key: lidTestKey, value: 1)
        let rec = LidRecorder()
        s.onReading = { r in
            if DispatchQueue.getSpecific(key: lidTestKey) != 1 { rec.mark() }
            rec.append(r)
        }
        s.onStateChange = { _ in
            if DispatchQueue.getSpecific(key: lidTestKey) != 1 { rec.mark() }
        }
        s.start(pollHz: 50)
        #expect(lidWait { rec.count >= 3 })
        s.stop()
        #expect(rec.marks == 0, "a callback ran off the service queue")
    }

    @Test("start clamps the rate to 1...100 Hz and setPollRate changes it live")
    func pollRates() {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 0)
        #expect(lidWait { s.state == .polling(hz: 1) })
        // 1 Hz: the immediate first poll, then nothing for ~1 s.
        #expect(lidWait { rec.count >= 1 })
        Thread.sleep(forTimeInterval: 0.4)
        #expect(rec.count <= 2)
        s.setPollRate(500)
        #expect(lidWait { s.state == .polling(hz: 100) })
        let n = rec.count
        #expect(lidWait { rec.count >= n + 10 }, "100 Hz after setPollRate")
        s.setPollRate(.nan)
        #expect(lidWait { s.state == .polling(hz: 10) })
        s.start(pollHz: 30)                               // while running: only a rate change
        #expect(lidWait { s.state == .polling(hz: 30) })
        s.stop()
        #expect(fake.opens == 1)
        #expect(rec.states == [.polling(hz: 1), .polling(hz: 100), .polling(hz: 10), .polling(hz: 30), .stopped])
    }

    @Test("pure helpers: clampHz and the timer leeway")
    func helpers() {
        #expect(LidAngleService.clampHz(0) == 1 && LidAngleService.clampHz(-5) == 1)
        #expect(LidAngleService.clampHz(1000) == 100 && LidAngleService.clampHz(30) == 30)
        #expect(LidAngleService.clampHz(.nan) == 10 && LidAngleService.clampHz(.infinity) == 10)
        #expect(abs(LidAngleService.leeway(forPeriod: 0.1) - 0.005) < 1e-12)      // 10 Hz: 5 ms
        #expect(abs(LidAngleService.leeway(forPeriod: 1.0 / 30) - 1.0 / 600) < 1e-12)
        #expect(abs(LidAngleService.leeway(forPeriod: 0.01) - 0.0005) < 1e-12)    // 100 Hz: 0.5 ms
        #expect(LidAngleService.leeway(forPeriod: 1) == 0.005)
    }

    @Test("GetReport latency stats: mean, p50 ≤ p99 ≤ max")
    func latencyStats() {
        let fake = FakeLidBackend()
        fake.reportDelay = 0.002
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 10 })
        s.stop()
        let st = s.stats
        #expect(st.latencyMeanMS >= 1.5)
        #expect(st.latencyP50MS >= 1.5 && st.latencyP50MS <= st.latencyP99MS && st.latencyP99MS <= st.latencyMaxMS)
    }

    // MARK: report-1 fallback

    @Test("report 7 failing → report 1 readings (whole degrees)", arguments: [
        FakeLidReport.fail(lidUnsupported),
        FakeLidReport.ok([0x07, 0xFF, 0xFF, 0xFF, 0xFF]),             // implausible
        FakeLidReport.ok([0x03, 0x5B, 0x70, 0x45, 0x01, 0x00]),       // wrong report ID
        FakeLidReport.ok([0x07, 0xAC]),                               // too short
    ])
    func coarseFallback(_ fine: FakeLidReport) {
        let fake = FakeLidBackend()
        fake.fine = fine
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 3 })
        s.stop()
        #expect(rec.readings.allSatisfy { $0.reportID == 1 && $0.angle == 114 })
        #expect(s.stats.coarseReadings == rec.count && s.stats.fineReadings == 0)
        #expect(rec.states.first == .polling(hz: 100), "a working fallback is not a failure")
    }

    @Test("after 5 report-7 failures report 7 is skipped for coarseHold, then tried again")
    func coarseHold() {
        let fake = FakeLidBackend()
        fake.fine = .fail(lidUnsupported)
        var timing = fastLidTiming()
        timing.coarseHold = 60
        let (s, rec) = makeService(fake, timing: timing)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 25 })
        #expect(fake.fineCalls == 5, "report 7 skipped while held")
        s.stop()

        let fake2 = FakeLidBackend()
        fake2.fine = .fail(lidUnsupported)
        timing.coarseHold = 0.15
        let (s2, rec2) = makeService(fake2, timing: timing)
        s2.start(pollHz: 100)
        #expect(lidWait { fake2.fineCalls >= 6 }, "report 7 retried after the hold")
        fake2.fine = .fine(100.5)
        #expect(lidWait { rec2.readings.last?.reportID == 7 })
        #expect(rec2.readings.last?.angle == 100.5)
        s2.stop()
    }

    // MARK: failure and re-match

    @Test("reads failing for 2 s (scaled) → .failed, device closed, re-match, recovery")
    func failureRematch() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 2 })
        fake.fine = .fail()
        fake.coarse = .fail()
        #expect(lidWait { s.state.isFailed })
        guard case .failed(let message) = s.state else { Issue.record("not failed"); return }
        #expect(message.contains("連續") && message.contains("kIOReturnNotResponding"), "\(message)")
        let first = try #require(fake.devices.first)
        #expect(lidWait { first.closed }, "the failing device is closed")
        #expect(lidWait { fake.opens >= 2 }, "re-matched")
        fake.fine = .fine(90)
        #expect(lidWait { s.state == .polling(hz: 100) })
        #expect(lidWait { rec.readings.last?.angle == 90 })
        s.stop()
        let st = s.stats
        #expect(st.failures >= 1 && st.rematches >= 1 && st.failedPolls >= 2 && st.lastError == lidNotResponding)
        #expect(rec.states.first == .polling(hz: 100) && rec.states.contains(where: \.isFailed) && rec.states.last == .stopped)
        #expect(fake.devices.allSatisfy { $0.closed }, "every device opened was closed")
    }

    @Test("failures shorter than the window never leave .polling")
    func shortFailureTolerated() {
        let fake = FakeLidBackend()
        var timing = fastLidTiming()
        timing.failureWindow = 1.0
        let (s, rec) = makeService(fake, timing: timing)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 2 })
        fake.fine = .fail(); fake.coarse = .fail()
        Thread.sleep(forTimeInterval: 0.2)
        fake.fine = .fine(80)
        let n = rec.count
        #expect(lidWait { rec.count > n })
        s.stop()
        #expect(!rec.states.contains(where: \.isFailed) && fake.opens == 1)
    }

    @Test("re-match backs off: immediate, then 0.1, 0.2, 0.4 s (scaled) while nothing succeeds")
    func rematchBackoff() {
        let fake = FakeLidBackend()
        fake.fine = .fail(); fake.coarse = .fail()
        let (s, _) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait(10) { fake.opens >= 5 })
        s.stop()
        let t = fake.openTimes
        let gaps = zip(t, t.dropFirst()).map { $1 - $0 }
        // Each cycle: the failure window (0.2 s, 20 ms slack) plus the re-match delay.
        let minimum = [0.0, 0.1, 0.2, 0.4].map { 0.17 + $0 }
        for (i, (gap, lower)) in zip(gaps, minimum).enumerated() {
            #expect(gap >= lower, "gap \(i + 1) = \(gap) s, expected ≥ \(lower) s")
        }
        #expect(s.stats.failures >= 4)
    }

    @Test("no las device at start → .unavailable, no polling, no re-match")
    func unavailable() {
        let fake = FakeLidBackend()
        fake.defaultOpen = .notFound
        let (s, rec) = makeService(fake)
        s.start(pollHz: 10)
        #expect(lidWait { s.state == .unavailable })
        Thread.sleep(forTimeInterval: 0.3)
        #expect(fake.opens == 1 && rec.count == 0)
        s.stop()
        #expect(rec.states == [.unavailable, .stopped])
    }

    @Test("open failing at start → .failed, retried after the delay, then .polling")
    func openFailureRetried() {
        let fake = FakeLidBackend()
        fake.openScript = [.fail, .notFound]
        let (s, rec) = makeService(fake)
        s.start(pollHz: 50)
        #expect(lidWait { s.state == .polling(hz: 50) && rec.count >= 1 })
        #expect(fake.opens == 3)
        let t = fake.openTimes
        #expect(t[1] - t[0] >= 0.09 && t[2] - t[1] >= 0.19, "delays 0.1 s then 0.2 s: \(t)")
        s.stop()
        #expect(rec.states.first == .failed("fake open failure"))
        #expect(rec.states.contains(.failed("找不到開合角度感測器")))
    }

    @Test("device removal → .failed, re-match, polling resumes on the new device")
    func removal() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 2 })
        let first = try #require(fake.devices.first)
        first.remove()
        #expect(lidWait { rec.states.contains(.failed("開合角度感測器已移除")) })
        #expect(lidWait { fake.opens == 2 && s.state == .polling(hz: 100) })
        #expect(lidWait { first.closed })
        s.stop()
        #expect(fake.devices.count == 2 && fake.devices.allSatisfy { $0.closed })
    }

    @Test("simulateReadFailures drives the same failure path on a healthy device")
    func simulatedFailures() {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 1 })
        let callsBefore = fake.fineCalls
        s.simulateReadFailures(seconds: 0.35)
        #expect(lidWait { s.state.isFailed })
        #expect(lidWait { s.state == .polling(hz: 100) })
        s.stop()
        #expect(fake.opens >= 2 && s.stats.failures >= 1)
        #expect(fake.fineCalls > callsBefore)
    }

    // MARK: input-report wake signal

    @Test("an input report that moved ≥ 1.5° polls at once; noise and repeats do not")
    func inputWake() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 1)                                 // next timer poll only after 1 s
        #expect(lidWait { rec.count == 1 })
        Thread.sleep(forTimeInterval: 0.05)                // past minWakeGap after the first poll
        let dev = try #require(fake.devices.first)
        dev.sendInput([0x01, 0x72, 0x00])                  // 114 vs 114.36: floor noise, no wake
        fake.fine = .fine(120)
        dev.sendInput([0x01, 0x78, 0x00])                  // 120: moved → immediate poll
        #expect(lidWait(0.8) { rec.count == 2 }, "wake poll well before the 1 s timer")
        #expect(rec.readings.last?.angle == 120)
        dev.sendInput([0x01, 0x78, 0x00])                  // same as the last reading: no wake
        dev.sendInput([0x02, 0x00, 0x00])                  // not report 1: counted, ignored
        dev.sendInput([0x01, 0x10], result: 0)             // too short
        dev.sendInput([0x01, 0x00, 0x00], result: lidNotResponding)   // failed report
        Thread.sleep(forTimeInterval: 0.1)
        s.stop()
        let st = s.stats
        #expect(st.inputReports == 6 && st.wakePolls == 1, "\(st)")
    }

    @Test("input reports from a replaced or stopped device are ignored")
    func staleInput() throws {
        let fake = FakeLidBackend()
        fake.deliverAfterInvalidate = true
        let (s, rec) = makeService(fake)
        s.start(pollHz: 1)
        #expect(lidWait { rec.count == 1 })
        let first = try #require(fake.devices.first)
        first.remove()
        #expect(lidWait { fake.opens == 2 && s.state == .polling(hz: 1) })
        let before = s.readOnce()
        #expect(before != nil)
        fake.fine = .fine(150)
        first.sendInput([0x01, 0x96, 0x00])                // old device: must not wake
        Thread.sleep(forTimeInterval: 0.15)
        s.stop()
        let second = try #require(fake.devices.last)
        second.sendInput([0x01, 0x96, 0x00])               // after stop: must not reach anything
        Thread.sleep(forTimeInterval: 0.1)
        #expect(s.stats.wakePolls == 0 && s.stats.inputReports == 0)
        #expect(!rec.readings.contains { $0.angle == 150 })
    }

    // MARK: stop

    @Test("stop() is synchronous: device closed on return, no callback afterwards")
    func stopSynchronous() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 5 })
        s.stop()
        let dev = try #require(fake.devices.first)
        #expect(dev.closed, "closed before stop() returned")
        #expect(s.state == .stopped && rec.states.last == .stopped)
        let (n, m) = (rec.count, rec.states.count)
        dev.sendInput([0x01, 0x10, 0x00])
        Thread.sleep(forTimeInterval: 0.25)
        #expect(rec.count == n && rec.states.count == m, "nothing after stop()")
        s.stop()                                           // idempotent, no extra callback
        #expect(rec.states.count == m && dev.closeCount == 1)
    }

    @Test("stop() from inside onReading (on the service queue)")
    func stopFromCallback() throws {
        let fake = FakeLidBackend()
        let s = LidAngleService(backend: fake, timing: fastLidTiming())
        let rec = LidRecorder()
        s.onReading = { [weak s] r in
            rec.append(r)
            if rec.count == 3 { s?.stop() }
        }
        s.start(pollHz: 100)
        #expect(lidWait { s.state == .stopped && rec.count >= 3 })
        let dev = try #require(fake.devices.first)
        #expect(lidWait { dev.closed })
        Thread.sleep(forTimeInterval: 0.15)
        #expect(rec.count == 3)
    }

    @Test("concurrent stop() calls all return; the device closes once")
    func concurrentStops() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 2 })
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            if i == 0 { s.queue.sync { s.stop() } } else { s.stop() }
        }
        let dev = try #require(fake.devices.first)
        #expect(lidWait { dev.closed })
        #expect(dev.closeCount == 1 && s.state == .stopped)
        #expect(rec.states.filter { $0 == .stopped }.count == 1)
    }

    @Test("stop() right after start() (open still queued) leaves nothing running")
    func stopRightAfterStart() {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        for _ in 0..<20 {
            s.start(pollHz: 100)
            s.stop()
        }
        let n = rec.count
        Thread.sleep(forTimeInterval: 0.15)
        #expect(rec.count == n && s.state == .stopped)
        #expect(fake.devices.allSatisfy { $0.closed } && fake.opens == 20)
    }

    @Test("start after stop reopens and resets the counters")
    func restart() {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 100)
        #expect(lidWait { rec.count >= 3 })
        s.stop()
        let first = s.stats.polls
        let n1 = rec.count
        #expect(first == n1, "every poll succeeded: one reading per poll")
        s.start(pollHz: 50)
        #expect(lidWait { s.state == .polling(hz: 50) })
        #expect(lidWait { rec.count >= n1 + 2 })
        s.stop()
        #expect(fake.opens == 2 && fake.devices.allSatisfy { $0.closed })
        #expect(s.stats.polls == rec.count - n1, "stats restart at each start()")
    }

    @Test("releasing a running service stops it (deinit)")
    func deinitStops() throws {
        let fake = FakeLidBackend()
        do {
            let s = LidAngleService(backend: fake, timing: fastLidTiming())
            s.start(pollHz: 100)
            #expect(lidWait { fake.devices.first?.activated == true })
            Thread.sleep(forTimeInterval: 0.05)
        }
        let dev = try #require(fake.devices.first)
        #expect(lidWait { dev.closed })
    }

    // MARK: readOnce / isPresent

    @Test("readOnce when stopped: opens, reads, closes; no callbacks, state unchanged")
    func readOnceStopped() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        let r = try #require(s.readOnce())
        #expect(r.reportID == 7 && abs(r.angle - 114.36) < 1e-9 && r.t > 0)
        let dev = try #require(fake.devices.first)
        #expect(!dev.activated && dev.closed && dev.closeCount == 1)
        #expect(s.state == .stopped && rec.states.isEmpty && rec.count == 0)

        fake.fine = .fail(lidUnsupported)
        let c = try #require(s.readOnce())
        #expect(c.reportID == 1 && c.angle == 114)

        fake.fine = .fail(); fake.coarse = .fail()
        #expect(s.readOnce() == nil)
        fake.defaultOpen = .notFound
        #expect(s.readOnce() == nil)
        #expect(fake.devices.allSatisfy { $0.closed })
    }

    @Test("readOnce while polling uses the open device")
    func readOnceRunning() throws {
        let fake = FakeLidBackend()
        let (s, rec) = makeService(fake)
        s.start(pollHz: 20)
        #expect(lidWait { rec.count >= 1 })
        fake.fine = .fine(42.5)
        let r = try #require(s.readOnce())
        #expect(r.angle == 42.5 && fake.opens == 1)
        let fromQueue = s.queue.sync { s.readOnce() }    // also callable on the queue itself
        #expect(fromQueue?.angle == 42.5)
        s.stop()
    }
}

let lidTestKey = DispatchSpecificKey<UInt8>()
