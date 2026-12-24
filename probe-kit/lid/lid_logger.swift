// lid_logger.swift - lid angle and clamshell logger.
//
// Logs, with monotonic timestamps, to one CSV:
//   * las angle (Feature report 1 = whole degrees, Feature report 7 = 0.01 deg) polled at --hz (default 100)
//   * las unsolicited input reports (IOHIDManager input-report callback)
//   * kIOPMMessageClamshellStateChange (0xE0034100) bits, IORegisterForSystemPower messages
//   * AppleClamshellState / AppleClamshellCausesSleep / "System Capabilities" polled at 20 Hz (edges only)
//   * NSWorkspace willSleep / didWake / screensDidSleep / screensDidWake, screen-configuration changes
//   * optional test tone (--tone, default OFF) and its render progress (to see when audio IO stops)
//   * markers: type a line + Enter in the terminal while it runs (e.g. "slow close 1")
// At exit (duration elapsed, Ctrl-C or SIGTERM) prints and saves a summary: update rate, quantization,
// angle at each clamshell edge, GetReport latency, power/workspace event timeline.
//
// Read-only with respect to the system: no IORegistry writes, no pmset, no sleep requests.
// It acks CanSystemSleep/WillSleep immediately (or after --hold-sleep-ms, capped at 2000 ms).
//
// Build: see build.sh  (swiftc -O -swift-version 5 -parse-as-library LASCommon.swift lid_logger.swift -o lid_logger)

import Foundation
import AppKit
import AVFoundation
import IOKit
import IOKit.hid
import IOKit.pwr_mgt

// MARK: - Options

struct Options {
    var duration = 300.0          // s, hard stop (max 7200)
    var hz = 100.0                // las poll rate
    var hires = true              // also poll report 7 (0.01 deg)
    var out: String? = nil        // CSV path
    var changesOnly = false       // log only las samples whose value changed
    var quiet = false
    var holdSleepMs = 0           // delay the WillSleep ack (cap 2000)
    // tone (default OFF)
    var tone = false
    var toneAt = "angle"          // angle | clamshell | willsleep
    var toneAngle = 20.0          // close trigger angle (deg), crossing downward
    var toneOpenAngle: Double? = nil  // optional open trigger angle (deg), crossing upward after being closed
    var toneVolume: Float = 0.5   // mainMixer outputVolume 0..1
    var toneFreq = 880.0
    var toneMs = 1500.0
    var toneEngineAlways = false  // keep AVAudioEngine running all the time (default: start when the lid is closing)
    var toneTestNow = false       // play one tone right at start (engine check)

    static func usage() -> String {
        """
        lid_logger [options]
          --duration SEC        stop after SEC seconds (default 300, max 7200)
          --hz N                las poll rate (default 100)
          --no-hires            do not poll report 7 (0.01 deg)
          --out PATH            CSV path (default logs/lid_<date>.csv next to the binary)
          --changes-only        log las samples only when a value changes
          --quiet               no live status line
          --hold-sleep-ms MS    delay the kIOMessageSystemWillSleep ack (default 0, cap 2000)
          --tone                enable test tone (default OFF)
          --tone-at MODE        angle (default) | clamshell | willsleep
          --tone-angle DEG      close trigger: angle crosses below DEG (default 20)
          --tone-open-angle DEG also play when the lid opens past DEG after being closed (default off)
          --tone-volume V       0..1 mixer volume (default 0.5)
          --tone-freq HZ        default 880
          --tone-ms MS          tone length (default 1500)
          --tone-engine-always  keep the audio engine running (default: start it when the lid is closing)
          --tone-test-now       play one tone at start (engine check)
        Type a line + Enter while running to insert a marker row.
        """
    }

