// KeepAwakeRuntimeTests.swift — the guard's plumbing in-process, without root and without pmset: a real FIFO in a
// temporary folder, a real kqueue exit watch on a /bin/sleep child standing in for the app, the real state and log
// files — and FakeKeepAwakeSystem instead of the system. Every child is terminated by the test (and exits by
// itself after 20 s anyway); the runtime's exit handler only records the code.
import Foundation
import Testing
@testable import SlapSecurity

private struct RuntimeRig {
    let folder: TempFolder
    let standIn: StandInApp
    let system: FakeKeepAwakeSystem
    let lines = LockedBox<String>()
    let exits = LockedBox<Int32>()
    let runtime: KeepAwakeGuardRuntime
    var fifo: String { folder.file(KeepAwakePaths.fifoName) }
    var state: String { folder.file(KeepAwakePaths.stateName) }
    var log: String { folder.file(KeepAwakePaths.logName) }

    init(sleepDisabled: Bool = false, makeFIFO: Bool = true, prepare: (TempFolder) throws -> Void = { _ in }) throws {
        folder = try TempFolder()
        standIn = try StandInApp()
        system = FakeKeepAwakeSystem(sleepDisabled: sleepDisabled)
        let fifoPath = folder.file(KeepAwakePaths.fifoName)
        if makeFIFO { #expect(mkfifo(fifoPath, 0o600) == 0) }
        try prepare(folder)
        let args = KeepAwakeGuardArguments(appPID: standIn.pid, fifoPath: fifoPath,
                                           statePath: folder.file(KeepAwakePaths.stateName),
                                           logPath: folder.file(KeepAwakePaths.logName))
        let lines = lines, exits = exits
        runtime = KeepAwakeGuardRuntime(arguments: args, system: system,
                                        queue: DispatchQueue(label: "test.keepawake-guard"),
                                        checkInterval: 0.2, retryDelay: 0,
                                        echo: { lines.append($0) }, exit: { exits.append($0) })
    }

    func loadState() -> KeepAwakeGuardState? { KeepAwakeStateFile.load(state) }
    func logText() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }

    func tearDown() {
        standIn.stop()
        folder.cleanUp()
    }
}

