// KeepAwakeFilesTests.swift — paths, the guard state record, the root-safe file operations (in a temporary
// folder), FIFO line splitting, battery parsing, process helpers. Read-only towards the system.
import Foundation
import IOKit.ps
import Testing
@testable import SlapSecurity

@Suite("Keep Awake — paths and state file")
struct KeepAwakePathsTests {
    private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

    @Test("default paths: Application Support/Slapper and Logs/Slapper")
    func defaults() {
        let p = KeepAwakePaths.resolve(environment: [:], home: home)
        #expect(p.fifo.path == "/Users/someone/Library/Application Support/Slapper/keepawake-guard.fifo")
        #expect(p.state.path == "/Users/someone/Library/Application Support/Slapper/keepawake-guard.json")
        #expect(p.log.path == "/Users/someone/Library/Logs/Slapper/keepawake-guard.log")
    }

    @Test("SLAPPER_SUPPORT_DIR and SLAPPER_LOG_DIR redirect them (blank values ignored)")
    func overrides() {
        let p = KeepAwakePaths.resolve(environment: ["SLAPPER_SUPPORT_DIR": "/tmp/check support", "SLAPPER_LOG_DIR": "/tmp/check logs"],
                                       home: home)
        #expect(p.state.path == "/tmp/check support/Slapper/keepawake-guard.json")
        #expect(p.fifo.path == "/tmp/check support/Slapper/keepawake-guard.fifo")
        #expect(p.log.path == "/tmp/check logs/keepawake-guard.log")
        let blank = KeepAwakePaths.resolve(environment: ["SLAPPER_SUPPORT_DIR": "  ", "SLAPPER_LOG_DIR": ""], home: home)
        #expect(blank == KeepAwakePaths.resolve(environment: [:], home: home))
        let tilde = KeepAwakePaths.resolve(environment: ["SLAPPER_SUPPORT_DIR": "~/x"], home: home)
        #expect(tilde.directory.path.hasSuffix("/x/Slapper") && !tilde.directory.path.contains("~"))
    }

    @Test("every resolved path is acceptable to the guard's parser")
    func pathsParse() {
        let p = KeepAwakePaths.resolve(environment: [:], home: home)
        for path in [p.fifo.path, p.state.path, p.log.path] { #expect(KeepAwakeGuardArguments.isAcceptablePath(path)) }
    }

    @Test("state record round-trips (ISO 8601, sorted keys)")
    func codec() throws {
        let s = KeepAwakeGuardState(guardPID: 10, appPID: 20, startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                    sleepDisabledBefore: false, restoreOnExit: true, adopted: false, phase: .holding)
        let data = KeepAwakeStateFile.encode(s)
        #expect(KeepAwakeStateFile.decode(data) == s)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"phase\":\"holding\"") && text.contains("2027-01-15T08:00:00Z"))
        #expect(KeepAwakeStateFile.decode(Data("{\"guardPID\":1}".utf8)) == nil)
        #expect(KeepAwakeStateFile.decode(Data("garbage".utf8)) == nil)
    }
}

@Suite("Keep Awake — root-safe file operations")
struct KeepAwakeFileOpsTests {
    private let me: KeepAwakeFiles.Owner = (getuid(), getgid())

    @Test("atomic write replaces the file and never follows a final symlink")
    func atomicWrite() throws {
        let t = try TempFolder()
        defer { t.cleanUp() }
        let path = t.file("state.json")
        #expect(KeepAwakeFiles.writeAtomically(Data("one".utf8), to: path, owner: me))
        #expect(KeepAwakeFiles.writeAtomically(Data("two".utf8), to: path, owner: me))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "two")
        #expect(try FileManager.default.contentsOfDirectory(atPath: t.path) == ["state.json"], "no temp file left")

        let victim = t.file("victim.txt")
        #expect(FileManager.default.createFile(atPath: victim, contents: Data("keep".utf8)))
        let link = t.file("link.json")
        #expect(symlink(victim, link) == 0)
        #expect(KeepAwakeFiles.writeAtomically(Data("new".utf8), to: link, owner: me))
        #expect(try String(contentsOfFile: victim, encoding: .utf8) == "keep", "symlink target untouched")
        var st = stat()
        #expect(lstat(link, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG, "the link itself was replaced")
    }

