// SensorSentinel.swift — crash safety for the global accelerometer wake state.
//
// The app re-launches its own executable as `<exe> --slapper-sentinel <restoreIntervalUS> <parent pid>`
// with a pipe on stdin. The parent keeps the write end and never writes to it until a clean shutdown,
// when dismiss() sends "ok\n". If the parent dies first (crash, SIGKILL, force quit) the sentinel sees
// EOF (or the parent's exit via kqueue) without an "ok", writes the restore value to the accel driver
// through the same guarded writer, logs to ~/Library/Logs/Slapper/sentinel.log and exits.
// Protocol lines (parent -> sentinel): "ok" = dismissed; "restore <us>" = new restore value.
// The sentinel side uses Foundation + IOKit only (no AppKit, no UI).
//
// A nonzero restore value is another client's rate, found when we started. The sentinel writes it back
// only if the sensor still streams when the parent dies; if that client has since written 0, writing
// ReportInterval would re-wake the sensor for nobody, so it writes 0/0/0 instead.
//
// If a live sentinel exits without having been dismissed (e.g. force-quit in Activity Monitor), the parent
// side respawns it with the current restore value (at most 3 times per 30 s) and calls onChange.
import Foundation
import IOKit
import SlapCore

public enum SensorSentinel {
    public static let argument = "--slapper-sentinel"

    private static let lock = NSLock()
    private static var process: Process?
    private static var writeHandle: FileHandle?
    private static var restoreUS: Int32 = 0                 // what the live sentinel will restore
    private static var unexpectedExits: [Double] = []       // MonotonicClock times, for the respawn limit
    private static var changeHandler: (() -> Void)?
    private static let respawnLimit = 3
    private static let respawnWindow = 30.0

    // MARK: - Sentinel side

