// KeepAwakeGuardRuntime.swift — guard mode (`<exe> --slapper-keepawake-guard <app pid> <fifo> <state> <log>`, as
// root). Foundation + IOKit only: no AppKit, no UI, no network.
//
// Everything runs on one serial queue: kqueue NOTE_EXIT for the app pid (DispatchSource process source), the
// app's FIFO (opened O_RDWR so it never reads EOF; "release" ends the guard), SIGTERM/SIGINT/SIGHUP/SIGQUIT
// (release, then exit), and a 10 s check timer (app alive, battery, heat, SleepDisabled switched off by someone
// else). The exit source is armed BEFORE `disablesleep 1`, so an app that dies at any moment is noticed.
// Decisions: KeepAwakeGuardCore. Not root and no dry run → exit 77 without doing anything; bad arguments → 64.
import Darwin
import Foundation

final class KeepAwakeGuardRuntime {
    static let checkInterval: TimeInterval = 10
    static let exitUsage: Int32 = 64
    static let exitNotRoot: Int32 = 77

    let arguments: KeepAwakeGuardArguments
    private let q: DispatchQueue
    private let system: KeepAwakeSystem
    private let checkInterval: TimeInterval
    private let retryDelay: TimeInterval
    private let exitHandler: (Int32) -> Void
    private let echo: ((String) -> Void)?
    private let startNote: String?

    // queue-confined
    private var core: KeepAwakeGuardCore?
    private var sources: [DispatchSourceProtocol] = []
    private var fifoFD: Int32 = -1
    private var logFD: Int32 = -1
    private var lines = KeepAwakeLineBuffer()
    private var owner: KeepAwakeFiles.Owner = (getuid(), getgid())
    private var thermalObserver: NSObjectProtocol?
    private var ended = false

    /// `exit` is called once, on the queue, after the guard has finished (production: Darwin.exit).
    /// `echo` also receives every log line (tests; production uses stderr, which do shell script sends to /dev/null).
    init(arguments: KeepAwakeGuardArguments, system: KeepAwakeSystem, queue: DispatchQueue,
         checkInterval: TimeInterval = KeepAwakeGuardRuntime.checkInterval, retryDelay: TimeInterval = 1,
         echo: ((String) -> Void)? = nil, startNote: String? = nil, exit: @escaping (Int32) -> Void) {
        self.arguments = arguments; self.system = system; q = queue; self.checkInterval = checkInterval
        self.retryDelay = retryDelay; self.echo = echo; self.startNote = startNote; exitHandler = exit
    }

    // MARK: Production entry

