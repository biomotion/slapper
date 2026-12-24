// PhaseCFixRuntimeTests.swift — the phase C review fixes in SlapSecurity, on fakes only: an output device that is not
// connected at restore keeps its original journaled (restored when it comes back, or at the next launch); a new default
// output while the siren sounds is journaled and raised too (one record per device); the journal's added fields; the
// idle-sleep assertion. No real volume, wallpaper, camera, power assertion or pmset.
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

/// Simulated output devices: the connected set, the default output, and a device watch the test fires by hand.
/// override() checks that the default device's original is already journaled (journal first).
final class FakeOutputDevices: SystemVolumeOverriding, OutputDeviceWatching {
    let log: RuntimeEventLog
    let journalURL: URL
    var devices: [String: VolumeRecord]
    var defaultUID: String?
    private(set) var onChange: (@MainActor () -> Void)?
    private(set) var watchStarts = 0
    private(set) var watchStops = 0

    init(_ log: RuntimeEventLog, journalURL: URL, devices: [VolumeRecord], defaultUID: String?) {
        self.log = log
        self.journalURL = journalURL
        self.devices = Dictionary(uniqueKeysWithValues: devices.map { ($0.deviceUID, $0) })
        self.defaultUID = defaultUID
    }

    var watching: Bool { onChange != nil }

    func snapshot() -> VolumeRecord? { defaultUID.flatMap { devices[$0] } }

    func override() throws {
        guard let uid = defaultUID, var d = devices[uid] else { throw RuntimeFakeError() }
        guard RestoreJournalStore.load(from: journalURL)?.volumeRecord(for: uid) != nil else {
            log.add("override.refused(\(uid))")
            throw RuntimeFakeError()
        }
        d.volume = max(d.volume, 0.75)
        d.muted = false
        devices[uid] = d
        log.add("override(\(uid))")
    }

    func restore(_ record: VolumeRecord) throws {
        guard devices[record.deviceUID] != nil else {
            log.add("restore.missing(\(record.deviceUID))")
            throw VolumeRestoreError.deviceNotFound(record.deviceUID)
        }
        devices[record.deviceUID] = record
        log.add("restore(\(record.deviceUID))")
    }

    func startWatchingOutputDevices(_ onChange: @escaping @MainActor @Sendable () -> Void) -> Bool {
        self.onChange = onChange
        watchStarts += 1
        return true
    }

    func stopWatchingOutputDevices() {
        onChange = nil
        watchStops += 1
    }

    @MainActor func fire() { onChange?() }
}

private let speakers = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.3, muted: true)
private let usbSpeakers = VolumeRecord(deviceUID: "USB-Speakers", volume: 0.2, muted: true)
private let headphones = VolumeRecord(deviceUID: "Headphones", volume: 0.05, muted: true)

@MainActor
private func harness(devices: [VolumeRecord], defaultUID: String, settings: AntiTheftSettings = antiTheftOn(),
                     journal: RestoreJournal? = nil) -> (ControllerHarness, FakeOutputDevices) {
    var fake: FakeOutputDevices?
    let folder = RuntimeTempFolder("SlapSecurityFix")
    let journalURL = folder.path("support/Slapper/restore-journal.json")
    if let journal { try? RestoreJournalStore.save(journal, to: journalURL) }
    let h = ControllerHarness(settings: settings, journalURL: journalURL, volumeEffector: { url, log in
        let f = FakeOutputDevices(log, journalURL: url, devices: devices, defaultUID: defaultUID)
        fake = f
        return f
    })
    keepAlive.append(folder)
    return (h, fake!)
}

/// Temp folders created outside the harness live until the process ends (they are removed in deinit).
@MainActor private var keepAlive: [RuntimeTempFolder] = []

