// AntiTheftDryRunTests.swift — (C-app) SLAPPER_SYSTEM_DRY_RUN: the controller journals and restores against the
// simulated output device and desktop (AntiTheftDryRun), never NSWorkspace or CoreAudio; a journal left by a dead
// dry run is recovered with the same fakes, and a production launch drops such records instead of keeping them.
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

@MainActor
@Suite("Anti-Theft dry run (simulated devices, phase C)")
struct AntiTheftDryRunTests {
    @MainActor final class Rig {
        let folder = RuntimeTempFolder("SlapSecurityDryRun")
        let events = RuntimeEventLog()
        let clock = RuntimeClock()
        let timer = ManualAntiTheftTimer()
        var lines: [String] = []
        var journalURL: URL { folder.path("support/Slapper/restore-journal.json") }
        var directory: URL { journalURL.deletingLastPathComponent() }

        func controller(_ settings: AntiTheftSettings, cameraDryRun: Bool = false) -> AntiTheftController {
            var settings = settings
            settings.keepAwakeLidClosed = false                  // what AntiTheftController.dryRun does
            var config = AntiTheftConfig(settings: settings)
            config.settleSeconds = 0
            let effectors = AntiTheftEffectors(
                sound: FakeAlarmSound(events), volume: nil,
                monitorTamper: { [events] on in events.add("tamper(\(on))") },
                takeSelfies: { [events] n, _ in events.add("selfies(\(n))") },
                keepAwake: { [events] on in events.add("REAL keepAwake(\(on))") },
                log: { [unowned self] in lines.append($0) })
            return AntiTheftController.makeDryRun(settings: settings, effectors: effectors, journalURL: journalURL,
                                                  machine: AntiTheftMachine(config: config, enabled: settings.enabled),
                                                  timer: timer, clock: { [clock] in clock.now }, cameraDryRun: cameraDryRun)
        }

        func lines(_ text: String) -> [String] { lines.filter { $0.contains(text) } }
    }

    private func settings(_ edit: (inout AntiTheftSettings) -> Void = { _ in }) -> AntiTheftSettings {
        antiTheftOn { s in
            s.armingDelay = 0
            s.selfieEnabled = true
            s.keepAwakeLidClosed = true
            edit(&s)
        }
    }

