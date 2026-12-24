// usb-watch - on-site logger for USB attach/detach, physical port events, power source changes,
// volume mounts, sleep/wake and screen lock, with a "learn mode" rule suggestion per new device and
// RuleEngine decisions printed as "WOULD PLAY ..." (it never plays audio).
// Read-only: no IORegistry writes, no device opens, no settings changes. Exits on its own.
import AppKit
import Foundation
import IOKit
import RuleEngine

let usage = """
usage: usb-watch [--duration SEC] [--poll-hz N] [--rules FILE] [--out DIR | --no-jsonl] [--grace SEC]
                 [--quiet-baseline] [--quiet MS] [--cap MS] [--replug MS]
  --duration SEC   stop after SEC seconds (default 900, max 7200). Ctrl-C stops earlier.
  --poll-hz N      AppleHPMInterface port poll rate (default 20)
  --rules FILE     JSON array of rules, e.g. [{"vid":"0x0781","pid":"0x5581","sound":"stick.wav"}]
  --out DIR        directory for the JSONL event log (default ./usb-watch-logs)
  --grace SEC      startup grace: attaches in this window are logged but not fed to the rule engine (default 2)
  --quiet/--cap/--replug MS   coalescer timings (default 450 / 2500 / 1500)
"""

struct Options {
    var duration = 900.0, pollHz = 20.0, grace = 2.0
    var rulesPath: String?, outDir: String? = "usb-watch-logs"
    var quietBaseline = false
    var testClass = "IOUSBHostDevice"     // developer self-test only (see README)
    var config = CoalescerConfig()
}

func parse() -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst()
    func num(_ flag: String) -> Double {
        guard let v = args.popFirst(), let d = Double(v) else { print("missing/invalid value for \(flag)\n\(usage)"); exit(64) }
        return d
    }
    while let a = args.popFirst() {
        switch a {
        case "--duration": o.duration = min(max(num(a), 1), 7200)
        case "--poll-hz": o.pollHz = min(max(num(a), 0.5), 100)
        case "--grace": o.grace = max(0, num(a))
        case "--rules": o.rulesPath = args.popFirst()
        case "--out": o.outDir = args.popFirst()
        case "--no-jsonl": o.outDir = nil
        case "--quiet-baseline": o.quietBaseline = true
        case "--test-class": o.testClass = args.popFirst() ?? o.testClass
        case "--quiet": o.config = CoalescerConfig(quiet: num(a) / 1000, cap: o.config.cap, replug: o.config.replug)
        case "--cap": o.config = CoalescerConfig(quiet: o.config.quiet, cap: num(a) / 1000, replug: o.config.replug)
        case "--replug": o.config = CoalescerConfig(quiet: o.config.quiet, cap: o.config.cap, replug: num(a) / 1000)
        case "-h", "--help": print(usage); exit(0)
        default: print("unknown argument \(a)\n\(usage)"); exit(64)
        }
    }
    return o
}

let defaultRules: [Rule] = [
    Rule(category: "dock", sound: "dock.wav"),
    Rule(category: "storage", sound: "storage.wav"),
    Rule(category: "keyboard", sound: "keyboard.wav"),
    Rule(category: "mouse", sound: "mouse.wav"),
    Rule(category: "iPhone", sound: "iphone.wav"),
    Rule(category: "android", sound: "android.wav"),
    Rule(sound: "default.wav"),
]

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "?" }
    var buf = [CChar](repeating: 0, count: size)
    return sysctlbyname(name, &buf, &size, nil, 0) == 0 ? String(cString: buf) : "?"
}

// MARK: - setup

let opts = parse()
var rules = defaultRules
if let p = opts.rulesPath {
    do { rules = try Rule.load(json: Data(contentsOf: URL(fileURLWithPath: p))) }
    catch { print("cannot load rules from \(p): \(error)"); exit(65) }
}
var jsonlPath: String?
if let dir = opts.outDir {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    jsonlPath = (dir as NSString).appendingPathComponent("usb-watch-\(f.string(from: Date())).jsonl")
}
Log.setup(jsonlPath: jsonlPath)
Log.quiet = opts.quietBaseline

let ports = PortWatcher()
let usb = USBWatcher(ports: ports, rules: rules, config: opts.config)
let power = PowerWatcher(ports: ports)
let workspace = WorkspaceWatcher(usb: usb)
var notificationPort: IONotificationPortRef?

