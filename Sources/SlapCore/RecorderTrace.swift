// RecorderTrace.swift — slap-recorder CSV traces (probe-kit/accel/slap-recorder) and offline replay
// through ImpactDetector + ImpactGate. Used by slapper-replay and by tests.
import Foundation

public enum TraceError: Error, Equatable, CustomStringConvertible {
    case empty
    case missingColumns([String])
    case badRow(line: Int, reason: String)

    public var description: String {
        switch self {
        case .empty: "no header / no data"
        case .missingColumns(let c): "missing column(s): \(c.joined(separator: ", "))"
        case .badRow(let line, let reason): "line \(line): \(reason)"
        }
    }
}

/// A slap-recorder CSV: `t_s,seq,x_g,y_g,z_g,temp_c,lin_g,jerk_gps,hid_idle_ms,lag_ms`.
/// Columns are located by header name; t_s, x_g, y_g, z_g are required, seq/hid_idle_ms/lag_ms optional.
public struct RecorderTrace: Sendable {
    public static let header = "t_s,seq,x_g,y_g,z_g,temp_c,lin_g,jerk_gps,hid_idle_ms,lag_ms"

    public var samples: [IMUSample]
    /// ms since the last keyboard/trackpad input at each sample (recorder samples it at 50 Hz); nil = unknown.
    public var hidIdleMs: [Double?]
    /// Callback arrival minus kernel timestamp, ms (0 when the column is absent).
    public var lagMs: [Double]
    public var hasSeq: Bool

    public init(samples: [IMUSample], hidIdleMs: [Double?]? = nil, lagMs: [Double]? = nil, hasSeq: Bool = false) {
        self.samples = samples
        self.hidIdleMs = hidIdleMs ?? Array(repeating: nil, count: samples.count)
        self.lagMs = lagMs ?? Array(repeating: 0, count: samples.count)
        self.hasSeq = hasSeq
    }

    public static func load(contentsOf url: URL) throws -> RecorderTrace {
        try parse(Data(contentsOf: url))
    }

    public static func parse(_ text: String) throws -> RecorderTrace { try parse(Data(text.utf8)) }

    public static func parse(_ data: Data) throws -> RecorderTrace {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).makeIterator()
        guard let headerLine = lines.next() else { throw TraceError.empty }
        let names = fields(headerLine).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        func col(_ n: String) -> Int? { names.firstIndex(of: n) }
        let missing = ["t_s", "x_g", "y_g", "z_g"].filter { col($0) == nil }
        guard missing.isEmpty else { throw TraceError.missingColumns(missing) }
        let it = col("t_s")!, ix = col("x_g")!, iy = col("y_g")!, iz = col("z_g")!
        let iseq = col("seq"), iidle = col("hid_idle_ms"), ilag = col("lag_ms")
        let needed = [it, ix, iy, iz, iseq ?? 0, iidle ?? 0, ilag ?? 0].max()!