    @Test("lock → armed → tamper → alarm: journal first, simulated volume and screens changed; unlock restores all")
    func fullCycle() throws {
        let rig = Rig()
        let c = rig.controller(settings())
        c.handle(.screenLocked)
        #expect(c.phase == .armed)
        // Both simulated screens show the generated alarm image, their originals are journaled.
        var journal = try #require(RestoreJournalStore.load(from: rig.journalURL))
        #expect(journal.wallpapers.map(\.screenID) == DryRunDesktopBackend.screens.map(\.id))
        #expect(journal.wallpapers.allSatisfy { $0.imageURL.scheme == AntiTheftDryRun.dryRunPrefix })
        #expect(AntiTheftDryRun.isDryRunJournal(journal))
        #expect(!rig.events.events.contains { $0.hasPrefix("REAL") })                 // keep-awake: never simulated
        #expect(!journal.keepAwakeActive)

        rig.clock.now += 3
        c.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 0)))
        #expect(c.phase == .alarming && c.level == 1)
        journal = try #require(RestoreJournalStore.load(from: rig.journalURL))
        #expect(journal.volume == DryRunSystemVolume.initialState)                       // the original, journaled
        let device = DryRunSystemVolume(directory: rig.directory).state
        #expect(device.volume == DryRunSystemVolume.alarmMinimum && !device.muted)       // the simulated override
        #expect(rig.events.events.contains("selfies(3)") == false)                       // camera not in dry run
        #expect(!rig.lines("dry run: selfies skipped").isEmpty)

        rig.clock.now += 1.2
        c.handle(.tamper(.lidMoved(degrees: 6)))
        #expect(c.level == 2)

        c.handle(.screenUnlocked)
        #expect(c.phase == .idle)
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)                   // everything restored
        #expect(DryRunSystemVolume(directory: rig.directory).state == DryRunSystemVolume.initialState)
        let desktop = DryRunDesktopBackend(directory: rig.directory)
        for screen in DryRunDesktopBackend.screens {
            #expect(desktop.picture(for: screen.id)?.url == DryRunDesktopBackend.original(screen.id))
        }
    }

    @Test("selfies reach the app's effector only when the camera itself runs in dry run")
    func selfiesWithCameraDryRun() {
        let rig = Rig()
        let c = rig.controller(settings(), cameraDryRun: true)
        c.handle(.armNow)
        rig.clock.now += 3
        c.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 0)))
        #expect(rig.events.events.contains("selfies(3)"))
        c.shutdown()
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
    }

    @Test("kill -9 mid-alarm: the next dry-run launch restores the simulated devices and removes the journal")
    func crashRecovery() throws {
        let rig = Rig()
        let c = rig.controller(settings())
        c.handle(.screenLocked)
        rig.clock.now += 3
        c.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 0)))
        #expect(c.phase == .alarming)
        // "kill -9": no shutdown; the journal now belongs to a dead pid.
        var journal = try #require(RestoreJournalStore.load(from: rig.journalURL))
        journal.ownerPID = pidAboveMax
        try RestoreJournalStore.save(journal, to: rig.journalURL)
        var recoveryLog: [String] = []
        let lines = AntiTheftDryRun.recoverDryRunJournal(at: rig.journalURL, log: { recoveryLog.append($0) })
        #expect(lines.contains { $0.contains("restore journal of dead pid") }, "\(lines)")
        #expect(lines.contains { $0.contains("recovered volume") }, "\(lines)")
        #expect(lines.contains { $0.contains("recovered wallpapers: 2 of 2") }, "\(lines)")
        #expect(lines.last?.contains("restore journal removed") == true, "\(lines)")
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
        #expect(DryRunSystemVolume(directory: rig.directory).state == DryRunSystemVolume.initialState)
        #expect(recoveryLog.contains { $0.contains("restored to volume 0.30 muted true") })
    }

    @Test("a dry run never restores or forgets a journal with real records")
    func realJournalLeftAlone() throws {
        let rig = Rig()
        let real = RestoreJournal(ownerPID: pidAboveMax, volume: VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.4, muted: false))
        try RestoreJournalStore.save(real, to: rig.journalURL)
        let lines = AntiTheftDryRun.recoverDryRunJournal(at: rig.journalURL)
        #expect(lines == ["restore journal holds real records; left alone (SLAPPER_SYSTEM_DRY_RUN)"])
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.volume == real.volume)
        #expect(AntiTheftDryRun.hasRealRecords(real) && !AntiTheftDryRun.isDryRunJournal(real))
    }

    @Test("production launch: dry-run records are dropped, real ones kept")
    func discardInProduction() throws {
        let rig = Rig()
        var mixed = RestoreJournal(ownerPID: pidAboveMax,
                                   volume: VolumeRecord(deviceUID: DryRunSystemVolume.deviceUID, volume: 0.3, muted: true))
        mixed.wallpapers = [WallpaperRecord(screenID: "slapper-dry-run-screen-1", imageURL: URL(string: "slapper-dry-run://x")!),
                            WallpaperRecord(screenID: "REAL-UUID", imageURL: rig.folder.file("orig.heic"))]
        try RestoreJournalStore.save(mixed, to: rig.journalURL)
        let lines = AntiTheftDryRun.discardDryRunRecords(at: rig.journalURL)
        #expect(lines.count == 1 && lines[0].contains("dropped 1 dry-run volume and 1 dry-run screen"), "\(lines)")
        let left = try #require(RestoreJournalStore.load(from: rig.journalURL))
        #expect(left.volume == nil && left.wallpapers.map(\.screenID) == ["REAL-UUID"])
        #expect(AntiTheftDryRun.discardDryRunRecords(at: rig.journalURL).isEmpty)        // idempotent
    }

    @Test("the simulated devices refuse a change whose original is not journaled yet (journal first, enforced)")
    func journalFirstEnforced() throws {
        let rig = Rig()
        let volume = DryRunSystemVolume(directory: rig.directory, journalURL: rig.journalURL)
        var lines: [String] = []
        volume.log = { lines.append($0) }
        #expect(throws: DryRunError.self) { try volume.override() }
        #expect(volume.state == DryRunSystemVolume.initialState)                       // nothing changed
        #expect(lines.contains { $0.contains("REFUSED") })
        try RestoreJournalStore.update(at: rig.journalURL) { $0.volume = volume.snapshot() }
        try volume.override()
        #expect(volume.state.volume == DryRunSystemVolume.alarmMinimum)
        #expect(lines.last?.contains("journal checked first: original recorded") == true)

        let desktop = DryRunDesktopBackend(directory: rig.directory, journalURL: rig.journalURL)
        let screen = DryRunDesktopBackend.screens[0].id
        let picture = DesktopPicture(url: URL(fileURLWithPath: "/tmp/alarm.png"), scaling: nil, allowClipping: nil, fillColorRGBA: nil)
        #expect(throws: DryRunError.notJournaled(screen)) { try desktop.setPicture(picture, for: screen) }
        #expect(desktop.picture(for: screen)?.url == DryRunDesktopBackend.original(screen))
    }

    @Test("the dry-run swapper uses the simulated desktop; the production one does not")
    func swapperBackend() {
        let rig = Rig()
        #expect(WallpaperSwapper.dryRun(journalURL: rig.journalURL).isDryRun)
        #expect(!WallpaperSwapper(journalURL: rig.journalURL).isDryRun)               // created only, never used
    }

    @Test("AntiTheftController.dryRun switches keep-awake off even when the settings ask for it")
    func publicFactoryNeverKeepsAwake() throws {
        let rig = Rig()
        let effectors = AntiTheftEffectors(sound: FakeAlarmSound(rig.events), volume: nil, monitorTamper: { _ in },
                                           takeSelfies: { _, _ in }, keepAwake: { [events = rig.events] on in events.add("REAL keepAwake(\(on))") },
                                           log: { _ in })
        let c = AntiTheftController.dryRun(settings: settings { $0.armingDelay = 0 }, effectors: effectors,
                                           journalURL: rig.journalURL)
        c.handle(.screenLocked)
        #expect(c.phase == .armed)
        #expect(RestoreJournalStore.load(from: rig.journalURL)?.keepAwakeActive == false)
        #expect(!rig.events.events.contains { $0.hasPrefix("REAL") })
        c.shutdown()
        #expect(RestoreJournalStore.load(from: rig.journalURL) == nil)
    }
}