Core.q.sync {
    Log.event("env", "macOS \(ProcessInfo.processInfo.operatingSystemVersionString) model=\(sysctlString("hw.model")) pid=\(getpid())"
              + " consoleLocked=\(Reg.consoleLocked.map { "\($0)" } ?? "nil") jsonl=\(jsonlPath ?? "off")",
              ["os": ProcessInfo.processInfo.operatingSystemVersionString, "model": sysctlString("hw.model"),
               "consoleLocked": nn(Reg.consoleLocked), "rules": rules.map { $0.jsonLine() },
               "coalescer": ["quiet": opts.config.quiet, "cap": opts.config.cap, "replug": opts.config.replug]])
    let cc = Reg.classCounts(["IOUSBHostDevice", "IOUSBHostInterface", "AppleUSBHostCompositeDevice",
                              "AppleUSBHostDeviceUserClient", "AppleUSBDescriptorCache", "IOPortTransportStateUSB2",
                              "IOPortTransportStateUSB3", "IOPortTransportStateDisplayPort", "IOPortTransportStateCIO"])
    Log.event("env.classcount", cc.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "), ["counts": cc])

    guard let np = IONotificationPortCreate(kIOMainPortDefault) else {
        Log.event("fatal", "IONotificationPortCreate returned NULL"); exit(70)
    }
    IONotificationPortSetDispatchQueue(np, Core.q)
    notificationPort = np
    ports.start(notificationPort: np, pollHz: opts.pollHz)
    usb.start(notificationPort: np, graceSeconds: opts.grace, deviceClass: opts.testClass)
    if opts.testClass != "IOUSBHostDevice" { Log.event("env", "SELF-TEST: USB pipeline is matching \(opts.testClass), not IOUSBHostDevice") }
    power.start()
}
workspace.start()

// MARK: - shutdown

var stopping = false
func shutdown(_ why: String) {
    Core.q.sync {
        guard !stopping else { return }
        stopping = true
        usb.stop()                                     // flushes pending bursts first
        let cc = Reg.classCounts(["IOUSBHostDevice", "IOUSBHostInterface", "AppleUSBHostDeviceUserClient"])
        Log.event("summary", "\(why); counts=\(usb.counts) port poll: \(ports.pollStats)"
                  + " classcount now: \(cc.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))",
                  ["reason": why, "counts": usb.counts, "poll": ports.pollStats, "classCounts": cc])
        let uniq = Array(NSOrderedSet(array: usb.learned)) as? [String] ?? []
        if !uniq.isEmpty {
            print("\nLearned rule suggestions (edit \"sound\", paste into a rules JSON array):")
            uniq.forEach { print("  " + $0) }
        }
        ports.stop(); power.stop()
        if let np = notificationPort { IONotificationPortDestroy(np); notificationPort = nil }
        Log.close()
    }
    workspace.stop()
    exit(0)
}

signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let sigSources = [SIGINT, SIGTERM].map { sig -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler { shutdown(sig == SIGINT ? "SIGINT" : "SIGTERM") }
    s.resume()
    return s
}
DispatchQueue.main.asyncAfter(deadline: .now() + opts.duration) { shutdown("duration \(Int(opts.duration)) s elapsed") }
// Absolute safety net in case the main run loop is ever wedged.
DispatchQueue.global().asyncAfter(deadline: .now() + opts.duration + 10) { print("hard exit"); exit(2) }

// Annotations: every line typed into this terminal becomes a timestamped "mark" event
// (e.g. type "clicked Allow" + Enter the moment you answer the accessory prompt).
FileHandle.standardInput.readabilityHandler = { h in
    let data = h.availableData
    if data.isEmpty { h.readabilityHandler = nil; return }          // EOF (stdin not a terminal)
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    Core.q.async { Log.event("mark", text.isEmpty ? "(Enter)" : text, ["text": text, "consoleLocked": nn(Reg.consoleLocked)]) }
}

print("usb-watch running for \(Int(opts.duration)) s - plug/unplug things now; type a note + Enter to drop a mark (Ctrl-C to stop)")
withExtendedLifetime(sigSources) {
    NSApplication.shared.setActivationPolicy(.prohibited)
    NSApplication.shared.run()          // main run loop: NSWorkspace + distributed notifications + main queue
}