    static func parse(_ a: [String]) -> Options {
        var o = Options(); var i = 1
        func val() -> String { i += 1; guard i < a.count else { print(usage()); exit(2) }; return a[i] }
        while i < a.count {
            switch a[i] {
            case "--duration": o.duration = min(7200, max(1, Double(val()) ?? 300))
            case "--hz": o.hz = min(500, max(1, Double(val()) ?? 100))
            case "--no-hires": o.hires = false
            case "--out": o.out = val()
            case "--changes-only": o.changesOnly = true
            case "--quiet": o.quiet = true
            case "--hold-sleep-ms": o.holdSleepMs = min(2000, max(0, Int(val()) ?? 0))
            case "--tone": o.tone = true
            case "--tone-at": o.toneAt = val()
            case "--tone-angle": o.toneAngle = Double(val()) ?? 20
            case "--tone-open-angle": o.toneOpenAngle = Double(val())
            case "--tone-volume": o.toneVolume = min(1, max(0, Float(val()) ?? 0.5))
            case "--tone-freq": o.toneFreq = Double(val()) ?? 880
            case "--tone-ms": o.toneMs = min(5000, max(50, Double(val()) ?? 1500))
            case "--tone-engine-always": o.toneEngineAlways = true
            case "--tone-test-now": o.toneTestNow = true
            case "-h", "--help": print(usage()); exit(0)
            default: print("unknown option \(a[i])\n" + usage()); exit(2)
            }
            i += 1
        }
        if !["angle", "clamshell", "willsleep"].contains(o.toneAt) { print("bad --tone-at"); exit(2) }
        return o
    }
}

// MARK: - CSV log

final class CSVLog {
    let q = DispatchQueue(label: "csv")
    let path: String
    private var fh: FileHandle?
    private var buf = ""
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; f.timeZone = .current; return f
    }()
    private var flushTimer: DispatchSourceTimer?

    init(path: String) {
        self.path = path
        FileManager.default.createFile(atPath: path, contents: nil)
        fh = FileHandle(forWritingAtPath: path)
        buf = "t_mono_s,t_cont_s,wall,event,angle1,angle7,value,detail\n"
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.flushLocked() }
        t.resume(); flushTimer = t
    }

    static func esc(_ s: String) -> String {
        s.contains(",") || s.contains("\"") || s.contains("\n") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }

    func log(_ event: String, a1: Int? = nil, a7: Double? = nil, value: String = "", detail: String = "") {
        let tm = monoNow(), tc = contNow(), wall = Date()
        q.async {
            self.buf += String(format: "%.6f,%.6f,", tm, tc) + self.iso.string(from: wall) + "," + event + ","
                + (a1.map(String.init) ?? "") + "," + (a7.map { String(format: "%.2f", $0) } ?? "") + ","
                + CSVLog.esc(value) + "," + CSVLog.esc(detail) + "\n"
            if self.buf.utf8.count > 256 * 1024 { self.flushLocked() }
        }
    }
    private func flushLocked() {
        guard !buf.isEmpty, let fh else { return }
        fh.write(buf.data(using: .utf8)!); buf = ""
    }
    func close() { q.sync { flushLocked(); try? fh?.synchronize(); try? fh?.close(); fh = nil; flushTimer?.cancel() } }
}

// MARK: - Shared state

final class Shared {
    private let lock = NSLock()
    private var _a1: Int? = nil, _a7: Double? = nil, _t = 0.0
    func set(_ a1: Int?, _ a7: Double?, _ t: Double) { lock.lock(); _a1 = a1; _a7 = a7; _t = t; lock.unlock() }
    func get() -> (a1: Int?, a7: Double?, t: Double) { lock.lock(); defer { lock.unlock() }; return (_a1, _a7, _t) }
}

struct Sample { let t: Double; let a1: Int?; let a7: Double? }
struct Edge { let t: Double; let source: String; let closed: Bool; let a1: Int?; let a7: Double?; let sampleAge: Double; let minPrior1s: Double? }

// MARK: - Tone

final class Tone {
    let q = DispatchQueue(label: "tone")
    let opt: Options
    let log: CSVLog
    let shared: Shared
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffer: AVAudioPCMBuffer?
    private var idleStop: DispatchWorkItem?
    private var cfgObserver: NSObjectProtocol?
    private(set) var playing = false

    init(opt: Options, log: CSVLog, shared: Shared) {
        self.opt = opt; self.log = log; self.shared = shared
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let n = AVAudioFrameCount(48000 * opt.toneMs / 1000)
        let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        b.frameLength = n
        let ramp = 480.0 // 10 ms fade in/out
        for i in 0..<Int(n) {
            let env = min(1, Double(i) / ramp, Double(Int(n) - 1 - i) / ramp)
            b.floatChannelData![0][i] = Float(0.5 * env * sin(2 * .pi * opt.toneFreq * Double(i) / 48000))
        }
        buffer = b
    }

