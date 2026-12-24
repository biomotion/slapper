// StaleJournalRecoveryTests.swift — launch-time recovery of a journal left by a dead process ("kill -9": the
// journal names a pid that has exited), with fake volume and desktop and a fake SleepDisabled reader.
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

@MainActor
private final class RecoveryRig {
    let folder = RuntimeTempFolder("SlapSecurityRecovery")
    let events = RuntimeEventLog()
    let journalURL: URL
    let volume: FakeSystemVolume
    let desktop: FakeDesktopBackend
    let swapper: WallpaperSwapper
    var originals: [String: URL] = [:]
    let alarm: URL

    init(screens: [DesktopScreen] = [fakeScreenA, fakeScreenB], disabledReason: String? = nil) {
        journalURL = folder.path("support/Slapper/restore-journal.json")
        volume = FakeSystemVolume(events, journalURL: journalURL,
                            device: VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.75, muted: false))
        desktop = FakeDesktopBackend(screens: screens, log: events)
        swapper = WallpaperSwapper(journalURL: journalURL, backend: desktop, disabledReason: disabledReason,
                                   notificationCenter: NotificationCenter(), notificationQueue: nil)
        alarm = folder.file("support/Slapper/AlarmWallpaper/slapper-alarm-wallpaper-v1-640x400.png")
        for s in [fakeScreenA, fakeScreenB, fakeScreenC] { originals[s.id] = folder.file("Pictures/orig-\(s.id.prefix(4)).heic") }
        for s in screens { desktop.pictures[s.id] = DesktopPicture(url: alarm, scaling: 3, allowClipping: true, fillColorRGBA: nil) }
    }

    /// The journal a crashed owner left: volume, wallpapers for `screens`, keep-awake.
    func writeStale(pid: Int32, screens: [DesktopScreen] = [fakeScreenA, fakeScreenB], volume: Bool = true, keepAwake: Bool = false,
                    executable: String? = nil) throws {
        var j = RestoreJournal(ownerPID: pid, createdAt: Date(timeIntervalSince1970: 1_900_000_000))
        if volume { j.volume = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.2, muted: true) }
        j.wallpapers = screens.map { s in
            var r = WallpaperRecord(screenID: s.id, imageURL: originals[s.id]!, scaling: 2, allowClipping: false)
            r.appliedURL = alarm
            return r
        }
        j.keepAwakeActive = keepAwake
        j.ownerExecutable = executable
        let data = try RestoreJournalStore.encoder().encode(j)
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: journalURL)                     // written "by another process": not via save()
    }

    func recover(volume: SystemVolumeOverriding? = nil, wallpaper: WallpaperSwapper? = nil, sleepDisabled: Bool? = false,
                 useDefaults: Bool = true) -> [String] {
        AntiTheftController.recoverStaleJournal(at: journalURL, volume: useDefaults ? (volume ?? self.volume) : volume,
                                                wallpaper: useDefaults ? (wallpaper ?? swapper) : wallpaper,
                                                sleepDisabled: { sleepDisabled })
    }

    var journal: RestoreJournal? { RestoreJournalStore.load(from: journalURL) }
    var exists: Bool { FileManager.default.fileExists(atPath: journalURL.path) }
}

@Suite("Stale journal recovery")
struct StaleJournalRecoveryTests {
    @MainActor @Test("kill -9 simulation: owner exited → volume and every wallpaper restored, journal deleted")
    func killNineRecovery() throws {
        let rig = RecoveryRig()
        try rig.writeStale(pid: try exitedChildPID(), keepAwake: true)
        let lines = rig.recover(sleepDisabled: false)
        #expect(rig.volume.restored == [VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.2, muted: true)])
        #expect(rig.desktop.pictures[fakeScreenA.id]?.url == rig.originals[fakeScreenA.id])
        #expect(rig.desktop.pictures[fakeScreenB.id]?.url == rig.originals[fakeScreenB.id])
        #expect(!rig.exists)
        #expect(lines.first?.hasPrefix("restore journal of dead pid") == true)
        #expect(lines.contains("keep-awake flag cleared (sleep is enabled)"))
        #expect(lines.last == "restore journal removed (everything restored)")
        #expect(lines.contains { $0.hasPrefix("recover screen") && $0.contains("original wallpaper restored") })
    }

    @MainActor @Test("a screen that is not connected stays journaled (now owned by us) for later")
    func absentScreenKept() throws {
        let rig = RecoveryRig(screens: [fakeScreenA])
        try rig.writeStale(pid: pidAboveMax, screens: [fakeScreenA, fakeScreenC])
        let lines = rig.recover()
        let j = try #require(rig.journal)
        #expect(j.wallpapers.map(\.screenID) == [fakeScreenC.id] && j.volume == nil && j.ownerPID == getpid())
        #expect(lines.contains { $0.contains("recovered wallpapers: 1 of 2 (1 kept for later)") })
        #expect(rig.swapper.pendingScreenIDs == [fakeScreenC.id])
    }

    @MainActor @Test("a live owner (another running instance) is left alone")
    func liveOwner() throws {
        let rig = RecoveryRig()
        try rig.writeStale(pid: getppid())
        let lines = rig.recover()
        #expect(lines == ["restore journal owned by live pid \(getppid()); left alone"])
        #expect(rig.volume.restored.isEmpty && rig.desktop.sets.isEmpty && rig.exists)
    }