    @Test("refuses symlinked, foreign-owned-looking or world-writable folders")
    func trustedFolders() throws {
        let t = try TempFolder()
        defer { t.cleanUp() }
        #expect(KeepAwakeFiles.isTrustedDirectory(t.path, owner: getuid()))
        #expect(!KeepAwakeFiles.isTrustedDirectory(t.path, owner: getuid() &+ 1), "owned by someone else")
        #expect(!KeepAwakeFiles.isTrustedDirectory(t.file("missing"), owner: getuid()))

        let real = t.file("real")
        try FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: false)
        let linked = t.file("linked")
        #expect(symlink(real, linked) == 0)
        #expect(!KeepAwakeFiles.isTrustedDirectory(linked, owner: getuid()))
        #expect(!KeepAwakeFiles.writeAtomically(Data("x".utf8), to: linked + "/state.json", owner: me))
        #expect(!FileManager.default.fileExists(atPath: real + "/state.json"))

        let open = t.file("open")
        try FileManager.default.createDirectory(atPath: open, withIntermediateDirectories: false)
        #expect(chmod(open, 0o777) == 0)
        #expect(!KeepAwakeFiles.isTrustedDirectory(open, owner: getuid()))
        #expect(KeepAwakeFiles.openLog(open + "/guard.log", owner: me) == -1)
    }

    @Test("log opens for append, refuses a symlink")
    func log() throws {
        let t = try TempFolder()
        defer { t.cleanUp() }
        let path = t.file("guard.log")
        for word in ["a\n", "b\n"] {
            let fd = KeepAwakeFiles.openLog(path, owner: me)
            #expect(fd >= 0)
            _ = Array(word.utf8).withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            close(fd)
        }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "a\nb\n")
        let link = t.file("link.log")
        #expect(symlink(path, link) == 0)
        #expect(KeepAwakeFiles.openLog(link, owner: me) == -1)
    }

    @Test("state load refuses symlinks and oversized files; removeFile only removes regular files")
    func loadAndRemove() throws {
        let t = try TempFolder()
        defer { t.cleanUp() }
        let s = KeepAwakeGuardState(guardPID: 10, appPID: 20, startedAt: Date(timeIntervalSince1970: 0),
                                    sleepDisabledBefore: nil, restoreOnExit: false, adopted: false, phase: .starting)
        let path = t.file("state.json")
        #expect(KeepAwakeFiles.writeAtomically(KeepAwakeStateFile.encode(s), to: path, owner: me))
        #expect(KeepAwakeStateFile.load(path) == s)
        let link = t.file("link.json")
        #expect(symlink(path, link) == 0)
        #expect(KeepAwakeStateFile.load(link) == nil)
        let big = t.file("big.json")
        #expect(FileManager.default.createFile(atPath: big, contents: Data(count: KeepAwakeStateFile.maxSize + 1)))
        #expect(KeepAwakeStateFile.load(big) == nil)

        KeepAwakeFiles.removeFile(link)                  // a symlink is not removed by the guard
        #expect(FileManager.default.fileExists(atPath: link))
        KeepAwakeFiles.removeFile(t.path)                // nor a directory
        #expect(FileManager.default.fileExists(atPath: t.path))
        KeepAwakeFiles.removeFile(path)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("FIFO open: only a real FIFO; probes and release writes")
    func fifo() throws {
        let t = try TempFolder()
        defer { t.cleanUp() }
        let path = t.file("g.fifo")
        #expect(KeepAwakeFiles.openFIFO(path, owner: getuid()) == .failure(.missing))
        #expect(!KeepAwakeProcess.sendRelease(path))
        #expect(mkfifo(path, 0o600) == 0)
        #expect(!KeepAwakeProcess.fifoHasReader(path), "no reader yet (ENXIO)")
        #expect(KeepAwakeFiles.openFIFO(path, owner: getuid() &+ 1) == .failure(.wrongOwner))
        guard case .success(let fd) = KeepAwakeFiles.openFIFO(path, owner: getuid()) else {
            Issue.record("FIFO did not open"); return
        }
        defer { close(fd) }
        #expect(KeepAwakeProcess.fifoHasReader(path))
        #expect(KeepAwakeProcess.sendRelease(path))
        var buf = [UInt8](repeating: 0, count: 64)
        let n = read(fd, &buf, buf.count)
        #expect(n == 8 && String(decoding: buf[0..<max(0, n)], as: UTF8.self) == "release\n")
        let again = read(fd, &buf, buf.count)
        let err = errno
        #expect(again == -1 && err == EAGAIN, "no EOF: the guard is its own writer")

        let file = t.file("plain")
        #expect(FileManager.default.createFile(atPath: file, contents: nil))
        #expect(KeepAwakeFiles.openFIFO(file, owner: getuid()) == .failure(.notAFIFO))
        #expect(!KeepAwakeProcess.sendRelease(file), "never writes into a regular file")
    }
}