@Suite("Phase C fixes: output devices that come and go (fakes)")
struct OutputDeviceFixTests {
    @MainActor @Test("the alarm's output is unplugged before disarm: its original stays journaled ('kept for later'), the new default is raised and restored, and the unplugged one is restored when it comes back")
    func unpluggedBeforeDisarm() throws {
        let (h, devices) = harness(devices: [usbSpeakers, speakers], defaultUID: usbSpeakers.deviceUID)
        h.lockAndArm()
        h.tamper()
        #expect(devices.devices[usbSpeakers.deviceUID]?.volume == 0.75 && devices.watching)
        // The thief pulls the external display / USB speakers: the default falls back to the built-in speakers.
        devices.devices[usbSpeakers.deviceUID] = nil
        devices.defaultUID = speakers.deviceUID
        devices.fire()
        #expect(devices.devices[speakers.deviceUID]?.volume == 0.75)            // the new default is raised too
        #expect(h.journal?.volumeRecords.map(\.deviceUID) == [usbSpeakers.deviceUID, speakers.deviceUID])
        h.controller.handle(.screenUnlocked)
        #expect(devices.devices[speakers.deviceUID] == speakers)                 // restored
        let journal = try #require(h.journal)
        #expect(journal.volumeRecords == [usbSpeakers])                          // NOT forgotten
        #expect(h.logged("device=USB-Speakers volume=0.20 muted=true not connected; kept for later"))
        #expect(!h.logged("device=USB-Speakers volume=0.20 muted=true restored"))
        #expect(h.controller.hasPendingRestores && !h.controller.hasActiveChanges && devices.watching)
        // Device changes that do not bring it back: quiet, still kept.
        devices.fire()
        #expect(h.journal?.volumeRecords == [usbSpeakers])
        // The speakers come back (at the alarm level they had): their original goes back, the journal is gone.
        devices.devices[usbSpeakers.deviceUID] = VolumeRecord(deviceUID: usbSpeakers.deviceUID, volume: 0.75, muted: false)
        devices.fire()
        #expect(devices.devices[usbSpeakers.deviceUID] == usbSpeakers)
        #expect(!h.journalExists && !devices.watching && devices.watchStops == 1)
        #expect(h.logged("restoreSystemVolume (device change): device=USB-Speakers volume=0.20 muted=true restored"))
    }

    @MainActor @Test("headphones plugged in while the siren sounds: journaled first, raised on the next touch and on the device change; disarm restores both")
    func headphonesDuringAlarm() throws {
        let (h, devices) = harness(devices: [speakers], defaultUID: speakers.deviceUID)
        h.lockAndArm()
        h.tamper()
        #expect(devices.devices[speakers.deviceUID]?.volume == 0.75)
        devices.devices[headphones.deviceUID] = headphones
        devices.defaultUID = headphones.deviceUID
        h.tamper(after: 1.2)                                                     // louder: level 2 re-asserts
        #expect(h.controller.level == 2)
        #expect(devices.devices[headphones.deviceUID]?.volume == 0.75 && devices.devices[headphones.deviceUID]?.muted == false)
        #expect(h.controller.overriddenDeviceUIDs == [speakers.deviceUID, headphones.deviceUID])
        let journal = try #require(h.journal)
        #expect(journal.volume == speakers && journal.additionalVolumes == [headphones])
        #expect(!h.events.events.contains { $0.hasPrefix("override.refused") })  // journal first, every time
        #expect(h.logged("the default output is now Headphones (alarm sounding); journaling and raising it too"))
        h.controller.handle(.screenUnlocked)
        #expect(devices.devices[speakers.deviceUID] == speakers && devices.devices[headphones.deviceUID] == headphones)
        #expect(!h.journalExists && !devices.watching)
    }

    @MainActor @Test("the device change alone (no new touch) raises a new default output while alarming")
    func deviceChangeRaisesNewDefault() {
        let (h, devices) = harness(devices: [speakers], defaultUID: speakers.deviceUID)
        h.lockAndArm()
        h.tamper()
        devices.devices[headphones.deviceUID] = headphones
        devices.defaultUID = headphones.deviceUID
        devices.fire()
        #expect(devices.devices[headphones.deviceUID]?.volume == 0.75)
        // Armed again after the alarm time: nothing is raised on later device changes.
        h.timer.fireNow(clock: h.clock)
        #expect(h.controller.phase == .armed && h.journal?.volumeRecords.isEmpty == true)   // wallpapers stay while armed
        devices.defaultUID = speakers.deviceUID
        devices.fire()
        #expect(devices.devices[speakers.deviceUID] == speakers)
    }

    @MainActor @Test("override off: a new default output is never touched")
    func overrideOffIgnoresNewDefault() {
        let (h, devices) = harness(devices: [speakers], defaultUID: speakers.deviceUID,
                                   settings: antiTheftOn { $0.overrideSystemVolume = false })
        h.lockAndArm()
        h.tamper()
        devices.devices[headphones.deviceUID] = headphones
        devices.defaultUID = headphones.deviceUID
        h.tamper(after: 1.2)
        #expect(devices.devices[headphones.deviceUID] == headphones && h.journal?.volumeRecords.isEmpty == true && !devices.watching)
    }

