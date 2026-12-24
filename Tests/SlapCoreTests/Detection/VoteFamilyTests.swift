// The building blocks of VotingImpactDetector: high-pass filter, STA/LTA, CUSUM, kurtosis, peak/MAD and the
// time-based window, each checked against detector.go's 100 Hz behaviour and for rate independence.
import Foundation
import Testing
@testable import SlapCore

@Suite("Vote families")
struct VoteFamilyTests {
    // MARK: High-pass filter

    @Test("HPF: α 0.95 at 100 Hz is a 0.19 s time constant, reproduced exactly at dt = 10 ms")
    func hpfTimeConstant() {
        let tau = VoteHighPass.timeConstant(alpha100Hz: 0.95)
        #expect(abs(tau - 0.19) < 1e-12)
        #expect(abs(VoteHighPass.gain(dt: 0.01, tau: tau) - 0.95) < 1e-12)
        #expect(VoteHighPass.timeConstant(alpha100Hz: .nan) == tau)
        #expect(VoteHighPass.timeConstant(alpha100Hz: 2).isFinite)
        #expect(VoteHighPass.timeConstant(alpha100Hz: -1) > 0)
    }

    @Test("HPF: first sample outputs 0 (no gravity step); a step decays like e^(−t/τ) at any rate", arguments: [100.0, 400, 800])
    func hpfStep(rate: Double) {
        let tau = VoteHighPass.timeConstant(alpha100Hz: 0.95)
        var f = VoteHighPass()
        f.start(SIMD3(0.07, 0, -1))
        #expect(f.output == SIMD3(repeating: 0))
        let dt = 1 / rate
        // Constant gravity: stays at 0.
        for _ in 0..<Int(rate) { _ = f.step(SIMD3(0.07, 0, -1), dt: dt, tau: tau) }
        #expect((f.output * f.output).sum() < 1e-24)
        // A 0.5 g step on z: full step at once, then exponential decay.
        var y = f.step(SIMD3(0.07, 0, -0.5), dt: dt, tau: tau)
        #expect(abs(y.z - 0.5 * tau / (tau + dt)) < 1e-12)
        for _ in 1..<Int(0.38 * rate) { y = f.step(SIMD3(0.07, 0, -0.5), dt: dt, tau: tau) }
        // After 2τ: ≈ 0.5·e^−2 (first-order discretisation, within 6 %).
        #expect(abs(y.z / (0.5 * exp(-2)) - 1) < 0.06)
    }

    @Test("HPF: passes a 150 Hz ring at 800 Hz and a 25 Hz thump at 100 Hz nearly unchanged")
    func hpfPassband() {
        let tau = VoteHighPass.timeConstant(alpha100Hz: 0.95)
        for (rate, hz) in [(800.0, 150.0), (100.0, 25.0)] {
            var f = VoteHighPass()
            f.start(SIMD3(0, 0, -1))
            var peak = 0.0
            for k in 1..<Int(rate * 3) {
                let t = Double(k) / rate
                let y = f.step(SIMD3(0, 0, -1 + 0.2 * sin(2 * .pi * hz * t)), dt: 1 / rate, tau: tau)
                if t > 2 { peak = max(peak, abs(y.z)) }
            }
            #expect(peak > 0.19 && peak < 0.21, "rate \(rate): \(peak)")
        }
    }

    @Test("HPF: re-anchoring across a gap ignores the input jump; peek does not commit")
    func hpfReanchorAndPeek() {
        let tau = 0.19
        var f = VoteHighPass()
        f.start(SIMD3(0, 0, -1))
        let y = f.reanchor(SIMD3(0, 0.5, -0.87), dt: 0.3, tau: tau)
        #expect(y == SIMD3(repeating: 0))
        let peeked = f.peek(SIMD3(0, 0.6, -0.87), dt: 0.00125, tau: tau)
        #expect(peeked.y > 0.09)
        #expect(f.output == SIMD3(repeating: 0))
        let stepped = f.step(SIMD3(0, 0.6, -0.87), dt: 0.00125, tau: tau)
        #expect(stepped == peeked)
    }

    // MARK: STA/LTA

    @Test("STA/LTA: seeded steady state is quiet; a ×100 energy jump turns scale 1 on once; it turns off again")
    func staLta() {
        let scales = VoteParameters(VotingConfig()).scales
        var b = StaLtaBank()
        b.resize(scales.count)
        b.seed(energy: 1e-6)
        let dt = 1 / 800.0
        var t = 0.0
        for _ in 0..<800 { t += dt; b.update(energy: 1e-6, dt: dt, at: t, scales: scales) }
        #expect(b.active == [false, false, false])
        #expect(!b.voted(at: t, hold: 0.03))
        // Burst: 30 ms at 100× the noise energy.
        var onsets: [Double] = []
        var lastOnset = b.lastOnset
        for _ in 0..<24 {
            t += dt
            b.update(energy: 1e-4, dt: dt, at: t, scales: scales)
            if b.lastOnset != lastOnset { onsets.append(t); lastOnset = b.lastOnset }
        }
        #expect(b.active[0])
        #expect(b.voted(at: t, hold: 0.03))
        #expect(onsets.first.map { $0 <= 800 * dt + 3 * dt } ?? false)   // within 3 samples of the burst
        // Back to noise: scale 1 (30 ms / 1 s) turns off; the vote expires after the hold.
        for _ in 0..<800 { t += dt; b.update(energy: 1e-6, dt: dt, at: t, scales: scales) }
        #expect(!b.active[0])
        #expect(!b.voted(at: t, hold: 0.03))
        #expect(b.ratio(0) < 1.5)
    }