        var trace = RecorderTrace(samples: [], hasSeq: iseq != nil)
        let estimate = data.count / 72
        trace.samples.reserveCapacity(estimate)
        trace.hidIdleMs.reserveCapacity(estimate)
        trace.lagMs.reserveCapacity(estimate)
        var lineNo = 1
        while let line = lines.next() {
            lineNo += 1
            if line.allSatisfy({ $0 == 0x0D || $0 == 0x20 }) { continue }
            let f = fields(line)
            guard f.count > needed else { throw TraceError.badRow(line: lineNo, reason: "expected \(needed + 1)+ fields, got \(f.count)") }
            guard let t = number(f[it]), let x = number(f[ix]), let y = number(f[iy]), let z = number(f[iz]) else {
                throw TraceError.badRow(line: lineNo, reason: "non-numeric t_s/x_g/y_g/z_g")
            }
            let seq = iseq.flatMap { number(f[$0]) }.map { UInt16(truncatingIfNeeded: Int($0)) } ?? 0
            let idle = iidle.flatMap { number(f[$0]) }.flatMap { $0 >= 0 ? $0 : nil }   // recorder writes -1 = unknown
            trace.samples.append(IMUSample(t: t, x: x, y: y, z: z, seq: seq))
            trace.hidIdleMs.append(idle)
            trace.lagMs.append(ilag.flatMap { number(f[$0]) } ?? 0)
        }
        return trace
    }

    // MARK: Stats

    public var duration: Double {
        guard let a = samples.first, let b = samples.last else { return 0 }
        return b.t - a.t
    }

    /// Mean sample rate in Hz (0 for fewer than 2 samples).
    public var rateHz: Double { samples.count > 1 && duration > 0 ? Double(samples.count - 1) / duration : 0 }

    /// Sequence-counter gaps (dropped reports). The step (interval/1250 µs: 1 at 800 Hz, 8 at 100 Hz) is the
    /// most common delta in the file. 0 when the file has no seq column.
    public var seqGaps: Int {
        guard hasSeq, samples.count > 2 else { return 0 }
        var counts: [UInt16: Int] = [:]
        for i in 1..<min(samples.count, 2001) { counts[samples[i].seq &- samples[i - 1].seq, default: 0] += 1 }
        let step = counts.max { $0.value < $1.value }!.key
        var gaps = 0
        for i in 1..<samples.count where samples[i].seq &- samples[i - 1].seq != step { gaps += 1 }
        return gaps
    }

    /// Largest time step between consecutive samples, s.
    public var maxDT: Double {
        guard samples.count > 1 else { return 0 }
        var m = 0.0
        for i in 1..<samples.count { m = max(m, samples[i].t - samples[i - 1].t) }
        return m
    }

    // MARK: Parsing helpers

    private static func fields(_ line: Data) -> [Data] {
        line.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false)
    }

    private static func number(_ field: Data) -> Double? {
        // strtod on a small stack buffer: much faster than String round trips for ~500k-line files.
        let n = field.count
        guard n > 0, n < 63 else { return n == 0 ? nil : Double(String(decoding: field, as: UTF8.self).trimmingCharacters(in: .whitespaces)) }
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 64) { buf -> Double? in
            var i = 0
            for b in field { buf[i] = CChar(bitPattern: b); i += 1 }
            buf[i] = 0
            var end: UnsafeMutablePointer<CChar>?
            let v = strtod(buf.baseAddress!, &end)
            guard let end, end != buf.baseAddress! else { return nil }
            // Allow trailing whitespace / CR only.
            var p = end
            while p.pointee == 0x20 || p.pointee == 0x0D { p += 1 }
            return p.pointee == 0 && v.isFinite ? v : nil
        }
    }
}

// MARK: - Replay

/// One detector event from a replayed trace, with the decision the app would have made (gate, then cooldown).
public struct ReplayEvent: Sendable, Equatable {
    public var event: ImpactEvent
    /// Seconds between the last HID input and the trigger (negative: input came after it); nil if unknown.
    public var secondsSinceHIDInput: Double?
    /// accept = the app would play a sound; reject("typing" / "own playback" / "cooldown") otherwise.
    public var decision: GateDecision
}

public enum TraceReplay {
    /// Runs `trace` through a fresh ImpactDetector, the gate and a Cooldown, in the order SlapPipeline uses,
    /// so accepted events are the ones the app would play. `cooldown` defaults to the app's default setting;
    /// 0 disables it. The typing context comes from the trace's hid_idle_ms column; own-playback gating is
    /// off (the recorder plays nothing).
    ///
    /// slap-recorder samples HIDIdleTime at 50 Hz and repeats the value on every row until the next read,
    /// so only the first row of each read (where the value changes) dates the last input well: arrival −
    /// idle there is at most one report interval late, while later rows of the same read would put it up
    /// to 20 ms late and make the typing gate stricter than the app's.
    public static func run(_ trace: RecorderTrace, config: DetectorConfig, gate: ImpactGate = ImpactGate(),
                           cooldown: Double = AppSettings().cooldown) -> [ReplayEvent] {
        let detector = ImpactDetector(config: config)
        var cool = Cooldown(interval: cooldown)
        var lastInput: Double?
        var prevIdle: Double?
        var out: [ReplayEvent] = []
        func record(_ e: ImpactEvent) {
            let since = lastInput.map { e.time - $0 }
            let ctx = DetectorContext(secondsSinceHIDInput: since, ownPlaybackActive: false)
            var decision = gate.evaluate(e, context: ctx, detector: config)
            if decision.isAccepted, !cool.tryFire(at: e.time) { decision = .reject("cooldown") }
            out.append(ReplayEvent(event: e, secondsSinceHIDInput: since, decision: decision))
        }
        for i in trace.samples.indices {
            let s = trace.samples[i]
            let idle = trace.hidIdleMs[i]
            if let idle, idle != prevIdle {
                let input = s.t + trace.lagMs[i] / 1000 - idle / 1000
                lastInput = max(lastInput ?? input, input)
            }
            prevIdle = idle
            if let e = detector.process(s) { record(e) }
        }
        if let e = detector.flush() { record(e) }
        return out
    }
}