    /// Starts (or rebuilds) the engine; safe to call often. Runs on q.
    func warmUp(_ why: String) {
        q.async {
            if let e = self.engine, e.isRunning { self.scheduleIdleStop(); return }
            let t0 = monoNow()
            let e = AVAudioEngine(); let p = AVAudioPlayerNode()
            e.attach(p)
            do {
                try e.connectNode(p, to: e.mainMixerNode, format: self.buffer!.format)   // macOS 27 throwing API
                e.mainMixerNode.outputVolume = self.opt.toneVolume
                e.prepare()
                try e.start()
                self.engine = e; self.player = p
                self.log.log("engine_start", value: String(format: "%.1f ms", (monoNow() - t0) * 1000),
                             detail: "why=\(why) volume=\(self.opt.toneVolume)")
                if self.cfgObserver == nil {
                    let me = self
                    self.cfgObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { _ in
                        me.log.log("engine_config_change", detail: "engine stopped itself; will rebuild on next warmUp")
                        me.q.async { me.engine = nil; me.player = nil }
                    }
                }
            } catch {
                self.log.log("engine_start_fail", value: "\(error)", detail: "why=\(why)")
            }
            self.scheduleIdleStop()
        }
    }

    private func scheduleIdleStop() {
        guard !opt.toneEngineAlways else { return }
        idleStop?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.playing, let e = self.engine else { return }
            e.stop(); self.engine = nil; self.player = nil
            self.log.log("engine_stop", detail: "idle 3 s")
        }
        idleStop = w
        q.asyncAfter(deadline: .now() + 3, execute: w)
    }

    /// Plays one tone; `done` is called (on q) when the buffer has been played back or after a cap.
    func play(_ reason: String, done: (() -> Void)? = nil) {
        warmUp("play:\(reason)")
        q.async {
            guard let p = self.player, let e = self.engine, e.isRunning, let b = self.buffer else {
                self.log.log("tone_skip", detail: "engine not running reason=\(reason)"); done?(); return
            }
            let s = self.shared.get()
            self.playing = true
            let renderStart = e.outputNode.lastRenderTime?.sampleTime ?? -1
            self.log.log("tone_start", a1: s.a1, a7: s.a7, value: reason, detail: "renderSampleTime=\(renderStart)")
            var finished = false
            let finish: (String) -> Void = { how in
                if finished { return }; finished = true
                self.playing = false
                let s2 = self.shared.get()
                self.log.log("tone_end", a1: s2.a1, a7: s2.a7, value: how,
                             detail: "renderSampleTime=\(self.engine?.outputNode.lastRenderTime?.sampleTime ?? -1)")
                self.scheduleIdleStop(); done?()
            }
            p.scheduleBuffer(b, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack) { _ in
                self.q.async { finish("dataPlayedBack") }
            }
            do { try p.playAudio() } catch { self.log.log("tone_play_fail", value: "\(error)"); finish("playAudio threw"); return }
            // Render-progress monitor: if sampleTime stops advancing, audio IO was halted (e.g. at clamshell sleep).
            let ticks = Int((self.opt.toneMs + 700) / 20)
            for k in 1...ticks {
                self.q.asyncAfter(deadline: .now() + .milliseconds(20 * k)) {
                    guard let e2 = self.engine else { return }
                    self.log.log("tone_render", value: "\(e2.outputNode.lastRenderTime?.sampleTime ?? -1)",
                                 detail: "running=\(e2.isRunning) playing=\(self.player?.isPlaying ?? false)")
                }
            }
            self.q.asyncAfter(deadline: .now() + .milliseconds(Int(self.opt.toneMs) + 1500)) { finish("timeout(no dataPlayedBack)") }
        }
    }
}

// MARK: - Logger

final class LidLogger {
    let opt: Options
    let log: CSVLog
    let shared = Shared()
    let t0 = monoNow()
    var tone: Tone?

    // las
    let lasQ = DispatchQueue(label: "las.poll", qos: .userInteractive)
    var manager: IOHIDManager?
    var las: LASDevice?
    var timer: DispatchSourceTimer?
    var samples: [Sample] = []
    var latencies1: [Double] = []
    var failCodes: [String: Int] = [:]
    var failStreak = 0
    var inputReports = 0
    var last1: Int? = nil, last7: Double? = nil
    // tone trigger state (lasQ)
    var closeArmed = false, openArmed = false
    var sawClosed = false

