// KeepAwakeTestSupport.swift — fakes and helpers for the Keep Awake tests. Nothing here changes system state:
// FakeKeepAwakeSystem records "pmset" calls instead of running pmset, paths live in a temporary folder, and the
// only real processes are /bin/sleep children (stand-ins for the app pid) that the tests terminate themselves.
import Foundation
import Testing
@testable import SlapSecurity

final class FakeKeepAwakeSystem: KeepAwakeSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleepDisabled: Bool?
    private var _calls: [Bool] = []
    private var _failSet: [Bool: Int] = [:]          // value → number of upcoming failures
    private var _battery: KeepAwakeBattery?
    private var _thermal: ProcessInfo.ThermalState = .nominal
    private var _alive: [pid_t: Bool] = [:]
    private var _events: [String] = []
    /// Real kill(pid, 0) for pids without an override (tests use real /bin/sleep children).
    var useRealLiveness = true

    init(sleepDisabled: Bool? = false, battery: KeepAwakeBattery? = nil) {
        _sleepDisabled = sleepDisabled
        _battery = battery
    }

    var calls: [Bool] { lock.withLock { _calls } }
    var events: [String] { lock.withLock { _events } }
    func note(_ e: String) { lock.withLock { _events.append(e) } }

    func setValue(_ v: Bool?) { lock.withLock { _sleepDisabled = v } }
    func failNext(_ value: Bool, times: Int = 1) { lock.withLock { _failSet[value] = times } }
    func setBattery(_ b: KeepAwakeBattery?) { lock.withLock { _battery = b } }
    func setThermal(_ t: ProcessInfo.ThermalState) { lock.withLock { _thermal = t } }
    func setAlive(_ pid: pid_t, _ alive: Bool) { lock.withLock { _alive[pid] = alive } }

    func sleepDisabled() -> Bool? { lock.withLock { _sleepDisabled } }

    func setSleepDisabled(_ on: Bool) -> Bool {
        lock.withLock {
            _calls.append(on)
            _events.append("set \(on ? 1 : 0)")
            if let n = _failSet[on], n > 0 {
                _failSet[on] = n - 1
                return false
            }
            _sleepDisabled = on
            return true
        }
    }

    func battery() -> KeepAwakeBattery? { lock.withLock { _battery } }
    func thermalState() -> ProcessInfo.ThermalState { lock.withLock { _thermal } }

    func isAlive(_ pid: pid_t) -> Bool {
        if let v = lock.withLock({ _alive[pid] }) { return v }
        return useRealLiveness ? KeepAwakeProcess.isAlive(pid) : false
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ x: T) { lock.withLock { items.append(x) } }
    var all: [T] { lock.withLock { items } }
    var last: T? { lock.withLock { items.last } }
}

/// Polls `condition` every 10 ms for at most `timeout` seconds.
@discardableResult
func waitFor(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

/// A fresh folder under TMPDIR (inside .build/tmp with HERMETIC=1), removed by `cleanUp()`.
struct TempFolder {
    let url: URL
    var path: String { url.path }

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("slapper-keepawake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func file(_ name: String) -> String { url.appendingPathComponent(name).path }

    func cleanUp() {
        _ = chmod(path, 0o700)
        try? FileManager.default.removeItem(at: url)
    }
}

/// A /bin/sleep child standing in for the app (exits by itself after `seconds`).
final class StandInApp {
    let process = Process()
    var pid: pid_t { process.processIdentifier }

    init(seconds: Int = 20) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = [String(seconds)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func stop() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

/// A pid that just exited (a reaped /usr/bin/true child).
func deadPID() throws -> pid_t {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try p.run()
    p.waitUntilExit()
    return p.processIdentifier
}

/// Decodes an AppleScript string literal as produced by KeepAwakeScript.appleScriptLiteral (`\\` and `\"` only).
func decodeAppleScriptLiteral(_ literal: Substring) -> String? {
    guard literal.first == "\"", literal.last == "\"", literal.count >= 2 else { return nil }
    var out = ""
    var escaping = false
    for ch in literal.dropFirst().dropLast() {
        if escaping {
            guard ch == "\\" || ch == "\"" else { return nil }
            out.append(ch)
            escaping = false
        } else if ch == "\\" {
            escaping = true
        } else if ch == "\"" {
            return nil                                   // unescaped quote inside the literal
        } else {
            out.append(ch)
        }
    }
    return escaping ? nil : out
}

/// Splits `do shell script <lit> [with prompt <lit>] [with administrator privileges]` into its parts.
func parseDoShellScript(_ source: String) -> (command: String, prompt: String?, admin: Bool)? {
    let prefix = "do shell script "
    guard source.hasPrefix(prefix) else { return nil }
    var rest = Substring(source.dropFirst(prefix.count))
    func literal() -> String? {
        guard rest.first == "\"" else { return nil }
        var i = rest.index(after: rest.startIndex)
        var escaping = false
        while i < rest.endIndex {
            let ch = rest[i]
            if escaping { escaping = false } else if ch == "\\" { escaping = true } else if ch == "\"" { break }
            i = rest.index(after: i)
        }
        guard i < rest.endIndex else { return nil }
        let lit = rest[rest.startIndex...i]
        rest = rest[rest.index(after: i)...]
        return decodeAppleScriptLiteral(lit)
    }
    guard let command = literal() else { return nil }
    var prompt: String?
    if rest.hasPrefix(" with prompt ") {
        rest = rest.dropFirst(" with prompt ".count)
        guard let p = literal() else { return nil }
        prompt = p
    }
    var admin = false
    if rest == " with administrator privileges" {
        admin = true
        rest = ""
    }
    guard rest.isEmpty else { return nil }
    return (command, prompt, admin)
}

/// Paths with every character class the quoting must survive.
let awkwardWords: [String] = [
    "/Users/someone/Library/Application Support/Slapper/keepawake-guard.fifo",
    "/Volumes/My Disk/Apps/Slapper's \"Test\" Build.app/Contents/MacOS/Slapper",
    "it's",
    "'",
    "''",
    "say \"hi\"",
    "back\\slash\\\\double",
    "$HOME and ${HOME}",
    "`id` and $(id)",
    "a;b|c&d>e<f",
    "*?[ab]{c,d}~",
    "中文 資料夾/拍打 😀",
    " leading and trailing ",
    "-n",
    "",
]
