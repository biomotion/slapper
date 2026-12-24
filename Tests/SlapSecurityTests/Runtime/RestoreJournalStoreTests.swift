// RestoreJournalStoreTests.swift — the restore journal on disk: location overrides, atomic 0600 writes, empty =
// removed, unreadable files moved aside, owner liveness (dead pid, recycled pid). Temporary folders only.
import Darwin
import Foundation
import Testing
@testable import SlapSecurity

private func mode(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
}

private func sample(pid: Int32 = 4242) -> RestoreJournal {
    var j = RestoreJournal(ownerPID: pid, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    j.volume = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.35, muted: true)
    var w = WallpaperRecord(screenID: "37D8832A-2D66-02CA-B9F7-8F30A301B230",
                            imageURL: URL(fileURLWithPath: "/System/Library/Desktop Pictures/x.heic"), scaling: 3,
                            allowClipping: true, fillColorRGBA: [0, 0, 0, 1])
    w.appliedURL = URL(fileURLWithPath: "/tmp/slapper-alarm-wallpaper-v1-640x400.png")
    j.wallpapers = [w]
    j.ownerExecutable = "/Applications/Slapper.app/Contents/MacOS/Slapper"
    return j
}

@Suite("RestoreJournalStore")
struct RestoreJournalStoreTests {
    @Test("default location: SLAPPER_RESTORE_JOURNAL > SLAPPER_SUPPORT_DIR > Application Support")
    func defaultLocation() {
        let explicit = RestoreJournalStore.defaultURL(environment: ["SLAPPER_RESTORE_JOURNAL": "/tmp/check/j.json",
                                                                    "SLAPPER_SUPPORT_DIR": "/tmp/support"])
        #expect(explicit.path == "/tmp/check/j.json")
        let support = RestoreJournalStore.defaultURL(environment: ["SLAPPER_SUPPORT_DIR": "/tmp/support", "SLAPPER_RESTORE_JOURNAL": " "])
        #expect(support.path == "/tmp/support/Slapper/restore-journal.json")
        let real = RestoreJournalStore.defaultURL(environment: [:])
        #expect(real.path.hasSuffix("/Library/Application Support/Slapper/restore-journal.json"))
        #expect(RestoreJournalStore.url(applicationSupport: URL(fileURLWithPath: "/x")).path == "/x/Slapper/restore-journal.json")
    }