    // root domain / power
    let pmQ = DispatchQueue(label: "power")
    var port: IONotificationPortRef?
    var rootPort: io_connect_t = 0
    var sleepNotifier: io_object_t = 0, clamNotifier: io_object_t = 0
    var propTimer: DispatchSourceTimer?
    var lastClosedProp: Bool?, lastCausesProp: Bool?, lastCaps: UInt32?
    var lastClamBit: Bool?
    var edges: [Edge] = []
    var eventCounts: [String: Int] = [:]
    let edgeLock = NSLock()

    var observers: [NSObjectProtocol] = []

    init(opt: Options) {
        self.opt = opt
        let path: String
        if let o = opt.out { path = o } else {
            let dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("logs")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
            path = dir.appendingPathComponent("lid_\(df.string(from: Date())).csv").path
        }
        log = CSVLog(path: path)
    }

    func count(_ k: String) { edgeLock.lock(); eventCounts[k, default: 0] += 1; edgeLock.unlock() }

    // MARK: start

    func start() {
        print("lid_logger -> \(log.path)")
        log.log("start", value: "pid=\(getpid())", detail: CommandLine.arguments.dropFirst().joined(separator: " "))
        let caps = systemCapabilities(), cl = clamshellClosed(), cs = clamshellCausesSleep()
        let bd = !NSRunningApplication.runningApplications(withBundleIdentifier: "pro.betterdisplay.BetterDisplay").isEmpty
            || NSWorkspace.shared.runningApplications.contains { $0.localizedName == "BetterDisplay" }
        log.log("env", value: ProcessInfo.processInfo.operatingSystemVersionString,
                detail: "clamshell=\(cl.map { "\($0)" } ?? "nil") causesSleep=\(cs.map { "\($0)" } ?? "nil") caps=\(capsString(caps)) betterDisplayRunning=\(bd) listenAccess=\(listenAccessString())")
        logScreens("start")
        lastClosedProp = cl; lastCausesProp = cs; lastCaps = caps; lastClamBit = cl
        print("  AppleClamshellState=\(cl.map { "\($0)" } ?? "nil") CausesSleep=\(cs.map { "\($0)" } ?? "nil") caps=\(capsString(caps)) BetterDisplay running=\(bd)")
        if cs == false { print("  NOTE: AppleClamshellCausesSleep = No -> closing the lid will NOT sleep this Mac in the current setup") }

        if opt.tone {
            tone = Tone(opt: opt, log: log, shared: shared)
            if opt.toneEngineAlways { tone!.warmUp("always") }
            print("  TONE ENABLED: at=\(opt.toneAt) angle=\(opt.toneAngle) open=\(opt.toneOpenAngle.map { "\($0)" } ?? "off") volume=\(opt.toneVolume)")
        }
        startLAS()
        startPower()
        startPropPoll()
        startWorkspace()
        startStdinMarkers()
        if opt.toneTestNow { tone?.play("test-now") }
        if !opt.quiet { startStatusLine() }
    }

    func logScreens(_ why: String) {
        let names = NSScreen.screens.map { s -> String in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return "\(s.localizedName)#\(id)\(CGDisplayIsBuiltin(id) != 0 ? "(builtin)" : "") \(Int(s.frame.width))x\(Int(s.frame.height))"
        }
        log.log("screens", value: "\(NSScreen.screens.count)", detail: "\(why): " + names.joined(separator: " | "))
    }

    // MARK: las

    func openLAS() -> Bool {
        let (mgr, dev) = openLASviaManager(verbose: false)
        manager = mgr; las = dev
        guard dev != nil else { log.log("las_open_fail"); return false }
        // unsolicited input reports (observed ~1 Hz at rest on Mac17,3 / macOS 27.0.1)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportCallback(mgr, { ctx, result, _, type, id, report, len in
            let me = Unmanaged<LidLogger>.fromOpaque(ctx!).takeUnretainedValue()
            me.inputReports += 1
            let bytes = (0..<len).map { report[$0] }
            let a1 = id == 1 ? LASReport.angle1(bytes, len) : nil
            me.log.log("las_input", a1: a1, value: "id=\(id) len=\(len)", detail: "ret=\(hexIOReturn(result)) [\(hexBytes(bytes))]")
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        log.log("las_open", detail: "IOHIDManager Primary 0x20/0x8A, kIOHIDOptionsTypeNone")
        return true
    }

    func startLAS() {
        guard openLAS() else { print("  las NOT available"); return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: lasQ)
        t.schedule(deadline: .now(), repeating: .nanoseconds(Int(1e9 / opt.hz)), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in self?.pollOnce() }
        t.resume(); timer = t
    }