    static func runGuardMode(arguments: [String]) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let args: KeepAwakeGuardArguments
        switch KeepAwakeGuardArguments.parse(arguments) {
        case .success(let a): args = a
        case .failure(let e):
            FileHandle.standardError.write(Data("keepawake-guard: bad arguments (\(e)); usage: \(KeepAwakeGuard.argument) <app pid> [<fifo> [<state> [<log>]]]\n".utf8))
            exit(exitUsage)
        }
        let dryRun = KeepAwakePolicy.guardDryRun(environment: ProcessInfo.processInfo.environment)
        let q = DispatchQueue(label: "com.biomotion.slapper.keepawake-guard")
        var runtime: KeepAwakeGuardRuntime?
        let log: (String) -> Void = { line in runtime?.log(line) }
        let system: KeepAwakeSystem = dryRun ? DryRunKeepAwakeSystem(log: log) : LiveKeepAwakeSystem(log: log)
        let rt = KeepAwakeGuardRuntime(arguments: args, system: system, queue: q,
                                       startNote: dryRun ? "dry run: pmset is never started" : nil,
                                       exit: { code in exit(code) })
        runtime = rt
        guard geteuid() == 0 || dryRun else {
            q.sync {
                rt.openLog()
                rt.log("not running as root (euid \(geteuid())); nothing done")
            }
            exit(exitNotRoot)
        }
        _ = setsid()                                     // no controlling terminal, own process group
        umask(0o022)
        for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] { signal(sig, SIG_IGN) }
        rt.installSignalSources([SIGTERM, SIGINT, SIGHUP, SIGQUIT])
        rt.start()
        dispatchMain()
    }

    // MARK: Lifecycle

    /// Sets everything up on the queue and starts holding.
    func start() {
        q.async { self.startOnQueue() }
    }

    /// Signal sources ending the guard (the caller set the signals to SIG_IGN).
    func installSignalSources(_ signals: [Int32]) {
        q.async { self.addSignalSources(signals) }
    }

    private func addSignalSources(_ signals: [Int32]) {
        for sig in signals {
            let s = DispatchSource.makeSignalSource(signal: sig, queue: q)
            s.setEventHandler { [weak self] in self?.end(.signal(sig)) }
            s.resume()
            sources.append(s)
        }
    }

    private func startOnQueue() {
        let appPID = arguments.appPID
        if let o = KeepAwakeProcess.owner(of: appPID) { owner = o }
        openLog()
        log("started by uid \(getuid()) euid \(geteuid()) for app pid \(appPID) (owner uid \(owner.uid))")
        if let startNote { log(startNote) }

        let c = KeepAwakeGuardCore(appPID: appPID, system: system, retryDelay: retryDelay,
                                   persist: { [weak self] s in self?.persist(s) },
                                   log: { [weak self] l in self?.log(l) })
        core = c

        // Exit watch first (kqueue NOTE_EXIT); core.start re-checks liveness after it is armed.
        let ps = DispatchSource.makeProcessSource(identifier: appPID, eventMask: .exit, queue: q)
        ps.setEventHandler { [weak self] in self?.end(.appExited) }
        ps.resume()
        sources.append(ps)

        if let fifo = arguments.fifoPath {
            switch KeepAwakeFiles.openFIFO(fifo, owner: owner.uid) {
            case .success(let fd):
                fifoFD = fd
                let rs = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
                rs.setEventHandler { [weak self] in self?.drainFIFO() }
                rs.resume()
                sources.append(rs)
            case .failure(let e):
                log("release FIFO unusable (\(e)); still ends on app exit, battery and heat")
            }
        }

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + checkInterval, repeating: checkInterval, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        sources.append(t)

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.q.async { self.check() }
        }

        if !c.start(adoptStale: adoptStale()) || c.isFinished { shutdown() }
    }

    /// A state file left by a dead guard that was going to restore SleepDisabled.
    private func adoptStale() -> Bool {
        guard let path = arguments.statePath, let old = KeepAwakeStateFile.load(path),
              old.guardPID != getpid(), old.restoreOnExit else { return false }
        if KeepAwakeProcess.isAlive(old.guardPID), KeepAwakeProcess.executablePath(of: old.guardPID)
            == KeepAwakeProcess.executablePath(of: getpid()) {
            log("an earlier guard (pid \(old.guardPID)) is still running; not adopting its setting")
            return false
        }
        return true
    }

    private func check() {
        guard let c = core, !ended else { return }
        c.check()
        if c.isFinished { shutdown() }
    }

    private func end(_ reason: KeepAwakeReleaseReason) {
        guard let c = core, !ended else { return }
        c.finish(reason)
        shutdown()
    }

    private func drainFIFO() {
        guard fifoFD >= 0, let c = core else { return }
        var buf = [UInt8](repeating: 0, count: 256)
        while !c.isFinished {
            let n = read(fifoFD, &buf, buf.count)
            if n > 0 {
                for line in lines.feed(Array(buf[0..<n])) { c.handleLine(line) }
                continue
            }
            if n < 0 && errno == EINTR { continue }
            break                                        // EAGAIN (drained) or nothing more
        }
        if c.isFinished { shutdown() }
    }

    private func shutdown() {
        guard !ended else { return }
        ended = true
        for s in sources { s.cancel() }
        sources.removeAll()
        if let o = thermalObserver { NotificationCenter.default.removeObserver(o) }
        thermalObserver = nil
        if fifoFD >= 0 { close(fifoFD); fifoFD = -1 }
        let code: Int32 = core?.restoreSucceeded == false ? 1 : 0
        log("exit \(code)")
        if logFD >= 0 { close(logFD); logFD = -1 }
        exitHandler(code)
    }

    // MARK: Files

    private func persist(_ state: KeepAwakeGuardState?) {
        guard let path = arguments.statePath else { return }
        if let state {
            if !KeepAwakeFiles.writeAtomically(KeepAwakeStateFile.encode(state), to: path, owner: owner) {
                log("could not write the state file (folder missing, not ours, or world-writable)")
            }
        } else {
            KeepAwakeFiles.removeFile(path)
        }
    }

    fileprivate func openLog() {
        guard logFD < 0, let path = arguments.logPath else { return }
        logFD = KeepAwakeFiles.openLog(path, owner: owner)
    }

    fileprivate func log(_ message: String) {
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        let line = "\(stamp) keepawake-guard pid \(getpid()) app \(arguments.appPID): \(message)\n"
        let data = Array(line.utf8)
        if logFD >= 0 { _ = data.withUnsafeBytes { write(logFD, $0.baseAddress, $0.count) } }
        if let echo {
            echo(message)
        } else {
            _ = data.withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress, $0.count) }
        }
    }
}
