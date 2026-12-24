// slapper-replay — replay slap-recorder CSV traces through the detectors + ImpactGate (threshold tuning).
//
//   slapper-replay [--engine jerk|vote|both] [--preset NAME]... [--slider S]... [--custom AMP,JERK,HARD]
//                  [--cooldown S] [--json] [--quiet] FILE.csv...
//
//   --engine E      jerk (default, the M1 ImpactDetector), vote (VotingImpactDetector) or both. With both, every
//                   setting runs on the two engines and each file gets a trigger comparison (≤ 50 ms = same hit).
//   --preset NAME   only this preset (veryHigh, high, medium, low, veryLow); repeatable. Default: all five
//                   (unless --slider is given). For the vote engine a preset means its slider position.
//   --slider S      a sensitivity slider position 0...1 (SensitivityScale, as in the app); repeatable.
//   --custom A,J,H  also run a "custom" jerk detector: ampThreshold g, jerkThreshold g/s, hardThreshold g.
//   --cooldown S    seconds between reactions, as the app's cooldown setting (default 1.0; 0 = off).
//   --json          one JSON document on stdout instead of the text report.
//   --quiet         only the summary table.
//
// Columns are named after the setting ("high", "s0.30", "custom"); when the vote engine is included they carry
// the engine ("jerk:high", "vote:high").
//
// Input: CSVs written by probe-kit/accel/slap-recorder (t_s,seq,x_g,y_g,z_g,temp_c,lin_g,jerk_gps,
// hid_idle_ms,lag_ms). Each file is labelled by its name; the class is the name without the recorder's
// _yyyyMMdd-HHmmss stamp, and known classes (probe-kit/accel/README.md) carry the number of hits they
// should produce (0 for rest/typing/trackpad/table/lid/carry, 10 for taps and slaps, 5 for mixed).
//
// Each event goes through the default GateConfig and then the cooldown, in the app's order, so "accepted"
// means "the app would play a sound". The typing context comes from hid_idle_ms (the time of the last HID
// input relative to the trigger); own-playback gating is off because the recorder plays nothing.
// The detectors recompute lin/jerk from x/y/z; the recorder's lin_g/jerk_gps columns are ignored.
import Foundation
import SlapCore

setvbuf(stdout, nil, _IOLBF, 0)

func die(_ msg: String, _ code: Int32 = 64) -> Never {
    FileHandle.standardError.write(Data("slapper-replay: \(msg)\n".utf8))
    exit(code)
}

let usage = "usage: slapper-replay [--engine jerk|vote|both] [--preset NAME]... [--slider S]... [--custom AMP,JERK,HARD] "
    + "[--cooldown S] [--json] [--quiet] FILE.csv..."

// ------------------------------------------------------------------ arguments
/// A sensitivity setting shared by the engines: an M1 preset, a slider position, or (jerk only) custom thresholds.
enum Setting: Equatable {
    case preset(SensitivityPreset)
    case slider(Double)
    case custom(DetectorConfig)

    var name: String {
        switch self {
        case .preset(let p): p.rawValue
        case .slider(let s): String(format: "s%.2f", s)
        case .custom: "custom"
        }
    }

    var sliderPosition: Double? {
        switch self {
        case .preset(let p): p.sliderPosition
        case .slider(let s): s
        case .custom: nil
        }
    }
}

struct Column {
    var name: String
    var engine: DetectorEngine
    var setting: Setting
    /// What the gate's own-playback rule compares against, and the jerk engine's config.
    var gateConfig: DetectorConfig
    var votingConfig: VotingConfig?

    func makeDetector() -> any ImpactDetecting {
        if let votingConfig { return VotingImpactDetector(config: votingConfig) }
        return ImpactDetector(config: gateConfig)
    }