    @MainActor @Test("launch recovery: a connected device is restored, a missing one stays journaled; the next session restores it when it is back")
    func recoveryKeepsMissing() throws {
        var stale = RestoreJournal(ownerPID: pidAboveMax)
        stale.volumeRecords = [usbSpeakers, speakers]
        let folder = RuntimeTempFolder("SlapSecurityFixRecover")
        let url = folder.path("Slapper/restore-journal.json")
        try RestoreJournalStore.save(stale, to: url)
        let log = RuntimeEventLog()
        let devices = FakeOutputDevices(log, journalURL: url,
                                        devices: [VolumeRecord(deviceUID: speakers.deviceUID, volume: 0.75, muted: false)],
                                        defaultUID: speakers.deviceUID)
        let lines = AntiTheftController.recoverStaleJournal(at: url, volume: devices, wallpaper: nil, sleepDisabled: { false })
        #expect(devices.devices[speakers.deviceUID] == speakers)
        #expect(lines.contains("recover volume: device=USB-Speakers volume=0.20 muted=true not connected; kept for later (restored when the device is back)"))
        #expect(lines.contains("recovered volume: device=BuiltInSpeakerDevice volume=0.30 muted=true restored"))
        #expect(RestoreJournalStore.load(from: url)?.volumeRecords == [usbSpeakers])
        #expect(lines.first?.contains("(2 devices)") == true)
        // The next controller on this journal watches for the missing device and restores it when it appears.
        let (h, live) = harness(devices: [speakers], defaultUID: speakers.deviceUID,
                                journal: RestoreJournalStore.load(from: url))
        #expect(live.watching)
        live.devices[usbSpeakers.deviceUID] = VolumeRecord(deviceUID: usbSpeakers.deviceUID, volume: 1, muted: false)
        live.fire()
        #expect(live.devices[usbSpeakers.deviceUID] == usbSpeakers && !h.journalExists && !live.watching)
    }

    @MainActor @Test("an alarm while an earlier original waits for its device: both kept apart, the present one restored at disarm")
    func alarmWithWaitingRecord() throws {
        var stale = RestoreJournal(ownerPID: pidAboveMax)
        stale.volume = usbSpeakers
        let (h, devices) = harness(devices: [speakers], defaultUID: speakers.deviceUID, journal: stale)
        h.lockAndArm()
        h.tamper()
        #expect(devices.devices[speakers.deviceUID]?.volume == 0.75)
        #expect(h.journal?.volumeRecords.map(\.deviceUID) == [usbSpeakers.deviceUID, speakers.deviceUID])
        h.controller.handle(.screenUnlocked)
        #expect(devices.devices[speakers.deviceUID] == speakers)
        #expect(h.journal?.volumeRecords == [usbSpeakers])
        h.controller.shutdown()                                                  // one more try at quit, still missing
        #expect(h.journal?.volumeRecords == [usbSpeakers] && !devices.watching)
    }

    @MainActor @Test("SLAPPER_SAFE_MODE: a waiting record is never restored by this session (logged no-op), never lost")
    func safeModeNeverRestores() {
        var stale = RestoreJournal(ownerPID: pidAboveMax)
        stale.volume = usbSpeakers
        let folder = RuntimeTempFolder("SlapSecurityFixSafe")
        let url = folder.path("support/Slapper/restore-journal.json")
        try? RestoreJournalStore.save(stale, to: url)
        var fake: FakeOutputDevices?
        let h = ControllerHarness(disabledReason: "SLAPPER_SAFE_MODE", journalURL: url, volumeEffector: { u, log in
            let f = FakeOutputDevices(log, journalURL: u, devices: [speakers, usbSpeakers], defaultUID: speakers.deviceUID)
            fake = f
            return f
        })
        fake?.fire()
        h.controller.shutdown()
        #expect(!(fake?.log.events.contains { $0.hasPrefix("restore(") } ?? true))
        #expect(RestoreJournalStore.load(from: url)?.volumeRecords == [usbSpeakers])
        _ = folder
    }
}