@Suite("Keep Awake — line buffer, battery, processes")
struct KeepAwakeMiscTests {
    @Test("FIFO bytes split into trimmed lines; long lines are truncated")
    func lines() {
        var b = KeepAwakeLineBuffer()
        #expect(b.feed(Array("rel".utf8)).isEmpty)
        #expect(b.feed(Array("ease\nok\r\npart".utf8)) == ["release", "ok"])
        #expect(b.feed(Array("ial\n\n".utf8)) == ["partial", ""])
        let long = b.feed(Array(String(repeating: "z", count: 3000).utf8) + [0x0A])
        #expect(long.count == 1 && long[0].utf8.count == KeepAwakeLineBuffer.maxPending)
    }

    @Test("battery parsing from IOPS descriptions")
    func battery() {
        let batt: [String: Any] = [kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSCurrentCapacityKey: NSNumber(value: 14),
                                   kIOPSMaxCapacityKey: NSNumber(value: 100), kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue]
        #expect(KeepAwakeSystemInfo.battery(providingType: kIOPSBatteryPowerValue, sources: [batt])
                == KeepAwakeBattery(percent: 14, onBattery: true))
        #expect(KeepAwakeSystemInfo.battery(providingType: kIOPSACPowerValue, sources: [batt])
                == KeepAwakeBattery(percent: 14, onBattery: false))
        #expect(KeepAwakeSystemInfo.battery(providingType: nil, sources: [batt])
                == KeepAwakeBattery(percent: 14, onBattery: true))
        var mah = batt
        mah[kIOPSCurrentCapacityKey] = NSNumber(value: 2900)
        mah[kIOPSMaxCapacityKey] = NSNumber(value: 5800)
        #expect(KeepAwakeSystemInfo.battery(providingType: kIOPSACPowerValue, sources: [mah])?.percent == 50)
        let ups: [String: Any] = [kIOPSTypeKey: kIOPSUPSType, kIOPSCurrentCapacityKey: NSNumber(value: 5)]
        #expect(KeepAwakeSystemInfo.battery(providingType: kIOPSACPowerValue, sources: [ups]) == nil, "no internal battery")
        #expect(KeepAwakeSystemInfo.battery(providingType: kIOPSACPowerValue, sources: []) == nil)
    }

    @Test("registry bool parsing")
    func bools() {
        #expect(KeepAwakeSystemInfo.bool(NSNumber(value: 1)) == true)
        #expect(KeepAwakeSystemInfo.bool(NSNumber(value: 0)) == false)
        #expect(KeepAwakeSystemInfo.bool("Yes") == true)
        #expect(KeepAwakeSystemInfo.bool(" no ") == false)
        #expect(KeepAwakeSystemInfo.bool("maybe") == nil)
        #expect(KeepAwakeSystemInfo.bool(nil) == nil)
    }

    @Test("SleepDisabled can be read without privileges (read-only)")
    func readSleepDisabled() {
        #expect(KeepAwakeGuard.sleepDisabled() != nil)
    }

    @Test("process helpers: liveness, own executable, recycled-pid protection")
    func processes() throws {
        #expect(KeepAwakeProcess.isAlive(getpid()))
        #expect(!KeepAwakeProcess.isAlive(1), "pid 0 / 1 are never a guard or the app")
        // A root daemon (not ours): kill(pid, 0) fails with EPERM, which still means alive.
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-U", "0", "-o", "pid="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        try ps.run()
        let listing = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        let rootPID = try #require(listing.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }.first { $0 > 1 })
        #expect(kill(rootPID, 0) == -1)
        #expect(KeepAwakeProcess.isAlive(rootPID))
        #expect(!KeepAwakeProcess.isAlive(0) && !KeepAwakeProcess.isAlive(1 - 2))
        #expect(!KeepAwakeProcess.isAlive(try deadPID()))
        let own = try #require(KeepAwakeProcess.ownExecutablePath())
        #expect(own.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: own))
        #expect(KeepAwakeProcess.executablePath(of: 1) == "/sbin/launchd")
        #expect(KeepAwakeProcess.owner(of: getpid())?.uid == getuid())
        let t = try TempFolder()
        defer { t.cleanUp() }
        // A live root daemon is neither our executable nor holding our FIFO: not a guard (recycled-pid case).
        #expect(!KeepAwakeProcess.isGuard(rootPID, fifo: t.file("none.fifo")))
        #expect(!KeepAwakeProcess.isGuard(1, fifo: t.file("none.fifo")))
        #expect(!KeepAwakeProcess.isGuard(try deadPID(), fifo: t.file("none.fifo")))
    }
}