    var describe: String {
        switch engine {
        case .jerk:
            let c = gateConfig
            let what: String
            switch setting {
            case .preset(let p): what = "jerk preset \(p.rawValue)"
            case .slider(let s): what = "jerk slider \(f(s, "%.2f")) (nearest preset \(SensitivityScale.nearestPreset(slider: s).rawValue))"
            case .custom: what = "jerk custom"
            }
            return "\(what): amp \(f(c.ampThreshold, "%.3f")) g, jerk \(f(c.jerkThreshold, "%.1f")) g/s, hard \(f(c.hardThreshold, "%.2f")) g"
        case .vote:
            let v = votingConfig ?? VotingConfig()
            let pos = setting.sliderPosition.map { f($0, "%.2f") } ?? "?"
            return "vote slider \(pos): min amplitude \(f(v.minAmplitude, "%.3f")) g, \(v.votesNeeded) of 4 votes"
        }
    }
}

var engines: [DetectorEngine] = [.jerk]
var presets: [SensitivityPreset] = []
var sliders: [Double] = []
var custom: DetectorConfig?
var cooldown = SlapModeSettings().cooldown
var json = false
var quiet = false
var files: [String] = []
var argv = Array(CommandLine.arguments.dropFirst())
while !argv.isEmpty {
    let a = argv.removeFirst()
    switch a {
    case "--engine":
        guard let v = argv.first else { die("--engine needs jerk, vote or both\n\(usage)") }
        argv.removeFirst()
        switch v.lowercased() {
        case "jerk": engines = [.jerk]
        case "vote": engines = [.vote]
        case "both": engines = [.jerk, .vote]
        default: die("unknown engine \(v) (use jerk, vote or both)")
        }
    case "--preset":
        guard let v = argv.first else { die("--preset needs a value\n\(usage)") }
        argv.removeFirst()
        guard let p = SensitivityPreset.allCases.first(where: { $0.rawValue.lowercased() == v.lowercased() }) else {
            die("unknown preset \(v) (use \(SensitivityPreset.allCases.map(\.rawValue).joined(separator: ", ")))")
        }
        if !presets.contains(p) { presets.append(p) }
    case "--slider":
        guard let v = argv.first else { die("--slider needs a position 0...1\n\(usage)") }
        argv.removeFirst()
        guard let s = Double(v), s.isFinite, SensitivityScale.range.contains(s) else {
            die("--slider expects a position 0...1, e.g. 0.25")
        }
        if !sliders.contains(s) { sliders.append(s) }
    case "--custom":
        guard let v = argv.first else { die("--custom needs AMP,JERK,HARD\n\(usage)") }
        argv.removeFirst()
        let n = v.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard n.count == 3, n.allSatisfy({ $0 > 0 }) else { die("--custom expects three positive numbers, e.g. 0.3,25,0.8") }
        custom = DetectorConfig(ampThreshold: n[0], jerkThreshold: n[1], hardThreshold: n[2])
    case "--cooldown":
        guard let v = argv.first else { die("--cooldown needs seconds\n\(usage)") }
        argv.removeFirst()
        guard let c = Double(v), c.isFinite, c >= 0, c <= 10 else { die("--cooldown expects 0...10 seconds, e.g. 1.0") }
        cooldown = c
    case "--json": json = true
    case "--quiet", "-q": quiet = true
    case "-h", "--help":
        print(usage)
        exit(0)
    default:
        if a.hasPrefix("-") && a != "-" { die("unknown option \(a)\n\(usage)") }
        files.append(a)
    }
}
guard !files.isEmpty else { die("no input files\n\(usage)") }
if custom != nil && !engines.contains(.jerk) { die("--custom sets jerk thresholds; use it with --engine jerk or both") }

func f(_ v: Double, _ fmt: String) -> String { String(format: fmt, v) }
func pad(_ s: String, _ w: Int, left: Bool = false) -> String {
    let n = s.count
    guard n < w else { return s }
    return left ? String(repeating: " ", count: w - n) + s : s + String(repeating: " ", count: w - n)
}