    /// If this process was launched as the sentinel, runs it and never returns.
    /// Call before anything else in main().
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.count >= 2, arguments[1] == argument else { return }
        let restore = sanitize(arguments.count > 2 ? Int32(arguments[2]) : nil)
        let parent = arguments.count > 3 ? pid_t(arguments[3]) ?? 0 : 0
        SentinelRuntime(restore: restore, parent: parent).run()
    }

    /// Only standard intervals (or 0) are ever restored; anything else becomes 0 (sensor off).
    static func sanitize(_ v: Int32?) -> Int32 {
        guard let v, SPU.standardIntervals.contains(v) else { return 0 }
        return v
    }

    // MARK: - Parent side

    /// Called on an arbitrary thread after the sentinel set changes: spawned, dismissed, restore value
    /// updated, exited unexpectedly (and respawned or not). Read `pid` / `restoreIntervalUS` for the state.
    public static var onChange: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return changeHandler }
        set { lock.lock(); changeHandler = newValue; lock.unlock() }
    }

    /// Spawns the sentinel for the current process. Returns false if it could not be started.
    /// Idempotent while a sentinel is live (its restore value is left as is); after dismiss() a new one
    /// can be spawned.
    @discardableResult
    public static func spawn(restoreIntervalUS: Int32) -> Bool {
        lock.lock()
        let ok = isLiveLocked() || spawnLocked(sanitize(restoreIntervalUS))
        let cb = changeHandler
        lock.unlock()
        cb?()
        return ok
    }

    /// Makes sure a sentinel is live and will restore `restoreIntervalUS`: spawns one if needed, otherwise
    /// sends the new value to the live one. Thread-safe. Returns false if none could be started.
    @discardableResult
    public static func ensure(restoreIntervalUS: Int32) -> Bool {
        let v = sanitize(restoreIntervalUS)
        lock.lock()
        let ok: Bool
        var changed = true
        if isLiveLocked() {
            if v != restoreUS, let h = writeHandle {
                send("restore \(v)\n", to: h)
                restoreUS = v
                HardwareLog.log("sentinel: restore value -> ReportInterval=\(v)")
            } else {
                changed = false
            }
            ok = true
        } else {
            ok = spawnLocked(v)
        }
        let cb = changed ? changeHandler : nil
        lock.unlock()
        cb?()
        return ok
    }

    /// The ReportInterval the live sentinel would restore, nil if none is live.
    public static var restoreIntervalUS: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return isLiveLocked() ? restoreUS : nil
    }

    private static func isLiveLocked() -> Bool {
        guard writeHandle != nil, let p = process else { return false }
        return p.isRunning
    }

    /// Spawns a new sentinel (caller holds `lock`).
    private static func spawnLocked(_ restore: Int32) -> Bool {
        if let h = writeHandle { try? h.close() }
        writeHandle = nil
        process = nil
        guard let exe = executableURL() else {
            HardwareLog.log("sentinel: cannot resolve own executable")
            return false
        }
        let pipe = Pipe()
        let wfd = pipe.fileHandleForWriting.fileDescriptor
        // The write end must never be inherited (or the sentinel would never see EOF), and a write to a
        // dead sentinel must return EPIPE instead of raising SIGPIPE in the app.
        _ = fcntl(wfd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(wfd, F_SETNOSIGPIPE, 1)
        let p = Process()
        p.executableURL = exe
        p.arguments = [argument, String(restore), String(getpid())]
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { proc in sentinelExited(proc) }
        do {
            try p.run()
        } catch {
            HardwareLog.log("sentinel: spawn failed: \(error)")
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            return false
        }
        try? pipe.fileHandleForReading.close()          // only the sentinel reads
        process = p
        writeHandle = pipe.fileHandleForWriting
        restoreUS = restore
        HardwareLog.log("sentinel: spawned pid \(p.processIdentifier) (restore ReportInterval=\(restore))")
        return true
    }

    /// Process.terminationHandler (arbitrary thread). A dismissed sentinel is no longer `process`, so only
    /// an exit nobody asked for gets here: respawn it with the same restore value, within the rate limit.
    private static func sentinelExited(_ proc: Process) {
        lock.lock()
        guard process === proc else { lock.unlock(); return }
        process = nil
        if let h = writeHandle { try? h.close() }
        writeHandle = nil
        let now = MonotonicClock.now()
        unexpectedExits = unexpectedExits.filter { now - $0 < respawnWindow } + [now]
        HardwareLog.log("sentinel: pid \(proc.processIdentifier) exited unexpectedly (\(proc.terminationReason == .uncaughtSignal ? "signal" : "status") \(proc.terminationStatus))")
        if unexpectedExits.count <= respawnLimit {
            _ = spawnLocked(restoreUS)
        } else {
            HardwareLog.log("sentinel: \(unexpectedExits.count) unexpected exits within \(Int(respawnWindow)) s; not respawning")
        }
        let cb = changeHandler
        lock.unlock()
        cb?()
    }

    /// Clean shutdown: tells the sentinel the sensor was already restored, so it exits without writing.
    public static func dismiss() {
        lock.lock()
        guard let h = writeHandle else { lock.unlock(); return }
        send("ok\n", to: h)
        try? h.close()
        writeHandle = nil
        process = nil                                    // its exit is expected now (no respawn)
        HardwareLog.log("sentinel: dismissed")
        let cb = changeHandler
        lock.unlock()
        cb?()
    }

    /// Updates the value a live sentinel will restore (no-op without one).
    public static func updateRestoreInterval(_ us: Int32) {
        let v = sanitize(us)
        lock.lock()
        guard let h = writeHandle, v != restoreUS else { lock.unlock(); return }
        send("restore \(v)\n", to: h)
        restoreUS = v
        HardwareLog.log("sentinel: restore value -> ReportInterval=\(v)")
        let cb = changeHandler
        lock.unlock()
        cb?()
    }

    /// pid of the live sentinel, if any.
    public static var pid: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        guard isLiveLocked(), let p = process else { return nil }
        return p.processIdentifier
    }

    private static func send(_ s: String, to h: FileHandle) {
        let bytes = Array(s.utf8)
        let n = bytes.withUnsafeBytes { Darwin.write(h.fileDescriptor, $0.baseAddress, $0.count) }
        if n != bytes.count { HardwareLog.log("sentinel: write failed (errno \(errno))") }
    }

    private static func executableURL() -> URL? {
        if let u = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: u.path) { return u }
        guard let arg0 = CommandLine.arguments.first, !arg0.isEmpty else { return nil }
        if arg0.contains("/") {
            let u = URL(fileURLWithPath: arg0).standardizedFileURL.resolvingSymlinksInPath()
            return FileManager.default.isExecutableFile(atPath: u.path) ? u : nil
        }
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let u = URL(fileURLWithPath: String(dir)).appendingPathComponent(arg0).resolvingSymlinksInPath()
            if FileManager.default.isExecutableFile(atPath: u.path) { return u }
        }
        return nil
    }
}