    func pollOnce() {
        guard let l = las else { return }
        let r1 = l.get(kIOHIDReportTypeFeature, 1)
        var a1: Int? = nil, a7: Double? = nil
        if r1.ret == kIOReturnSuccess { a1 = LASReport.angle1(r1.bytes, r1.len); latencies1.append(r1.ns / 1000) }
        else { failCodes[hexIOReturn(r1.ret), default: 0] += 1 }
        if opt.hires {
            let r7 = l.get(kIOHIDReportTypeFeature, 7)
            if r7.ret == kIOReturnSuccess { a7 = LASReport.angle7(r7.bytes, r7.len) }
        }
        let t = monoNow() - t0
        if a1 == nil {
            failStreak += 1
            if failStreak == 1 { log.log("las_fail", value: hexIOReturn(r1.ret), detail: ioReturnName(r1.ret)) }
            if failStreak % Int(2 * opt.hz) == 0 {     // 2 s of failures (e.g. after wake): re-match the device
                log.log("las_reopen", value: "\(failStreak)")
                if let m = manager { IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue); IOHIDManagerClose(m, 0) }
                _ = openLAS()
            }
            return
        }
        if failStreak > 0 { log.log("las_recovered", a1: a1, a7: a7, value: "after \(failStreak) failures"); failStreak = 0 }
        samples.append(Sample(t: t, a1: a1, a7: a7))
        shared.set(a1, a7, t)
        let changed = a1 != last1 || a7 != last7
        if !opt.changesOnly || changed { log.log("las", a1: a1, a7: a7, value: String(format: "%.0f", r1.ns / 1000)) }
        last1 = a1; last7 = a7
        toneTrigger(a: a7 ?? Double(a1!))
    }

    func toneTrigger(a: Double) {
        guard let tone else { return }
        if a <= 3 { sawClosed = true }
        if opt.toneAt == "angle" {
            if !closeArmed && a >= opt.toneAngle + 10 { closeArmed = true; log.log("tone_armed", a7: a) }
            if closeArmed && !opt.toneEngineAlways && a < min(opt.toneAngle + 40, 85) { tone.warmUp("closing a=\(Int(a))") }
            if closeArmed && a <= opt.toneAngle { closeArmed = false; tone.play(String(format: "close@angle %.2f", a)) }
        } else if !opt.toneEngineAlways && a < 60 {
            tone.warmUp("closing a=\(Int(a))")
        }
        if let oa = opt.toneOpenAngle {
            if sawClosed && a <= 3 { openArmed = true }
            if openArmed && a >= oa { openArmed = false; sawClosed = false; tone.play(String(format: "open@angle %.2f", a)) }
        }
    }

    // MARK: power + clamshell

    func startPower() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &port, { ref, _, msg, arg in
            Unmanaged<LidLogger>.fromOpaque(ref!).takeUnretainedValue().onPower(msg, arg)
        }, &sleepNotifier)
        guard rootPort != 0, let port else { log.log("power_register_fail"); print("  IORegisterForSystemPower FAILED"); return }
        IONotificationPortSetDispatchQueue(port, pmQ)
        let root = rootDomain()
        let kr = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { ref, _, msg, arg in
            Unmanaged<LidLogger>.fromOpaque(ref!).takeUnretainedValue().onInterest(msg, arg)
        }, refcon, &clamNotifier)
        IOObjectRelease(root)
        log.log("power_registered", value: String(format: "rootPort=0x%x", rootPort), detail: "interest kr=\(hexKern(kr))")
    }

    func onPower(_ msg: natural_t, _ arg: UnsafeMutableRawPointer?) {
        let s = shared.get(), id = Int(bitPattern: arg)
        count(PMMsg.name(msg))
        log.log("power", a1: s.a1, a7: s.a7, value: PMMsg.name(msg),
                detail: String(format: "msg=0x%08X arg=0x%lx caps=%@ clamshell=%@ sampleAge=%.3f", msg, id,
                               capsString(systemCapabilities()), "\(clamshellClosed().map { "\($0)" } ?? "nil")", monoNow() - t0 - s.t))
        switch msg {
        case PMMsg.canSystemSleep:
            let r = IOAllowPowerChange(rootPort, id); log.log("power_ack", value: "CanSystemSleep", detail: "kr=\(hexKern(r))")
        case PMMsg.systemWillSleep:
            var hold = opt.holdSleepMs
            if let tone, opt.toneAt == "willsleep" {
                hold = 2000
                var acked = false
                let ack: () -> Void = { [self] in
                    if acked { return }; acked = true
                    let r = IOAllowPowerChange(rootPort, id); log.log("power_ack", value: "WillSleep", detail: "after tone kr=\(hexKern(r))")
                }
                tone.play("willsleep") { self.pmQ.async(execute: ack) }
                pmQ.asyncAfter(deadline: .now() + .milliseconds(hold), execute: ack)
                return
            }
            let doAck = { [self] in
                let r = IOAllowPowerChange(rootPort, id); log.log("power_ack", value: "WillSleep", detail: "held \(hold) ms kr=\(hexKern(r))")
            }
            if hold > 0 { pmQ.asyncAfter(deadline: .now() + .milliseconds(hold), execute: doAck) } else { doAck() }
        default: break   // WillPowerOn / HasPoweredOn / WillNotSleep must not be acked
        }
    }

    func onInterest(_ msg: natural_t, _ arg: UnsafeMutableRawPointer?) {
        let bits = UInt(bitPattern: arg), s = shared.get()
        guard msg == PMMsg.clamshellChange else {
            count("interest:" + PMMsg.name(msg))
            log.log("interest", a1: s.a1, a7: s.a7, value: PMMsg.name(msg), detail: String(format: "arg=0x%lx", bits)); return
        }
        let closed = bits & 1 != 0, causes = bits & 2 != 0
        count("ClamshellStateChange")
        let edge = lastClamBit != closed
        log.log("clamshell_msg", a1: s.a1, a7: s.a7, value: String(format: "bits=0x%lx closed=%d causesSleep=%d", bits, closed ? 1 : 0, causes ? 1 : 0),
                detail: edge ? "EDGE" : "no closed-bit change (only causesSleep changed?)")
        if edge { recordEdge("msg", closed: closed) }
        lastClamBit = closed
        if closed && edge, let tone, opt.toneAt == "clamshell" { tone.play("clamshell-msg") }
    }

    func recordEdge(_ source: String, closed: Bool) {
        let s = shared.get(), now = monoNow() - t0
        // minimum angle in the previous 1 s (read samples on lasQ to avoid races)
        let minPrior: Double? = lasQ.sync {
            samples.reversed().prefix { now - $0.t <= 1.0 }.compactMap { $0.a7 ?? $0.a1.map(Double.init) }.min()
        }
        edgeLock.lock()
        edges.append(Edge(t: now, source: source, closed: closed, a1: s.a1, a7: s.a7, sampleAge: now - s.t, minPrior1s: minPrior))
        edgeLock.unlock()
        // angle shortly after the edge
        lasQ.asyncAfter(deadline: .now() + 0.5) { [self] in
            let s2 = shared.get()
            log.log("edge_followup", a1: s2.a1, a7: s2.a7, value: "\(source) closed=\(closed)", detail: "angle 0.5 s after edge")
        }
    }

    func startPropPoll() {
        let t = DispatchSource.makeTimerSource(queue: pmQ)
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [self] in
            let cl = clamshellClosed(), cs = clamshellCausesSleep(), caps = systemCapabilities()
            let s = shared.get()
            if cl != lastClosedProp {
                log.log("clamshell_prop", a1: s.a1, a7: s.a7, value: "\(cl.map { "\($0)" } ?? "nil")", detail: "was \(lastClosedProp.map { "\($0)" } ?? "nil")")
                if let cl { recordEdge("prop", closed: cl) }
                lastClosedProp = cl
            }
            if cs != lastCausesProp {
                log.log("causes_sleep_prop", a1: s.a1, a7: s.a7, value: "\(cs.map { "\($0)" } ?? "nil")"); lastCausesProp = cs
            }
            if caps != lastCaps {
                log.log("caps", a1: s.a1, a7: s.a7, value: capsString(caps), detail: "was \(capsString(lastCaps))"); lastCaps = caps
            }
        }
        t.resume(); propTimer = t
    }

    // MARK: NSWorkspace

    func startWorkspace() {
        let nc = NSWorkspace.shared.notificationCenter
        let names: [(Notification.Name, String)] = [
            (NSWorkspace.willSleepNotification, "ws_willSleep"), (NSWorkspace.didWakeNotification, "ws_didWake"),
            (NSWorkspace.screensDidSleepNotification, "ws_screensDidSleep"), (NSWorkspace.screensDidWakeNotification, "ws_screensDidWake"),
            (NSWorkspace.sessionDidResignActiveNotification, "ws_sessionResignActive"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "ws_sessionBecomeActive"),
            (NSWorkspace.willPowerOffNotification, "ws_willPowerOff"),
        ]
        for (n, label) in names {
            observers.append(nc.addObserver(forName: n, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                let s = self.shared.get(); self.count(label)
                self.log.log(label, a1: s.a1, a7: s.a7, detail: "caps=\(capsString(systemCapabilities())) clamshell=\(clamshellClosed().map { "\($0)" } ?? "nil")")
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.count("screens_changed"); self?.logScreens("didChangeScreenParameters")
        })
    }

    // MARK: markers + status

    func startStdinMarkers() {
        guard isatty(STDIN_FILENO) != 0 else { return }
        FileHandle.standardInput.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { h.readabilityHandler = nil; return }
            for line in (String(data: d, encoding: .utf8) ?? "").split(separator: "\n") {
                let s = self?.shared.get()
                self?.log.log("mark", a1: s?.a1, a7: s?.a7, detail: String(line))
                print("  [mark] \(line)")
            }
        }
    }

    func startStatusLine() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [self] in
            let s = shared.get()
            let str = String(format: "\r t=%7.1fs  angle1=%@  angle7=%@  clamshell=%@ caps=%@ in=%d   ", monoNow() - t0,
                             s.a1.map { String(format: "%3d", $0) } ?? "  -", s.a7.map { String(format: "%7.2f", $0) } ?? "     -",
                             "\(lastClosedProp.map { $0 ? "CLOSED" : "open" } ?? "?")", "\(lastCaps ?? 0)", inputReports)
            FileHandle.standardError.write(str.data(using: .utf8)!)
        }
        t.resume(); statusTimer = t
    }
    var statusTimer: DispatchSourceTimer?

    // MARK: stop + summary

    var stopped = false
    func stop(_ why: String) {
        guard !stopped else { return }; stopped = true
        FileHandle.standardError.write("\n".data(using: .utf8)!)
        log.log("stop", value: why)
        timer?.cancel(); propTimer?.cancel(); statusTimer?.cancel()
        lasQ.sync {}
        if clamNotifier != 0 { IOObjectRelease(clamNotifier) }
        if sleepNotifier != 0 { IODeregisterForSystemPower(&sleepNotifier) }
        if rootPort != 0 { IOServiceClose(rootPort) }
        if let port { IONotificationPortDestroy(port) }
        if let m = manager { IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue); IOHIDManagerClose(m, 0) }
        let summary = lasQ.sync { makeSummary(why) }
        print(summary)
        log.close()
        try? summary.write(toFile: log.path + ".summary.txt", atomically: true, encoding: .utf8)
        print("CSV: \(log.path)\nsummary: \(log.path).summary.txt")
    }

    func makeSummary(_ why: String) -> String {
        var o = "==== lid_logger summary (\(why)) ====\n"
        let dur = (samples.last?.t ?? 0) - (samples.first?.t ?? 0)
        o += String(format: "las samples ok=%d over %.1f s (%.1f Hz effective); GetReport failures=%@\n",
                    samples.count, dur, Double(samples.count) / max(dur, 1e-9), failCodes.description)
        o += String(format: "GetReport(F1) latency us: mean=%.0f p50=%.0f p99=%.0f max=%.0f\n",
                    mean(latencies1), percentile(latencies1, 50), percentile(latencies1, 99), latencies1.max() ?? .nan)
        o += "unsolicited input reports: \(inputReports) (\(String(format: "%.2f", Double(inputReports) / max(dur, 1e-9))) /s)\n"
        func cadence(_ name: String, _ vals: [(Double, Double)]) {
            var changes: [(t: Double, d: Double)] = []
            for i in 1..<max(1, vals.count) where vals[i].1 != vals[i - 1].1 { changes.append((vals[i].0, vals[i].1 - vals[i - 1].1)) }
            let iv = (1..<max(1, changes.count)).map { changes[$0].t - changes[$0 - 1].t }
            let moving = iv.filter { $0 < 0.5 }
            var steps: [String: Int] = [:]
            for c in changes { steps[String(format: "%.2f", abs(c.d)), default: 0] += 1 }
            let top = steps.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key):\($0.value)" }.joined(separator: " ")
            o += String(format: "%@: changes=%d  interval between changes: median=%.3f s p10=%.3f s (moving, <0.5 s: n=%d median=%.3f s)  |step| top: %@\n",
                        name, changes.count, percentile(iv, 50), percentile(iv, 10), moving.count, percentile(moving, 50), top)
        }
        let v1 = samples.compactMap { s in s.a1.map { (s.t, Double($0)) } }
        let v7 = samples.compactMap { s in s.a7.map { (s.t, $0) } }
        cadence("report1 (1 deg)", v1)
        if !v7.isEmpty { cadence("report7 (0.01 deg)", v7) }
        if let mn = v1.map({ $0.1 }).min(), let mx = v1.map({ $0.1 }).max() { o += "report1 range: \(Int(mn))..\(Int(mx)) deg\n" }
        if let mn = v7.map({ $0.1 }).min(), let mx = v7.map({ $0.1 }).max() { o += String(format: "report7 range: %.2f..%.2f deg\n", mn, mx) }
        // report 1 vs report 7 relation
        let both = samples.filter { $0.a1 != nil && $0.a7 != nil }
        if !both.isEmpty {
            let fl = both.filter { Double($0.a1!) == floor($0.a7!) }.count, rd = both.filter { Double($0.a1!) == ($0.a7!).rounded() }.count
            o += String(format: "report1 == floor(report7): %.1f%%   report1 == round(report7): %.1f%%  (n=%d)\n",
                        100 * Double(fl) / Double(both.count), 100 * Double(rd) / Double(both.count), both.count)
        }
        // max angular speed over 100 ms windows
        let vv = v7.isEmpty ? v1 : v7
        var vmin = 0.0, vmax = 0.0; var j = 0
        for i in 0..<vv.count {
            while j < i && vv[i].0 - vv[j].0 > 0.1 { j += 1 }
            if i > j, vv[i].0 - vv[j].0 >= 0.08 { let v = (vv[i].1 - vv[j].1) / (vv[i].0 - vv[j].0); vmin = min(vmin, v); vmax = max(vmax, v) }
        }
        o += String(format: "angular speed over ~100 ms windows: fastest closing %.0f deg/s, fastest opening %.0f deg/s\n", vmin, vmax)
        edgeLock.lock(); let es = edges; let ec = eventCounts; edgeLock.unlock()
        o += "clamshell edges (\(es.count)):\n"
        for e in es {
            o += String(format: "  t=%8.3f %@ %@  angle1=%@ angle7=%@ (sample age %.0f ms)  min angle in prior 1 s=%@\n", e.t, e.source,
                        e.closed ? "CLOSED" : "OPENED", e.a1.map(String.init) ?? "-", e.a7.map { String(format: "%.2f", $0) } ?? "-",
                        e.sampleAge * 1000, e.minPrior1s.map { String(format: "%.2f", $0) } ?? "-")
        }
        for closed in [true, false] {
            let xs = es.filter { $0.closed == closed && $0.sampleAge < 0.2 }.compactMap { $0.a7 ?? $0.a1.map(Double.init) }
            if !xs.isEmpty {
                o += String(format: "  => %@ edges with fresh angle: n=%d angle mean=%.2f min=%.2f max=%.2f\n",
                            closed ? "CLOSED" : "OPENED", xs.count, mean(xs), xs.min()!, xs.max()!)
            }
        }
        o += "event counts: \(ec.sorted { $0.key < $1.key })\n"
        return o
    }
}

// MARK: - main

@main
enum LidLoggerMain {
    static var logger: LidLogger!
    static var sigSources: [DispatchSourceSignal] = []

    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let opt = Options.parse(CommandLine.arguments)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        logger = LidLogger(opt: opt)
        logger.start()
        print("  running for \(Int(opt.duration)) s (Ctrl-C to stop early). Type a marker + Enter at any time.")

        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { logger.stop(sig == SIGINT ? "SIGINT" : "SIGTERM"); exit(0) }
            s.resume(); sigSources.append(s)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + opt.duration) { logger.stop("duration \(Int(opt.duration)) s"); exit(0) }
        // last-resort hard stop, independent of the main queue
        installWatchdog(seconds: opt.duration + 15, code: 3, "(lid_logger)")
        app.run()
    }
}