var settings: [Setting] = presets.map { .preset($0) } + sliders.map { .slider($0) }
if settings.isEmpty { settings = SensitivityPreset.allCases.map { .preset($0) } }
let tagged = engines.contains(.vote)
var columns: [Column] = []
for engine in engines {
    for s in settings {
        let pos = s.sliderPosition ?? SlapModeSettings().sensitivity
        let gateConfig: DetectorConfig
        if case .preset(let p) = s { gateConfig = .preset(p) } else { gateConfig = SensitivityScale.detectorConfig(slider: pos) }
        let name = tagged ? "\(engine.rawValue):\(s.name)" : s.name
        switch engine {
        case .jerk:
            columns.append(Column(name: name, engine: .jerk, setting: s, gateConfig: gateConfig, votingConfig: nil))
        case .vote:
            // The own-playback rule (off here) would compare against the vote threshold.
            let v = SensitivityScale.votingConfig(slider: pos)
            var g = gateConfig
            g.ampThreshold = v.minAmplitude
            columns.append(Column(name: name, engine: .vote, setting: s, gateConfig: g, votingConfig: v))
        }
    }
    if engine == .jerk, let custom {
        columns.append(Column(name: tagged ? "jerk:custom" : "custom", engine: .jerk, setting: .custom(custom),
                              gateConfig: custom, votingConfig: nil))
    }
}
/// Settings that run on both engines (the comparison pairs), in column order.
let paired: [Setting] = engines.count == 2 ? settings : []

// ------------------------------------------------------------------ classes
/// Expected number of accepted hits per recording class (probe-kit/accel/README.md protocol).
let expectedHits: [String: Int] = [
    "rest": 0, "typing_normal": 0, "typing_hard": 0, "trackpad_click": 0, "table_knock": 0,
    "lid_open_close": 0, "carry": 0,
    "palm_tap": 10, "lid_slap_light": 10, "lid_slap_hard": 10, "side_slap": 10,
    "mixed": 5,
]

func labelOf(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent
    return name.lowercased().hasSuffix(".csv") ? String(name.dropLast(4)) : name
}