@Suite("Phase C fixes: journal fields and the dry-run device")
struct JournalFixTests {
    @MainActor @Test("volumeRecords: first in volume, the rest in additionalVolumes; older journals decode; isEmpty sees every record")
    func volumeRecords() throws {
        var j = RestoreJournal(ownerPID: 1)
        #expect(j.isEmpty && j.volumeRecords.isEmpty)
        j.volumeRecords = [speakers]
        #expect(j.volume == speakers && j.additionalVolumes == nil)
        j.volumeRecords.append(headphones)
        #expect(j.additionalVolumes == [headphones] && j.volumeRecord(for: "Headphones") == headphones)
        j.volumeRecords.removeAll { $0.deviceUID == speakers.deviceUID }
        #expect(j.volume == headphones && j.additionalVolumes == nil && !j.isEmpty)
        var odd = RestoreJournal(ownerPID: 1)
        odd.additionalVolumes = [headphones]                                     // hand-edited: still not empty
        #expect(!odd.isEmpty && odd.volumeRecords == [headphones])
        let legacy = Data(#"{"createdAt":"2026-10-18T20:00:00Z","keepAwakeActive":false,"ownerPID":12,"volume":{"deviceUID":"A","muted":true,"volume":0.25},"wallpapers":[]}"#.utf8)
        let decoded = try RestoreJournalStore.decoder().decode(RestoreJournal.self, from: legacy)
        #expect(decoded.volumeRecords == [VolumeRecord(deviceUID: "A", volume: 0.25, muted: true)])
        #expect(decoded.volume?.channelVolumes == nil)
        let encoded = String(decoding: try RestoreJournalStore.encoder().encode(decoded), as: UTF8.self)
        #expect(!encoded.contains("additionalVolumes") && !encoded.contains("channelVolumes"))
        let balanced = VolumeRecord(deviceUID: "DAC", volume: 0.4, muted: false, channelVolumes: ["1": 0.2, "2": 0.6])
        let round = try RestoreJournalStore.decoder().decode(VolumeRecord.self, from: RestoreJournalStore.encoder().encode(balanced))
        #expect(round == balanced)
        #expect(AntiTheftController.describe(round) == "device=DAC volume=0.40 muted=false channels=1:0.20,2:0.60")
    }

    @Test("dry run: a record of any other device is 'not connected' (kept), like production")
    func dryRunForeignDevice() throws {
        let folder = RuntimeTempFolder("SlapSecurityFixDry")
        let device = DryRunSystemVolume(directory: folder.url)
        #expect(throws: VolumeRestoreError.deviceNotFound("slapper-dry-run-output-2")) {
            try device.restore(VolumeRecord(deviceUID: "slapper-dry-run-output-2", volume: 0.1, muted: true))
        }
        try device.restore(DryRunSystemVolume.initialState)
        // Every dry-run record (any position) is dropped by a production launch; real ones stay.
        var j = RestoreJournal(ownerPID: pidAboveMax)
        j.volumeRecords = [VolumeRecord(deviceUID: "Real", volume: 0.5, muted: false), DryRunSystemVolume.initialState]
        let url = folder.path("j.json")
        try RestoreJournalStore.save(j, to: url)
        #expect(AntiTheftDryRun.hasRealRecords(j) && !AntiTheftDryRun.isDryRunJournal(j))
        _ = AntiTheftDryRun.discardDryRunRecords(at: url)
        #expect(RestoreJournalStore.load(from: url)?.volumeRecords.map(\.deviceUID) == ["Real"])
    }
}

@Suite("Phase C fixes: idle-sleep assertion (fake backend)")
struct IdleSleepAssertionTests {
    @MainActor @Test("held while asked, released once, idempotent; a refused create is logged, never retried in a loop")
    func holdAndRelease() {
        var created: [String] = []
        var released: [UInt32] = []
        let a = IdleSleepAssertion(backend: .init(create: { name in created.append(name); return 42 },
                                                  release: { released.append($0) }))
        var lines: [String] = []
        a.log = { lines.append($0) }
        a.set(true, reason: "anti-theft arming")
        a.set(true, reason: "anti-theft armed")
        #expect(a.isHeld && created == [IdleSleepAssertion.assertionName] && a.assertionID == 42)
        a.set(false, reason: "anti-theft idle")
        a.set(false, reason: "quit")
        #expect(!a.isHeld && released == [42])
        #expect(lines.count == 2 && lines[0].contains("PreventUserIdleSystemSleep"))
        let refused = IdleSleepAssertion(backend: .init(create: { _ in nil }, release: { _ in Issue.record("nothing to release") }))
        var refusedLines: [String] = []
        refused.log = { refusedLines.append($0) }
        refused.set(true, reason: "armed")
        refused.set(false, reason: "idle")
        #expect(!refused.isHeld && refusedLines.count == 1 && refusedLines[0].contains("could not be created"))
    }
}