/// The sentinel process: waits for "ok" or the parent's death, everything on one serial queue.
private final class SentinelRuntime {
    private var restore: Int32
    private let parent: pid_t
    private var received = Data()
    private let q = DispatchQueue(label: "com.biomotion.slapper.sentinel")
    private var sources: [DispatchSourceProtocol] = []
    private var finished = false

    init(restore: Int32, parent: pid_t) {
        self.restore = restore
        self.parent = parent
    }

    func run() -> Never {
        signal(SIGINT, SIG_IGN)       // Ctrl-C in the parent's terminal reaches the whole process group
        signal(SIGHUP, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)
        let fd = STDIN_FILENO
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        q.async {
            let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.q)
            rs.setEventHandler { self.drain() }
            rs.resume()
            self.sources.append(rs)
            // Backup to EOF: the parent's exit via kqueue (covers a leaked write end).
            if self.parent > 1 {
                let ps = DispatchSource.makeProcessSource(identifier: self.parent, eventMask: .exit, queue: self.q)
                ps.setEventHandler { self.parentGone("parent exited") }
                ps.resume()
                self.sources.append(ps)
                if getppid() != self.parent || (kill(self.parent, 0) != 0 && errno == ESRCH) {
                    self.parentGone("parent already gone at startup")
                }
            }
        }
        dispatchMain()
    }

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n > 0 {
                received.append(contentsOf: buf[0..<n])
                handleLines()
                continue
            }
            if n == 0 { finish("pipe EOF"); return }
            if errno == EINTR { continue }
            if errno == EAGAIN { return }
            finish("stdin read error \(errno)")
            return
        }
    }

    private func handleLines() {
        while let nl = received.firstIndex(of: 0x0A) {
            let line = String(decoding: received[received.startIndex..<nl], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            received.removeSubrange(received.startIndex...nl)
            if line == "ok" { exit(0) }                  // clean shutdown: never touch the sensor
            if line.hasPrefix("restore "), let v = Int32(line.dropFirst(8)) {
                restore = SensorSentinel.sanitize(v)
            }
        }
    }

    private func parentGone(_ why: String) {
        drain()                                          // pick up an "ok" written just before exit
        finish(why)
    }

    private func finish(_ why: String) -> Void {
        guard !finished else { return }
        finished = true
        if String(decoding: received, as: UTF8.self).contains("ok") { exit(0) }
        var note = ""
        if restore > 0 {
            // Only put another client's rate back while it still streams (see the header comment).
            let now = AccelDriver.measuredStreamingRate(window: 0.1)
            if now < 5 {
                note = String(format: " (sensor off globally, %.1f events/s: ReportInterval=%d not re-applied)", now, restore)
                restore = 0
            }
        }
        let r = AccelDriver.restore(intervalUS: restore)
        let after = AccelDriver.measuredStreamingRate(window: 0.4)
        appendLog(String(format: "parent %d gone (%@): restore ReportInterval=%d%@: %@; accel streaming after: %.0f events/s",
                         parent, why, restore, note, r.description, after))
        exit(0)
    }

    private func appendLog(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Slapper")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("sentinel.log").path
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current,
                                                formatOptions: [.withInternetDateTime])
        let data = Data("\(stamp) pid \(getpid()) \(line)\n".utf8)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let h = FileHandle(forWritingAtPath: path) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
            try? h.close()
        }
    }
}