func classOf(_ label: String) -> String {
    guard let r = label.range(of: #"_\d{8}-\d{6}$"#, options: .regularExpression) else { return label }
    return String(label[..<r.lowerBound])
}

/// Expected hits for a class: exact match, or the longest known class followed by "_" or a digit
/// ("lid_slap_hard_2" and "rest2" count as lid_slap_hard / rest).
func expectation(_ cls: String) -> Int? {
    let c = cls.lowercased()
    if let n = expectedHits[c] { return n }
    let match = expectedHits.keys.filter { k in
        c.hasPrefix(k) && (c.dropFirst(k.count).first.map { $0 == "_" || $0.isNumber } ?? false)
    }.max { $0.count < $1.count }
    return match.flatMap { expectedHits[$0] }
}

// ------------------------------------------------------------------ replay
struct JSONEvent: Encodable {
    var t: Double
    var peakG: Double
    var peakJerk: Double
    var tier: String
    var intensity: Double
    var hidSinceMs: Double?
    var gate: String
    /// Vote engine: the families that voted, e.g. "SCKM" (S STA/LTA, C CUSUM, K kurtosis, M peak/MAD; "-" = no vote).
    var votes: String?
}

struct JSONResult: Encodable {
    var engine: String
    var accepted: Int
    var rejected: Int
    /// Accepted events less than `doubleWindow` after the previous accepted one (one hit counted twice).
    var doubles: Int
    var events: [JSONEvent]
}

/// Jerk vs vote triggers of one setting in one file (all detector events, before gate and cooldown).
struct JSONComparison: Encodable {
    var jerk: Int
    var vote: Int
    /// Triggers ≤ `sameHitWindow` apart.
    var same: Int
    var jerkOnly: Int
    var voteOnly: Int
    var meanDtMs: Double
    var jerkAccepted: Int
    var voteAccepted: Int
}

/// Recording protocol: hits are ~2 s apart, so two accepted events closer than this are one hit counted twice.
let doubleWindow = 1.0
/// Engine comparison: triggers this close (s) are the same hit.
let sameHitWindow = 0.05

struct JSONFile: Encodable {
    var file: String
    var label: String
    var `class`: String
    var expect: Int?
    var samples: Int
    var duration: Double
    var rateHz: Double
    var seqGaps: Int
    var maxGapMs: Double
    var hidIdleKnown: Double
    var results: [String: JSONResult]
    var comparisons: [String: JSONComparison]?
}

struct JSONReport: Encodable {
    /// Column names (kept under the M1 key).
    var presets: [String]
    var engines: [String]
    var columns: [String: String]
    var cooldown: Double
    var gate: String
    var files: [JSONFile]
    var errors: [String: String]
}

func voteString(_ v: [Bool]?) -> String? {
    guard let v else { return nil }
    return zip("SCKM", v).map { $1 ? String($0) : "-" }.joined()
}

var report = JSONReport(presets: columns.map(\.name), engines: engines.map(\.rawValue),
                        columns: Dictionary(uniqueKeysWithValues: columns.map { ($0.name, $0.describe) }),
                        cooldown: cooldown,
                        gate: "default GateConfig (typing: hid input within 80 ms of the trigger and peak < 0.5 g), "
                            + "then cooldown \(f(cooldown, "%.2f")) s; own-playback off",
                        files: [], errors: [:])

if !json && !quiet {
    print("columns:")
    for c in columns { print("   \(pad(c.name, 14)) \(c.describe)") }
}

for path in files {
    let trace: RecorderTrace
    do {
        trace = try RecorderTrace.load(contentsOf: URL(fileURLWithPath: path))
    } catch let e as TraceError {
        report.errors[path] = e.description
        if !json && !quiet { print("== \(path)\n   ERROR: \(e.description)") }
        continue
    } catch {
        report.errors[path] = error.localizedDescription
        if !json && !quiet { print("== \(path)\n   ERROR: \(error.localizedDescription)") }
        continue
    }
    let label = labelOf(path)
    let cls = classOf(label)
    let known = trace.hidIdleMs.isEmpty ? 0 : Double(trace.hidIdleMs.lazy.filter { $0 != nil }.count) / Double(trace.hidIdleMs.count)
    var entry = JSONFile(file: path, label: label, class: cls, expect: expectation(cls), samples: trace.samples.count,
                         duration: trace.duration, rateHz: trace.rateHz, seqGaps: trace.seqGaps,
                         maxGapMs: trace.maxDT * 1000, hidIdleKnown: known, results: [:],
                         comparisons: paired.isEmpty ? nil : [:])
    let t0 = trace.samples.first?.t ?? 0
    if !json && !quiet {
        print("== \(path)")
        print("   \(trace.samples.count) samples, \(f(trace.duration, "%.2f")) s, \(f(trace.rateHz, "%.1f")) Hz, seq gaps \(trace.seqGaps), "
              + "max dt \(f(trace.maxDT * 1000, "%.1f")) ms, hid_idle known \(f(known * 100, "%.0f")) %, "
              + "class \(cls)\(entry.expect.map { " (expect \($0) hits)" } ?? "")")
        if engines.contains(.jerk) && trace.rateHz > 0 && abs(trace.rateHz - 800) > 80 {
            print("   note: jerk thresholds assume ~800 Hz; this file is \(f(trace.rateHz, "%.0f")) Hz (vote windows are in seconds)")
        }
    }
    var raw: [String: [DetectorReplayEvent]] = [:]
    for c in columns {
        let events = DetectorReplay.run(trace, detector: c.makeDetector(), gateDetector: c.gateConfig, cooldown: cooldown)
        raw[c.name] = events
        let acc = events.filter { $0.replay.decision.isAccepted }.count
        var doubles = 0
        var lastAccepted: Double?
        for e in events where e.replay.decision.isAccepted {
            if let p = lastAccepted, e.replay.event.time - p < doubleWindow { doubles += 1 }
            lastAccepted = e.replay.event.time
        }
        let js = events.map { d in
            let r = d.replay
            return JSONEvent(t: r.event.time - t0, peakG: r.event.peakG, peakJerk: r.event.peakJerk, tier: r.event.tier.rawValue,
                             intensity: r.event.intensity, hidSinceMs: r.secondsSinceHIDInput.map { $0 * 1000 },
                             gate: r.decision.label, votes: voteString(d.votes))
        }
        entry.results[c.name] = JSONResult(engine: c.engine.rawValue, accepted: acc, rejected: events.count - acc,
                                           doubles: doubles, events: js)
        guard !json && !quiet else { continue }
        var reasons: [String: Int] = [:]
        for e in events { if case .reject(let why) = e.replay.decision { reasons[why, default: 0] += 1 } }
        let why = reasons.isEmpty ? "" : " (" + reasons.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ") + ")"
        print("   [\(c.name)] \(events.count) event\(events.count == 1 ? "" : "s"): \(acc) accepted"
              + (doubles > 0 ? " (\(doubles) double)" : "") + ", \(events.count - acc) rejected\(why)")
        if events.isEmpty { continue }
        let voteHeader = c.engine == .vote ? "  votes" : ""
        print("        t (s)   peak g   jerk g/s  tier    int  hid ms\(voteHeader)  gate")
        for e in js {
            let hid = e.hidSinceMs.map { f($0, "%.0f") } ?? "-"
            print("     " + pad(f(e.t, "%8.3f"), 8, left: true) + "  " + pad(f(e.peakG, "%.3f"), 7, left: true)
                  + "  " + pad(f(e.peakJerk, "%.0f"), 9, left: true) + "  " + pad(e.tier, 5) + "  " + f(e.intensity, "%.2f")
                  + "  " + pad(hid, 6, left: true) + (e.votes.map { "   " + $0 } ?? "") + "  " + e.gate)
        }
    }
    for s in paired {
        let jn = "jerk:\(s.name)", vn = "vote:\(s.name)"
        let je = raw[jn] ?? [], ve = raw[vn] ?? []
        let cmp = DetectorReplay.compare(je.map(\.replay.event.time), ve.map(\.replay.event.time), tolerance: sameHitWindow)
        let jc = JSONComparison(jerk: je.count, vote: ve.count, same: cmp.matched.count, jerkOnly: cmp.onlyA.count,
                                voteOnly: cmp.onlyB.count, meanDtMs: cmp.meanAbsDT * 1000,
                                jerkAccepted: je.filter { $0.replay.decision.isAccepted }.count,
                                voteAccepted: ve.filter { $0.replay.decision.isAccepted }.count)
        entry.comparisons?[s.name] = jc
        guard !json && !quiet else { continue }
        print("   [compare \(s.name)] triggers jerk \(jc.jerk) / vote \(jc.vote): \(jc.same) same hit (≤ \(Int(sameHitWindow * 1000)) ms"
              + (jc.same > 0 ? ", mean Δt \(f(jc.meanDtMs, "%.1f")) ms" : "") + "), \(jc.jerkOnly) jerk only, \(jc.voteOnly) vote only; "
              + "accepted jerk \(jc.jerkAccepted) / vote \(jc.voteAccepted)")
        for i in cmp.onlyA { print("        jerk only at " + f(je[i].replay.event.time - t0, "%.3f") + " s, peak " + f(je[i].replay.event.peakG, "%.3f") + " g") }
        for i in cmp.onlyB { print("        vote only at " + f(ve[i].replay.event.time - t0, "%.3f") + " s, peak " + f(ve[i].replay.event.peakG, "%.3f") + " g") }
    }
    report.files.append(entry)
}