    @MainActor @Test("recycled pids count as dead: our own pid (never written by us) or another executable")
    func recycledPID() throws {
        let rig = RecoveryRig()
        try rig.writeStale(pid: getpid())
        _ = rig.recover()
        #expect(!rig.exists && rig.volume.restored.count == 1)
        let rig2 = RecoveryRig()
        try rig2.writeStale(pid: getppid(), executable: "/Applications/Slapper.app/Contents/MacOS/Slapper")
        _ = rig2.recover()
        #expect(!rig2.exists && rig2.volume.restored.count == 1)
    }

    @MainActor @Test("unreadable journal is moved aside, never trusted")
    func unreadable() throws {
        let rig = RecoveryRig()
        try FileManager.default.createDirectory(at: rig.journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"ownerPID\": ".utf8).write(to: rig.journalURL)
        let lines = rig.recover()
        #expect(lines.count == 1 && lines[0].hasPrefix("restore journal unreadable; moved to restore-journal.unreadable-"))
        #expect(!rig.exists && rig.volume.restored.isEmpty)
    }

    @MainActor @Test("nothing to do: no file, or an empty journal (removed)")
    func nothing() throws {
        let rig = RecoveryRig()
        #expect(rig.recover().isEmpty)
        try RestoreJournalStore.writeAtomically(try RestoreJournalStore.encoder().encode(RestoreJournal(ownerPID: pidAboveMax)),
                                                to: rig.journalURL)
        let lines = rig.recover()
        #expect(lines.last == "restore journal empty; removed" && !rig.exists)
    }

    @MainActor @Test("volume restore failure or no volume control keeps the record")
    func volumeKept() throws {
        let rig = RecoveryRig()
        try rig.writeStale(pid: pidAboveMax, screens: [])
        rig.volume.restoreError = RuntimeFakeError()
        let lines = rig.recover()
        #expect(rig.journal?.volume?.volume == 0.2 && lines.contains { $0.hasPrefix("recover volume failed") })
        let rig2 = RecoveryRig()
        try rig2.writeStale(pid: pidAboveMax, screens: [])
        let lines2 = rig2.recover(volume: nil, wallpaper: rig2.swapper, useDefaults: false)
        #expect(rig2.journal?.volume != nil && lines2.contains("recover volume: no volume control; kept in the journal"))
    }

    @MainActor @Test("keep-awake: kept while SleepDisabled is set or unreadable, cleared once sleep works")
    func keepAwakeFlag() throws {
        for (state, kept, line) in [(true as Bool?, true, "needs 還原睡眠設定"), (nil, true, "SleepDisabled unreadable"),
                                    (false, false, "keep-awake flag cleared")] {
            let rig = RecoveryRig()
            try rig.writeStale(pid: pidAboveMax, screens: [], volume: false, keepAwake: true)
            let lines = rig.recover(sleepDisabled: state)
            #expect(rig.exists == kept && lines.contains { $0.contains(line) })
            if kept { #expect(rig.journal?.keepAwakeActive == true) }
        }
    }

    @MainActor @Test("wallpapers without a matching swapper are kept")
    func noSwapper() throws {
        let rig = RecoveryRig()
        try rig.writeStale(pid: pidAboveMax, volume: false)
        let other = WallpaperSwapper(journalURL: rig.folder.path("elsewhere.json"), backend: rig.desktop, disabledReason: nil,
                                     notificationCenter: NotificationCenter(), notificationQueue: nil)
        let lines = rig.recover(volume: nil, wallpaper: other, useDefaults: false)
        #expect(rig.journal?.wallpapers.count == 2 && rig.desktop.sets.isEmpty)
        #expect(lines.contains("recover wallpapers: no swapper for this journal; 2 record(s) kept"))
    }

    @MainActor @Test("automated-check shape: a fake device UID is a no-op restore, so the journal is deleted")
    func fakeDeviceCheck() throws {
        // Mirrors checkpoint C check 2: SystemOutputVolume.restore of a UID that does not exist changes nothing in
        // any mode and succeeds, so recovery logs the attempt and deletes the journal.
        final class NoSuchDevice: SystemVolumeOverriding {
            var attempts: [String] = []
            func snapshot() -> VolumeRecord? { nil }
            func override() throws {}
            func restore(_ record: VolumeRecord) throws { attempts.append(record.deviceUID) }
        }
        let rig = RecoveryRig(disabledReason: "SLAPPER_SAFE_MODE")
        var j = RestoreJournal(ownerPID: pidAboveMax)
        j.volume = VolumeRecord(deviceUID: "slapper-check-fake-device", volume: 0.1, muted: true)
        try RestoreJournalStore.writeAtomically(try RestoreJournalStore.encoder().encode(j), to: rig.journalURL)
        let fake = NoSuchDevice()
        let lines = rig.recover(volume: fake, wallpaper: rig.swapper, useDefaults: false)
        #expect(fake.attempts == ["slapper-check-fake-device"] && !rig.exists)
        #expect(lines.contains { $0.contains("recovered volume: device=slapper-check-fake-device") })
    }

    @MainActor @Test("SAFE_MODE: stale wallpaper records are kept for a normal run")
    func safeModeKeepsWallpapers() throws {
        let rig = RecoveryRig(disabledReason: "SLAPPER_SAFE_MODE")
        try rig.writeStale(pid: pidAboveMax, volume: false)
        let lines = rig.recover()
        #expect(rig.desktop.sets.isEmpty && rig.journal?.wallpapers.count == 2)
        #expect(lines.contains { $0.contains("wallpaper restore: no-op (SLAPPER_SAFE_MODE)") })
    }

    @Test("SleepDisabled is readable (read-only IORegistry query)")
    func sleepDisabledReadable() {
        #expect(AntiTheftController.readSleepDisabled() != nil)
    }
}
