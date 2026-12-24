// KeepAwakeGuard.swift — EXPERIMENTAL "Keep Awake With Lid Closed".
//
// Only `pmset -a disablesleep 1` (root) keeps a lid-closed MacBook awake; IOPM assertions do not. Design
// (docs/ARCHITECTURE.md §5.7, §11):
//   - Enabling is an explicit user click (Settings › 防盜, with an overheating warning). It asks for an admin
//     password via /usr/bin/osascript `do shell script … with administrator privileges`, which starts THIS
//     executable as root in guard mode, detached:
//     `<exe> --slapper-keepawake-guard <app pid> <fifo> <state> <log> </dev/null >/dev/null 2>&1 & echo $!`
//     (KeepAwakeScript quotes every word for /bin/sh, then the whole command for AppleScript).
//   - The root guard (KeepAwakeGuardRuntime / KeepAwakeGuardCore) records its state in "keepawake-guard.json"
//     (the RestoreJournal's folder) BEFORE it runs `pmset -a disablesleep 1`, then waits on kqueue(NOTE_EXIT) for
//     the app pid and on the app's FIFO for "release". On release, app exit or crash, a signal, low battery
//     (< 15 %, not charging) or thermal state ≥ serious it runs `pmset -a disablesleep 0` and exits. It never does
//     anything else as root. If SleepDisabled was already on (the user's own setting) it is left as it was.
//   - disable() writes "release" to the FIFO (no prompt). isActive: the guard pid is alive and is our executable.
//   - Anti-Theft enables it only while armed (if the setting is on) — one admin prompt per armed session.
//   - At launch, if IOPMrootDomain SleepDisabled is set and the journal / guard state says we set it but no guard
//     is alive (reboot, killed guard), the app shows a banner with a "還原睡眠設定" button (needsRepair; one admin
//     prompt in repairAfterReboot). Never silently.
// SLAPPER_SAFE_MODE=1 or SLAPPER_MUTE=1 refuse enable / repair (disabledBySafeMode); disable() always works.
import Darwin
import Foundation

public enum KeepAwakeError: Error, Equatable {
    case userCancelled
    case authorizationFailed(String)
    case guardDidNotStart
    case disabledBySafeMode
}

public enum KeepAwakeGuard {
    public static let argument = "--slapper-keepawake-guard"

    /// enable() waits this long for SleepDisabled after the password was accepted.
    static let startTimeout: TimeInterval = 10
    /// The admin prompt is abandoned (osascript terminated) after this long.
    static let promptTimeout: TimeInterval = 180
    /// How long enable() / repair wait for a guard that was asked to release.
    static let releaseWait: TimeInterval = 3

    private static let lock = NSLock()
    // lock-protected
    private static var activePID: pid_t?
    private static var releasedPID: pid_t?
    private static var enableTask: Task<Void, Error>?
    /// osascript showing the admin prompt for enable() (terminated when disable() comes first).
    private static var promptProcess: Process?
    /// disable() was called while enable() was in flight.
    private static var cancelRequested = false
    private static var directoryOverride: URL?
    private static var logSink: (@Sendable (String) -> Void)?