    @Test("STA/LTA: the same burst turns scale 1 on at 100 and at 800 Hz (EMAs in seconds)")
    func staLtaRateIndependent() {
        let scales = VoteParameters(VotingConfig()).scales
        var onsetTimes: [Double] = []
        for rate in [100.0, 800.0] {
            var b = StaLtaBank()
            b.resize(scales.count)
            b.seed(energy: 1e-6)
            let dt = 1 / rate
            var t = 0.0
            while t < 1 { t += dt; b.update(energy: 1e-6, dt: dt, at: t, scales: scales) }
            let burstStart = t
            while t < burstStart + 0.05 { t += dt; b.update(energy: 1e-5, dt: dt, at: t, scales: scales) }
            onsetTimes.append(b.lastOnset - burstStart)
        }
        // A 10× energy rise crosses STA/LTA 3.0 on the 30 ms scale after ≈ 9 ms; both rates agree within one 100 Hz step.
        #expect(onsetTimes.allSatisfy { $0.isFinite && $0 > 0 })
        #expect(abs(onsetTimes[0] - onsetTimes[1]) <= 0.0101)
    }

    // MARK: CUSUM

    @Test("CUSUM: fires within a few ms of a 50 mg shift at 100 and 800 Hz, resets, and stops voting when the shift persists")
    func cusum() {
        var firstFire: [Double] = []
        for rate in [100.0, 800.0] {
            var c = CusumDetector()
            c.seed(mean: 0.001)
            let dt = 1 / rate
            var t = 0.0
            while t < 2 { t += dt; c.update(0.001, dt: dt, at: t, k: 0.0005, h: 0.01, meanTau: 100, hold: 0.03) }
            #expect(!c.voted(at: t, hold: 0.03, runLimit: 0.1))
            let shift = t
            var fired: Double?
            while t < shift + 0.05 {
                t += dt
                c.update(0.05, dt: dt, at: t, k: 0.0005, h: 0.01, meanTau: 100, hold: 0.03)
                if fired == nil, c.lastFire == t { fired = t - shift }
            }
            #expect(c.voted(at: t, hold: 0.03, runLimit: 0.1))
            firstFire.append(fired ?? .infinity)
            // The level stays up: after runLimit the run is a level change, not a sudden shift.
            while t < shift + 0.5 { t += dt; c.update(0.05, dt: dt, at: t, k: 0.0005, h: 0.01, meanTau: 100, hold: 0.03) }
            #expect(c.lastFire > shift + 0.45)
            #expect(!c.voted(at: t, hold: 0.03, runLimit: 0.1))
            // Quiet again, then a new shift: a new run votes.
            while t < shift + 1.5 { t += dt; c.update(0.001, dt: dt, at: t, k: 0.0005, h: 0.01, meanTau: 100, hold: 0.03) }
            let again = t
            while t < again + 0.02 { t += dt; c.update(0.05, dt: dt, at: t, k: 0.0005, h: 0.01, meanTau: 100, hold: 0.03) }
            #expect(c.voted(at: t, hold: 0.03, runLimit: 0.1))
        }
        // detector.go at 100 Hz: 0.05 − 0.001 − 0.0005 > h on the first sample; 800 Hz weights each step by 1/8.
        #expect(firstFire[0] <= 0.0101)
        #expect(firstFire[1] <= 0.005)
    }

    // MARK: Kurtosis

    @Test("kurtosis: running sums equal a two-pass computation over the same time window")
    func kurtosisExact() {
        var rng = SplitMix64(seed: 4)
        var k = RunningKurtosis()
        var all: [(Double, Double)] = []
        let span = 1.0, dt = 1 / 1024.0          // exact binary times: window edges are unambiguous
        for i in 0..<5000 {
            let t = Double(i) * dt
            let u = Double(rng.next() >> 11) * 0x1.0p-53
            let v = i % 700 == 0 ? 0.5 : 0.001 + 0.002 * u
            k.add(v, at: t, span: span)
            all.append((t, v))
            if (i > 0 && i % 397 == 0) || i == 4999 {
                let w = all.filter { $0.0 > t - span }.map(\.1)
                #expect(k.count == w.count)
                let n = Double(w.count), mean = w.reduce(0, +) / n
                let m2 = w.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n
                let m4 = w.reduce(0) { $0 + pow($1 - mean, 4) } / n
                let exact = m4 / (m2 * m2)
                #expect(abs(k.value - exact) <= 1e-6 * max(1, exact), "i \(i): \(k.value) vs \(exact)")
            }
        }
        #expect(k.count == 1024)
    }