@Suite("Keep Awake — guard runtime (fake pmset, real FIFO / kqueue)", .serialized)
struct KeepAwakeRuntimeTests {
    @Test("holds, writes its state, and releases on \"release\" from the FIFO", .timeLimit(.minutes(1)))
    func fifoRelease() throws {
        let rig = try RuntimeRig()
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.loadState()?.phase == .holding })
        let s = try #require(rig.loadState())
        #expect(s.appPID == rig.standIn.pid && s.guardPID == getpid() && s.restoreOnExit && !s.adopted)
        #expect(rig.system.calls == [true])
        #expect(KeepAwakeProcess.fifoHasReader(rig.fifo), "the guard keeps its FIFO open")
        #expect(KeepAwakeProcess.isGuard(rig.standIn.pid, fifo: rig.fifo), "pid alive + FIFO reader")

        var st = stat()
        #expect(stat(rig.state, &st) == 0 && st.st_mode & 0o022 == 0 && st.st_uid == getuid(), "not group/world-writable, ours")

        #expect(KeepAwakeProcess.sendRelease(rig.fifo))
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
        #expect(rig.loadState() == nil, "state removed after the restore")
        #expect(!KeepAwakeProcess.fifoHasReader(rig.fifo), "FIFO closed at exit")
        #expect(!KeepAwakeProcess.sendRelease(rig.fifo), "nobody listens any more (ENXIO)")
        let log = rig.logText()
        #expect(log.contains("holding: SleepDisabled before=0 now=1"))
        #expect(log.contains("ending (release requested): SleepDisabled restored to 0"))
        #expect(log.contains("exit 0"))
        #expect(rig.standIn.process.isRunning, "the stand-in app is untouched")
    }

    @Test("app exit (kqueue NOTE_EXIT) restores at once", .timeLimit(.minutes(1)))
    func appExit() throws {
        let rig = try RuntimeRig()
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.system.calls == [true] })
        kill(rig.standIn.pid, SIGKILL)                   // like a crash / kill -9 of the app
        #expect(waitFor(3) { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
        #expect(rig.lines.all.contains { $0.contains("ending (app exited)") })
        #expect(rig.loadState() == nil)
    }

    @Test("FIFO garbage and partial lines are ignored; a split \"release\" still counts", .timeLimit(.minutes(1)))
    func fifoLines() throws {
        let rig = try RuntimeRig()
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.system.calls == [true] })
        let fd = open(rig.fifo, O_WRONLY | O_NONBLOCK)
        #expect(fd >= 0)
        defer { close(fd) }
        func send(_ s: String) { _ = Array(s.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
        send(String(repeating: "x", count: 5000) + "\n")
        send("hello\nRELEASE\n")
        usleep(200_000)
        #expect(rig.exits.all.isEmpty)
        send("rel")
        usleep(100_000)
        #expect(rig.exits.all.isEmpty)
        send("ease\r\n")
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
    }

    @Test("a regular file or a symlink at the FIFO path is refused; app exit still releases", .timeLimit(.minutes(1)),
          arguments: ["file", "symlink"])
    func unsafeFIFO(_ kind: String) throws {
        let rig = try RuntimeRig(makeFIFO: false) { folder in
            let path = folder.file(KeepAwakePaths.fifoName)
            if kind == "file" {
                #expect(FileManager.default.createFile(atPath: path, contents: Data("release\n".utf8)))
            } else {
                let real = folder.file("real.fifo")
                #expect(mkfifo(real, 0o600) == 0)
                #expect(symlink(real, path) == 0)
            }
        }
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.system.calls == [true] })
        #expect(rig.lines.all.contains { $0.contains("release FIFO unusable (notAFIFO)") })
        #expect(rig.exits.all.isEmpty)
        rig.standIn.stop()
        #expect(waitFor(3) { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
    }

    @Test("adopts SleepDisabled left on by a dead guard's state file", .timeLimit(.minutes(1)))
    func adoption() throws {
        let dead = try deadPID()
        let rig = try RuntimeRig(sleepDisabled: true) { folder in
            let stale = KeepAwakeGuardState(guardPID: dead, appPID: dead, startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                            sleepDisabledBefore: false, restoreOnExit: true, adopted: false, phase: .holding)
            #expect(KeepAwakeFiles.writeAtomically(KeepAwakeStateFile.encode(stale), to: folder.file(KeepAwakePaths.stateName),
                                                   owner: (getuid(), getgid())))
        }
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.loadState()?.adopted == true })
        #expect(rig.system.calls.isEmpty, "already on: no disablesleep 1")
        #expect(KeepAwakeProcess.sendRelease(rig.fifo))
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls == [false], "the adopted setting is restored")
    }

    @Test("the user's own SleepDisabled=1 (no stale state) is left alone", .timeLimit(.minutes(1)))
    func usersSetting() throws {
        let rig = try RuntimeRig(sleepDisabled: true)
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.loadState()?.phase == .holding })
        #expect(rig.loadState()?.restoreOnExit == false)
        #expect(KeepAwakeProcess.sendRelease(rig.fifo))
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls.isEmpty)
        #expect(rig.system.sleepDisabled() == true)
    }

    @Test("periodic check: low battery ends holding", .timeLimit(.minutes(1)))
    func lowBattery() throws {
        let rig = try RuntimeRig()
        defer { rig.tearDown() }
        rig.system.setBattery(KeepAwakeBattery(percent: 50, onBattery: true))
        rig.runtime.start()
        #expect(waitFor { rig.system.calls == [true] })
        rig.system.setBattery(KeepAwakeBattery(percent: 12, onBattery: true))
        #expect(waitFor(3) { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
        #expect(rig.logText().contains("low battery (12 %, on battery)"))
    }

    @Test("a world-writable folder gets no state or log file, the guard still works", .timeLimit(.minutes(1)))
    func untrustedFolder() throws {
        let rig = try RuntimeRig { folder in #expect(chmod(folder.path, 0o777) == 0) }
        defer { rig.tearDown() }
        rig.runtime.start()
        #expect(waitFor { rig.system.calls == [true] })
        #expect(!FileManager.default.fileExists(atPath: rig.state))
        #expect(!FileManager.default.fileExists(atPath: rig.log))
        #expect(rig.lines.all.contains { $0.contains("could not write the state file") })
        #expect(KeepAwakeProcess.sendRelease(rig.fifo))
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls == [true, false])
    }

    @Test("app already gone at start: nothing is changed", .timeLimit(.minutes(1)))
    func appGoneAtStart() throws {
        let rig = try RuntimeRig()
        defer { rig.tearDown() }
        rig.standIn.stop()
        rig.runtime.start()
        #expect(waitFor { rig.exits.all == [0] })
        #expect(rig.system.calls.isEmpty)
        #expect(rig.loadState() == nil)
    }
}