    /// main.swift calls this first (like SensorSentinel.runIfRequested): in guard mode it never returns.
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        if arguments.count > 1, arguments[1] == argument {
            KeepAwakeGuardRuntime.runGuardMode(arguments: arguments)
        }
    }

    /// Admin prompt + start the guard. Returns once `SleepDisabled` reads true (≤ 10 s) or throws.
    /// Concurrent calls share one prompt. Returns at once while a guard of this app is active.
    public static func enable() async throws {
        try preflight(environment: ProcessInfo.processInfo.environment)
        let task: Task<Void, Error> = lock.withLock {
            if let running = enableTask { return running }
            let t = Task<Void, Error> {
                defer { lock.withLock { enableTask = nil } }
                try await performEnable()
            }
            enableTask = t
            cancelRequested = false                      // a disable() from now on cancels this enable
            return t
        }
        try await task.value
    }

    /// Asks the guard to release (no prompt needed while it runs). Idempotent; never blocks. The guard also
    /// releases by itself when this process exits. While enable() is still in flight, its admin prompt is withdrawn
    /// and it ends with userCancelled (a guard that already started is released). Only this process's own guard
    /// is ever asked (a check instance never releases the user's guard).
    public static func disable() {
        let paths = currentPaths()
        let (known, prompt) = lock.withLock { () -> (pid_t?, Process?) in
            if enableTask != nil { cancelRequested = true }
            return (activePID, promptProcess)
        }
        if let prompt, prompt.isRunning {
            prompt.terminate()
            log("keep-awake: administrator prompt withdrawn (disable requested)")
        }
        guard let pid = known ?? ownGuardStatePID(paths) else { return }
        let sent = KeepAwakeProcess.sendRelease(paths.fifo.path)
        lock.withLock {
            releasedPID = pid
            activePID = nil
        }
        if sent {
            log("keep-awake: release sent to guard pid \(pid)")
        } else if KeepAwakeProcess.isAlive(pid) {
            log("keep-awake: guard pid \(pid) does not listen on its FIFO; it releases when Slapper exits")
        }
    }

    /// A guard process for this app is alive.
    public static var isActive: Bool {
        let paths = currentPaths()
        guard let pid = lock.withLock({ activePID }) ?? ownGuardStatePID(paths) else { return false }
        if KeepAwakeProcess.isGuard(pid, fifo: paths.fifo.path) { return true }
        lock.withLock { if activePID == pid { activePID = nil } }
        return false
    }

    /// Restores sleep after a reboot left disablesleep on (admin prompt; user action only).
    public static func repairAfterReboot() async throws {
        let env = ProcessInfo.processInfo.environment
        if let why = KeepAwakePolicy.refusal(environment: env) {
            log("keep-awake: repair refused (\(why))")
            throw KeepAwakeError.disabledBySafeMode
        }
        let paths = currentPaths()
        if isActive {
            disable()                                    // our own guard restores it, no prompt
            _ = await waitUntil(timeout: releaseWait) { KeepAwakeSystemInfo.sleepDisabled() != true && !isActive }
            return
        }
        guard KeepAwakeSystemInfo.sleepDisabled() == true else {
            removeStaleState(paths)
            log("keep-awake: repair: SleepDisabled is already off")
            return
        }
        log("keep-awake: repair: asking for administrator approval (pmset -a disablesleep 0)")
        let result = await KeepAwakeOsascript.run(KeepAwakeScript.repairScript(), timeout: promptTimeout)
        switch KeepAwakeScript.classify(status: result.status, stdout: result.stdout, stderr: result.stderr,
                                        timedOut: result.timedOut) {
        case .cancelled:
            log("keep-awake: repair cancelled by the user")
            throw KeepAwakeError.userCancelled
        case .failed(let message):
            log("keep-awake: repair failed: \(message)")
            throw KeepAwakeError.authorizationFailed(message)
        case .ok:
            break
        }
        let off = await waitUntil(timeout: releaseWait) { KeepAwakeSystemInfo.sleepDisabled() != true }
        guard off else {
            log("keep-awake: repair: SleepDisabled is still on after pmset -a disablesleep 0")
            throw KeepAwakeError.authorizationFailed("SleepDisabled is still on")
        }
        removeStaleState(paths)
        log("keep-awake: repair: sleep restored (SleepDisabled=0)")
    }

    // MARK: Additions (app integration)

    /// IOPMrootDomain SleepDisabled (read-only; nil if unreadable).
    public static func sleepDisabled() -> Bool? { KeepAwakeSystemInfo.sleepDisabled() }

    /// Show the "還原睡眠設定" banner: SleepDisabled is on, no guard of ours runs, and either the RestoreJournal says
    /// we switched it on or a guard state file says so (guard killed, Mac rebooted).
    public static func needsRepair(journalKeepAwakeActive: Bool = false) -> Bool {
        guard KeepAwakeSystemInfo.sleepDisabled() == true, !isActive else { return false }
        if journalKeepAwakeActive { return true }
        let paths = currentPaths()
        guard let st = KeepAwakeStateFile.load(paths.state.path), st.restoreOnExit else { return false }
        return !KeepAwakeProcess.isGuard(st.guardPID, fifo: paths.fifo.path)
    }

    /// Why enable / repair would refuse in this process (SLAPPER_SAFE_MODE / SLAPPER_MUTE), nil when allowed.
    public static var refusalReason: String? {
        KeepAwakePolicy.refusal(environment: ProcessInfo.processInfo.environment)
    }

    /// Folder of keepawake-guard.json / .fifo. Default: <SLAPPER_SUPPORT_DIR or ~/Library/Application
    /// Support>/Slapper (the RestoreJournal's folder). Set it before enable() to follow another journal location;
    /// nil restores the default.
    public static var stateDirectory: URL? {
        get { lock.withLock { directoryOverride } ?? defaultPaths().directory }
        set { lock.withLock { directoryOverride = newValue } }
    }

    /// Decision log lines (the app routes them to its LineLogger).
    public static var onLog: (@Sendable (String) -> Void)? {
        get { lock.withLock { logSink } }
        set { lock.withLock { logSink = newValue } }
    }

    // MARK: Internals

    /// enable()'s refusal check (unit-tested instead of enable itself).
    static func preflight(environment: [String: String]) throws {
        if let why = KeepAwakePolicy.refusal(environment: environment) {
            log("keep-awake: enable refused (\(why))")
            throw KeepAwakeError.disabledBySafeMode
        }
    }

    private static func performEnable() async throws {
        if isActive {
            log("keep-awake: guard already active")
            return
        }
        await waitForReleasedGuard()
        if let reason = KeepAwakeGuardCore.environmentReason(battery: KeepAwakeSystemInfo.battery(),
                                                             thermal: ProcessInfo.processInfo.thermalState) {
            log("keep-awake: not starting (\(reason)); no prompt")
            throw KeepAwakeError.guardDidNotStart
        }
        let paths = currentPaths()
        if let st = KeepAwakeStateFile.load(paths.state.path), st.appPID != getpid(),
           KeepAwakeProcess.isGuard(st.guardPID, fifo: paths.fifo.path), KeepAwakeProcess.isAlive(st.appPID) {
            log("keep-awake: another Slapper (pid \(st.appPID)) holds guard pid \(st.guardPID); not starting a second")
            throw KeepAwakeError.guardDidNotStart
        }
        guard let exe = KeepAwakeProcess.ownExecutablePath() else {
            log("keep-awake: cannot resolve the app executable")
            throw KeepAwakeError.guardDidNotStart
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: paths.directory, withIntermediateDirectories: true)
            try fm.createDirectory(at: paths.logDirectory, withIntermediateDirectories: true)
        } catch {
            log("keep-awake: cannot create \(paths.directory.path): \(error)")
            throw KeepAwakeError.guardDidNotStart
        }
        unlink(paths.fifo.path)                          // stale FIFO (or anything else at that name)
        guard mkfifo(paths.fifo.path, 0o600) == 0 else {
            log("keep-awake: mkfifo failed (errno \(errno))")
            throw KeepAwakeError.guardDidNotStart
        }
        let args = KeepAwakeGuardArguments(appPID: getpid(), fifoPath: paths.fifo.path, statePath: paths.state.path,
                                           logPath: paths.log.path)
        let script: String
        do {
            script = try KeepAwakeScript.enableScript(executable: exe, arguments: args)
        } catch {
            log("keep-awake: refusing to build the admin command (\(error))")
            throw KeepAwakeError.guardDidNotStart
        }
        log("keep-awake: asking for administrator approval to start the guard")
        let result = await KeepAwakeOsascript.run(script, timeout: promptTimeout) { p in
            lock.withLock { promptProcess = p }
        }
        let withdrawn = lock.withLock { () -> Bool in
            promptProcess = nil
            return cancelRequested
        }
        let outcome = KeepAwakeScript.classify(status: result.status, stdout: result.stdout, stderr: result.stderr,
                                               timedOut: result.timedOut)
        if withdrawn {
            // disable() came first. The password may have been accepted just before the prompt was withdrawn
            // (output lost), so release whatever guard shows up.
            var launched: pid_t?
            if case .ok(let out) = outcome { launched = KeepAwakeScript.parseGuardPID(out) }
            await releaseLaunchedGuard(launched, paths: paths)
            log("keep-awake: enable cancelled (disable requested)")
            throw KeepAwakeError.userCancelled
        }
        switch outcome {
        case .cancelled:
            log("keep-awake: cancelled by the user")
            throw KeepAwakeError.userCancelled
        case .failed(let message):
            log("keep-awake: administrator approval failed: \(message)")
            throw KeepAwakeError.authorizationFailed(message)
        case .ok(let out):
            try await waitForGuard(launchedPID: KeepAwakeScript.parseGuardPID(out), paths: paths)
        }
    }

    /// Polls ≤ 10 s until SleepDisabled reads true with the guard alive.
    private static func waitForGuard(launchedPID: pid_t?, paths: KeepAwakePaths) async throws {
        var pid = launchedPID
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(startTimeout * 1e9)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if pid == nil { pid = ownGuardStatePID(paths) }
            if lock.withLock({ cancelRequested }) {
                await releaseLaunchedGuard(pid, paths: paths)
                log("keep-awake: enable cancelled (disable requested)")
                throw KeepAwakeError.userCancelled
            }
            if let p = pid {
                guard KeepAwakeProcess.isAlive(p) else {
                    log("keep-awake: guard pid \(p) exited before SleepDisabled turned on (see \(paths.log.path))")
                    throw KeepAwakeError.guardDidNotStart
                }
                if KeepAwakeSystemInfo.sleepDisabled() == true {
                    lock.withLock { activePID = p; releasedPID = nil }
                    log("keep-awake: on (guard pid \(p), SleepDisabled=1)")
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let p = pid, KeepAwakeProcess.isAlive(p) { await releaseLaunchedGuard(p, paths: paths) }
        log("keep-awake: SleepDisabled did not turn on within \(Int(startTimeout)) s")
        throw KeepAwakeError.guardDidNotStart
    }

    /// Sends "release" to a guard enable() started but must not keep. A guard that is still starting has not
    /// opened its FIFO yet, so this retries for up to `releaseWait` seconds (returns early once the guard is gone).
    private static func releaseLaunchedGuard(_ pid: pid_t?, paths: KeepAwakePaths) async {
        var delivered = false
        _ = await waitUntil(timeout: releaseWait) {
            if KeepAwakeProcess.sendRelease(paths.fifo.path) { delivered = true; return true }
            if let p = pid { return !KeepAwakeProcess.isAlive(p) }
            return false
        }
        let target = pid ?? ownGuardStatePID(paths)
        lock.withLock {
            if let target { releasedPID = target }
            activePID = nil
        }
        if delivered { log("keep-awake: released the guard enable() had started\(target.map { " (pid \($0))" } ?? "")") }
    }

    /// A guard we asked to release may still be finishing; give it a moment so the next one starts clean.
    private static func waitForReleasedGuard() async {
        guard let p = lock.withLock({ releasedPID }) else { return }
        _ = await waitUntil(timeout: releaseWait) { !KeepAwakeProcess.isAlive(p) }
        lock.withLock { if releasedPID == p { releasedPID = nil } }
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1e9)
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    /// The guard pid from the state file, if that guard serves this process.
    private static func ownGuardStatePID(_ paths: KeepAwakePaths) -> pid_t? {
        guard let st = KeepAwakeStateFile.load(paths.state.path), st.appPID == getpid() else { return nil }
        return st.guardPID
    }

    /// Removes a state file whose guard is gone (after a successful repair).
    private static func removeStaleState(_ paths: KeepAwakePaths) {
        guard let st = KeepAwakeStateFile.load(paths.state.path),
              !KeepAwakeProcess.isGuard(st.guardPID, fifo: paths.fifo.path) else { return }
        KeepAwakeFiles.removeFile(paths.state.path)
    }

    static func defaultPaths() -> KeepAwakePaths {
        KeepAwakePaths.resolve(environment: ProcessInfo.processInfo.environment,
                               home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func currentPaths() -> KeepAwakePaths {
        var p = defaultPaths()
        if let dir = lock.withLock({ directoryOverride }) { p.directory = dir }
        return p
    }

    static func log(_ line: String) {
        lock.withLock { logSink }?(line)
    }
}

/// Runs /usr/bin/osascript with an argv array (no outer shell) and a hard timeout. Output is collected while it
/// runs and drained without blocking at exit, so a descendant that kept a pipe open cannot stall the caller.
enum KeepAwakeOsascript {
    struct Result {
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    static let maxOutput = 64 * 1024

    static func run(_ source: String, timeout: TimeInterval, started: ((Process) -> Void)? = nil) async -> Result {
        await run(executable: KeepAwakeScript.osascriptPath, arguments: KeepAwakeScript.osascriptArguments(source),
                  timeout: timeout, started: started)
    }

    /// `started` receives the running process (so a caller can terminate it early).
    static func run(executable: String, arguments: [String], timeout: TimeInterval,
                    started: ((Process) -> Void)? = nil) async -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let out = Pipe(), err = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = err
        let box = OutputBox()
        out.fileHandleForReading.readabilityHandler = { h in box.append(h.availableData, error: false) }
        err.fileHandleForReading.readabilityHandler = { h in box.append(h.availableData, error: true) }
        return await withCheckedContinuation { (cont: CheckedContinuation<Result, Never>) in
            p.terminationHandler = { proc in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                box.append(drain(out.fileHandleForReading.fileDescriptor), error: false)
                box.append(drain(err.fileHandleForReading.fileDescriptor), error: true)
                try? out.fileHandleForReading.close()
                try? err.fileHandleForReading.close()
                let (o, e, t) = box.snapshot()
                cont.resume(returning: Result(status: proc.terminationStatus, stdout: o, stderr: e, timedOut: t))
            }
            do {
                try p.run()
            } catch {
                p.terminationHandler = nil
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: Result(status: -1, stdout: "", stderr: "\(error)", timedOut: false))
                return
            }
            started?(p)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard p.isRunning else { return }
                box.markTimedOut()
                p.terminate()
            }
        }
    }

    /// Whatever is buffered right now (never waits for EOF).
    private static func drain(_ fd: Int32) -> Data {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while data.count < maxOutput {
            let n = read(fd, &buf, buf.count)
            if n > 0 { data.append(contentsOf: buf[0..<n]); continue }
            if n < 0 && errno == EINTR { continue }
            break
        }
        return data
    }

    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        private var timedOut = false

        func append(_ d: Data, error: Bool) {
            guard !d.isEmpty else { return }
            lock.withLock {
                if error { if err.count < maxOutput { err.append(d) } } else if out.count < maxOutput { out.append(d) }
            }
        }

        func markTimedOut() { lock.withLock { timedOut = true } }

        func snapshot() -> (String, String, Bool) {
            lock.withLock { (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self), timedOut) }
        }
    }
}