    @Test("kurtosis: |3-axis noise| ≈ 3.1 (no vote at 6); one spike in a quiet second ≈ N (votes)")
    func kurtosisShapes() {
        var rng = SplitMix64(seed: 9)
        func gauss() -> Double {
            let u1 = max(Double(rng.next() >> 11) * 0x1.0p-53, 1e-300), u2 = Double(rng.next() >> 11) * 0x1.0p-53
            return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
        }
        var k = RunningKurtosis()
        let dt = 1 / 800.0
        for i in 0..<8000 {
            let v = SIMD3(gauss(), gauss(), gauss()) * 0.0008
            k.add((v * v).sum().squareRoot(), at: Double(i) * dt, span: 1)
        }
        #expect(k.value > 2.6 && k.value < 3.8, "\(k.value)")
        k.add(0.3, at: 8000 * dt, span: 1)
        #expect(k.value > 100)
        var flat = RunningKurtosis()
        for i in 0..<100 { flat.add(0.25, at: Double(i) * 0.01, span: 1) }
        #expect(flat.value == 0)
    }

    // MARK: Peak / MAD

    @Test("peak/MAD: upper median, MAD and σ = 1.4826·MAD as in detector.go; needs a quarter window first")
    func peakMAD() {
        var p = PeakMAD()
        // 0.01 s apart, values 1...100: upper median 51, |v − 51| median 25 (upper).
        for i in 1...100 {
            p.add(Double(i), at: Double(i) * 0.01, span: 2)
            p.refreshIfDue(at: Double(i) * 0.01, interval: 0.1, span: 2, start: 0.01)
            if Double(i) * 0.01 < 0.5 { #expect(!p.hasBaseline) }
        }
        #expect(p.hasBaseline)
        #expect(p.windowMedian() == 51)
        // The last refresh ran at t = 0.91 s over values 1...91 (median 46, MAD 23); force one at 1.0 s.
        p.refreshIfDue(at: 1.1, interval: 0.1, span: 2, start: 0.01)
        #expect(p.median == 51)
        #expect(abs(p.sigma - 1.4826 * 25) < 1e-9)
        #expect(abs(p.z(100) - 49 / (1.4826 * 25)) < 1e-12)
        #expect(PeakMAD().z(5) == 0)
    }

    @Test("peak/MAD: the window is in seconds (2 s holds 2 s × rate samples)")
    func peakMADWindow() {
        for rate in [128.0, 1024.0] {             // exact binary times
            var p = PeakMAD()
            for i in 0..<Int(rate * 5) { p.add(0.001, at: Double(i) / rate, span: 2) }
            #expect(p.count == Int(rate * 2))
        }
    }

    // MARK: Window

    @Test("TimedWindow evicts by time and stays correct across compaction")
    func timedWindow() {
        var w = TimedWindow()
        var sum = 0.0
        for i in 0..<20480 {
            let t = Double(i) / 1024                // exact binary times
            w.append(Double(i), at: t)
            sum += Double(i)
            while let r = w.removeOldest(ifAtOrBefore: t - 0.5) { sum -= r }
            #expect(w.count == min(i + 1, 512))
        }
        #expect(Array(w.current) == (19968..<20480).map(Double.init))
        #expect(sum == (19968..<20480).reduce(0) { $0 + Double($1) })
        #expect(w.oldestTime == 19968.0 / 1024)
        w.removeAll()
        #expect(w.isEmpty && w.oldestTime == nil)
        var even = [5.0, 1, 4, 2, 3, 6]
        #expect(OrderStatistics.upperMedian(selecting: &even) == 4)
    }

    @Test("selection returns sorted()[k] for random data with duplicates, sorted and reversed input")
    func selection() {
        var rng = SplitMix64(seed: 77)
        for n in [1, 2, 3, 7, 64, 1000, 1601] {
            for shape in 0..<4 {
                var a: [Double] = (0..<n).map { _ in Double(rng.next() % 50) / 7 }      // many duplicates
                if shape == 1 { a.sort() }
                if shape == 2 { a.sort(by: >) }
                if shape == 3 { a = Array(repeating: 0.25, count: n) }
                let sorted = a.sorted()
                for k in Set([0, n / 2, n - 1, Int(rng.next() % UInt64(n))]) {
                    var copy = a
                    #expect(OrderStatistics.select(&copy, k) == sorted[k], "n \(n) shape \(shape) k \(k)")
                    #expect(copy.sorted() == sorted)                    // a permutation of the input
                }
            }
        }
    }
}
