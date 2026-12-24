// LidLiveTests.swift — OPT-IN, READ-ONLY checks against the real las device on this Mac.
//
// Run:  SLAPHW_LIVE=1 make test HERMETIC=1   (or swift test --filter LidLiveTests + the TestingMacros plugin path)
// Skipped unless SLAPHW_LIVE=1. Opens las with kIOHIDOptionsTypeNone and only reads (GetReport, input reports);
// nothing is written. Expects a MacBook with the lid open (angle 0...180°).
import Foundation
import Testing
import SlapCore
import SlapHardware

@Suite("las live (SLAPHW_LIVE=1, read-only)", .serialized)
struct LidLiveTests {
    static let enabled = ProcessInfo.processInfo.environment["SLAPHW_LIVE"] == "1"

    @Test("isPresent finds las by registry match", .enabled(if: LidLiveTests.enabled, "set SLAPHW_LIVE=1"))
    func present() {
        #expect(LidAngleService.isPresent())
    }

    @Test("readOnce returns a report-7 angle in 0...180°", .enabled(if: LidLiveTests.enabled, "set SLAPHW_LIVE=1"),
          .timeLimit(.minutes(1)))
    func readOnce() throws {
        let s = LidAngleService()
        let t0 = MonotonicClock.now()
        let r = try #require(s.readOnce())
        let t1 = MonotonicClock.now()
        print(String(format: "las readOnce: %.2f° (report %d) in %.2f ms", r.angle, r.reportID, (t1 - t0) * 1000))
        #expect((0...180).contains(r.angle))
        #expect(r.reportID == LidAngleReport.fineReportID)
        #expect(r.t >= t0 && r.t <= t1)
        #expect(s.state == .stopped)
    }

    @Test("polling at 30 Hz for 2 s: readings, ≥ 1 input report, synchronous stop", .enabled(if: LidLiveTests.enabled, "set SLAPHW_LIVE=1"),
          .timeLimit(.minutes(1)))
    func polling() {
        let s = LidAngleService()
        let lock = NSLock()
        var readings: [LidRawReading] = []
        var states: [LidServiceState] = []
        var stopped = false
        var afterStop = 0
        s.onReading = { r in
            lock.lock(); defer { lock.unlock() }
            if stopped { afterStop += 1 } else { readings.append(r) }
        }
        s.onStateChange = { st in
            lock.lock(); defer { lock.unlock() }
            if stopped { afterStop += 1 } else { states.append(st) }
        }
        s.start(pollHz: 30)
        Thread.sleep(forTimeInterval: 1.0)
        let during = s.readOnce()                          // through the open device, while polling
        Thread.sleep(forTimeInterval: 1.0)
        s.stop()
        lock.lock(); stopped = true; lock.unlock()
        Thread.sleep(forTimeInterval: 0.3)
        let st = s.stats
        lock.lock(); defer { lock.unlock() }
        print("las live: \(readings.count) readings, states \(states), stats \(st)")
        #expect(states.first == .polling(hz: 30) && states.last == .stopped)
        #expect(readings.count >= 20, "≈60 expected at 30 Hz for 2 s (fewer when the Mac is heavily loaded)")
        #expect(readings.allSatisfy { (0...180).contains($0.angle) && $0.reportID == 7 })
        #expect(during.map { (0...180).contains($0.angle) } == true)
        #expect(st.inputReports >= 1, "the free 1 Hz input report stream")
        #expect(st.failedPolls == 0 && st.failures == 0)
        #expect(afterStop == 0 && s.state == .stopped)
    }
}