    @Test("save writes 0600 atomically (no temp file left) and load round-trips every field")
    func saveLoad() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("Slapper/restore-journal.json")
        let j = sample()
        try RestoreJournalStore.save(j, to: url)
        #expect(mode(url) == 0o600)
        #expect(RestoreJournalStore.load(from: url) == j)
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["restore-journal.json"])
        #expect(mode(url.deletingLastPathComponent()) == 0o700)          // folder created private
    }

    @Test("rewriting a world-readable file leaves it 0600")
    func tightensPermissions() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try RestoreJournalStore.save(sample(), to: url)
        #expect(mode(url) == 0o600)
    }

    @Test("an empty journal removes the file; saving an empty one where none exists creates nothing")
    func emptyRemoves() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        try RestoreJournalStore.save(sample(), to: url)
        try RestoreJournalStore.save(RestoreJournal(ownerPID: getpid()), to: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try RestoreJournalStore.save(RestoreJournal(ownerPID: getpid()), to: url)
        #expect(dir.entries.isEmpty)
        #expect(RestoreJournalStore.remove(at: url) == false)
    }

    @Test("missing, unreadable and valid contents are told apart")
    func contents() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        #expect(RestoreJournalStore.contents(of: url) == .missing)
        #expect(RestoreJournalStore.load(from: url) == nil)
        try Data("{ not json".utf8).write(to: url)
        #expect(RestoreJournalStore.contents(of: url) == .unreadable)
        #expect(RestoreJournalStore.load(from: url) == nil)
        try RestoreJournalStore.save(sample(), to: url)
        #expect(RestoreJournalStore.contents(of: url) == .journal(sample()))
        #expect(RestoreJournalStore.remove(at: url) == true)
    }

    @Test("journals written before appliedURL / ownerExecutable existed still decode")
    func backwardCompatible() throws {
        let old = """
        {"ownerPID": 77, "createdAt": "2027-01-15T08:00:00Z", "keepAwakeActive": false,
         "volume": {"deviceUID": "BuiltInSpeakerDevice", "volume": 0.5, "muted": false},
         "wallpapers": [{"screenID": "S1", "imageURL": "file:///System/Library/Desktop%20Pictures/x.heic"}]}
        """
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        try Data(old.utf8).write(to: url)
        let j = try #require(RestoreJournalStore.load(from: url))
        #expect(j.ownerPID == 77 && j.ownerExecutable == nil && j.wallpapers.first?.appliedURL == nil)
        #expect(j.wallpapers.first?.imageURL.path == "/System/Library/Desktop Pictures/x.heic")
    }

    @Test("update: read-modify-write owned by this process, createdAt kept, fields of other writers kept")
    func update() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        let first = try RestoreJournalStore.update(at: url) { $0.volume = VolumeRecord(deviceUID: "D", volume: 0.2, muted: false) }
        #expect(first.ownerPID == getpid() && first.ownerExecutable == RestoreJournalStore.currentExecutable)
        #expect(first.ownerExecutable?.isEmpty == false)
        try RestoreJournalStore.update(at: url) {
            $0.wallpapers.append(WallpaperRecord(screenID: "S", imageURL: URL(fileURLWithPath: "/a.png")))
        }
        let both = try #require(RestoreJournalStore.load(from: url))
        #expect(both.volume?.deviceUID == "D" && both.wallpapers.count == 1 && both.createdAt == first.createdAt)
        try RestoreJournalStore.update(at: url) { $0.volume = nil; $0.wallpapers = [] }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(RestoreJournalStore.wasWrittenByThisProcess(url))
    }

    @Test("update over an unreadable file moves it aside instead of overwriting it")
    func updateMovesAsideUnreadable() throws {
        let dir = RuntimeTempFolder()
        let url = dir.path("restore-journal.json")
        try Data("garbage".utf8).write(to: url)
        try RestoreJournalStore.update(at: url) { $0.keepAwakeActive = true }
        let names = dir.entries
        #expect(names.contains("restore-journal.json"))
        let aside = try #require(names.first { $0.hasPrefix("restore-journal.unreadable-") })
        #expect(try String(contentsOf: dir.path(aside), encoding: .utf8) == "garbage")
    }

    @Test("isAlive: this process and its parent yes; pid 0, -1, a reaped child and pids above PID_MAX no")
    func liveness() throws {
        #expect(RestoreJournalStore.isAlive(getpid()))
        #expect(RestoreJournalStore.isAlive(getppid()))
        #expect(!RestoreJournalStore.isAlive(0))
        #expect(!RestoreJournalStore.isAlive(-1))
        #expect(!RestoreJournalStore.isAlive(pidAboveMax))
        #expect(!RestoreJournalStore.isAlive(try exitedChildPID()))
    }

    @Test("owner liveness sees through recycled pids")
    func ownerLiveness() {
        func journal(_ pid: Int32, _ exe: String?) -> RestoreJournal {
            var j = RestoreJournal(ownerPID: pid)
            j.ownerExecutable = exe
            return j
        }
        let me = getpid(), parent = getppid()
        let exe: (Int32) -> String? = { $0 == parent ? "/usr/bin/parent" : nil }
        // Our own pid: alive only if this process wrote that journal.
        #expect(RestoreJournalStore.ownerAlive(journal(me, nil), currentPID: me, wroteHere: true, executableOf: exe))
        #expect(!RestoreJournalStore.ownerAlive(journal(me, nil), currentPID: me, wroteHere: false, executableOf: exe))
        // Another live pid: alive unless it runs a different executable than recorded.
        #expect(RestoreJournalStore.ownerAlive(journal(parent, "/usr/bin/parent"), currentPID: me, wroteHere: false, executableOf: exe))
        #expect(!RestoreJournalStore.ownerAlive(journal(parent, "/Applications/Slapper.app/Contents/MacOS/Slapper"),
                                                currentPID: me, wroteHere: false, executableOf: exe))
        #expect(RestoreJournalStore.ownerAlive(journal(parent, nil), currentPID: me, wroteHere: false, executableOf: exe))
        #expect(!RestoreJournalStore.ownerAlive(journal(pidAboveMax, nil), currentPID: me, wroteHere: false, executableOf: exe))
        // Public form: a journal at a path this process never wrote, naming our pid, is a recycled pid.
        let dir = RuntimeTempFolder()
        #expect(!RestoreJournalStore.ownerAlive(journal(me, nil), at: dir.path("never-written.json")))
    }

    @Test("moveAside renames next to the original")
    func moveAside() throws {
        let dir = RuntimeTempFolder()
        let url = dir.file("restore-journal.json", "bad")
        let moved = try #require(RestoreJournalStore.moveAside(url))
        #expect(moved.deletingLastPathComponent().path == url.deletingLastPathComponent().path)
        #expect(!FileManager.default.fileExists(atPath: url.path) && FileManager.default.fileExists(atPath: moved.path))
    }

    @Test("the safety switch: SAFE_MODE or MUTE, lenient values")
    func policy() {
        #expect(SystemChangePolicy.disabledReason(["SLAPPER_SAFE_MODE": "1", "SLAPPER_MUTE": "1"]) == "SLAPPER_SAFE_MODE")
        #expect(SystemChangePolicy.disabledReason(["SLAPPER_MUTE": "yes"]) == "SLAPPER_MUTE")
        #expect(SystemChangePolicy.disabledReason(["SLAPPER_MUTE": "0", "SLAPPER_SAFE_MODE": "off"]) == nil)
        #expect(SystemChangePolicy.disabledReason([:]) == nil)
    }
}