// ------------------------------------------------------------------ output
if json {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try enc.encode(report)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(report.errors.isEmpty ? 0 : 1)
}

let labelWidth = max(28, report.files.map(\.label.count).max() ?? 0)
let colWidth = max(10, columns.map(\.name.count).max()! + 2)
print("")
print("summary: accepted/rejected events per file and detector (accepted = the app would play: gate, then cooldown "
      + "\(f(cooldown, "%.2f")) s; expect = hits the class should give)")
print(pad("file", labelWidth) + "  expect  " + columns.map { pad($0.name, colWidth) }.joined())
for file in report.files {
    let cells = columns.map { c -> String in
        let r = file.results[c.name]!
        return pad("\(r.accepted)/\(r.rejected)", colWidth)
    }
    print(pad(file.label, labelWidth) + "  " + pad(file.expect.map(String.init) ?? "?", 6, left: true) + "  " + cells.joined())
}
// Scores per detector: accepted events in should-be-silent files; in hit files, hits found (doubles excluded,
// at most `expect` per file) and extra triggers (doubles plus anything beyond `expect`), reported separately
// so an extra trigger can never make up for a missed hit.
let silent = report.files.filter { $0.expect == 0 }
let hitFiles = report.files.filter { ($0.expect ?? 0) > 0 }
if !silent.isEmpty || !hitFiles.isEmpty {
    print(String(repeating: "-", count: labelWidth + 10 + colWidth * columns.count))
    if !silent.isEmpty {
        let fp = columns.map { c in pad("\(silent.reduce(0) { $0 + $1.results[c.name]!.accepted })", colWidth) }
        print(pad("false positives (expect 0)", labelWidth) + "          " + fp.joined())
    }
    if !hitFiles.isEmpty {
        let want = hitFiles.reduce(0) { $0 + ($1.expect ?? 0) }
        func hits(_ r: JSONResult, _ expect: Int) -> Int { min(r.accepted - r.doubles, expect) }
        func extra(_ r: JSONResult, _ expect: Int) -> Int { r.doubles + max(0, r.accepted - r.doubles - expect) }
        let found = columns.map { c in
            pad("\(hitFiles.reduce(0) { $0 + hits($1.results[c.name]!, $1.expect ?? 0) })/\(want)", colWidth)
        }
        let over = columns.map { c in
            pad("\(hitFiles.reduce(0) { $0 + extra($1.results[c.name]!, $1.expect ?? 0) })", colWidth)
        }
        print(pad("hits (expect > 0)", labelWidth) + "          " + found.joined())
        print(pad("extra triggers (expect > 0)", labelWidth) + "          " + over.joined())
    }
}
if !paired.isEmpty && !report.files.isEmpty {
    let w = max(16, paired.map(\.name.count).max()! + 8)
    print("")
    print("engine comparison: detector triggers per file, same/jerk-only/vote-only (same hit = ≤ \(Int(sameHitWindow * 1000)) ms apart; "
          + "before gate and cooldown)")
    print(pad("file", labelWidth) + "  expect  " + paired.map { pad($0.name, w) }.joined())
    var totals = Array(repeating: (0, 0, 0), count: paired.count)
    for file in report.files {
        let cells = paired.enumerated().map { k, s -> String in
            let c = file.comparisons![s.name]!
            totals[k].0 += c.same; totals[k].1 += c.jerkOnly; totals[k].2 += c.voteOnly
            return pad("\(c.same)/\(c.jerkOnly)/\(c.voteOnly)", w)
        }
        print(pad(file.label, labelWidth) + "  " + pad(file.expect.map(String.init) ?? "?", 6, left: true) + "  " + cells.joined())
    }
    print(String(repeating: "-", count: labelWidth + 10 + w * paired.count))
    print(pad("total", labelWidth) + "          " + totals.map { pad("\($0.0)/\($0.1)/\($0.2)", w) }.joined())
}
if !report.errors.isEmpty {
    print("\n\(report.errors.count) file(s) could not be read:")
    for (k, v) in report.errors.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v)") }
}
exit(report.errors.isEmpty ? 0 : 1)
