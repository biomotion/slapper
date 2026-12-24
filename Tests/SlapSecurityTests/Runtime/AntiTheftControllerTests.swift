// AntiTheftControllerTests.swift — the controller with the reference machine, a manual timer and fake effectors:
// journal-before-change ordering, every restore path (disarm, timeout, disable, setting off, shutdown), the safety
// net, SAFE_MODE / MUTE no-ops and tamper filtering. No real volume, wallpaper, camera or pmset.
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

@Suite("AntiTheftController (fakes)")
struct AntiTheftControllerTests {
    @MainActor @Test("lock → arming → armed after the delay: wallpaper journaled and swapped, tamper on, cue")
    func arming() throws {
        let h = ControllerHarness()
        h.controller.handle(.screenLocked)
        #expect(h.controller.phase == .arming)
        #expect(abs((h.timer.delay ?? 0) - 10.001) < 1e-9)                  // armingDelay 10 s + 1 ms margin
        #expect(h.desktop.sets.isEmpty && !h.journalExists)
        h.timer.fireNow(clock: h.clock)
        #expect(h.controller.phase == .armed && h.phases == [.arming, .armed])
        #expect(h.tamperMonitor == [true])
        #expect(h.events.events.contains("cue(\(EventKey.alarmArmed))"))
        let journal = try #require(h.journal)
        #expect(Set(journal.wallpapers.map(\.screenID)) == [fakeScreenA.id, fakeScreenB.id])
        #expect(journal.ownerPID == getpid() && journal.volume == nil)
        // Generated per screen size in <journal folder>/AlarmWallpaper.
        let applied = Set(h.desktop.sets.map(\.url.lastPathComponent))
        #expect(applied == ["slapper-alarm-wallpaper-v1-640x400.png", "slapper-alarm-wallpaper-v1-800x450.png"])
        #expect(h.desktop.sets.allSatisfy { $0.url.deletingLastPathComponent().path == h.controller.alarmImageDirectory.path })
        #expect(h.timer.delay == nil)                                       // no deadline while armed
    }

    @MainActor @Test("trigger: the original volume is on disk BEFORE the override; siren level 1; selfies")
    func triggerJournalsFirst() throws {
        let h = ControllerHarness(settings: antiTheftOn { $0.selfieEnabled = true })
        h.lockAndArm()
        h.tamper()
        #expect(h.controller.phase == .alarming && h.controller.level == 1)
        #expect(h.volume.journaledAtOverride == [VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.3, muted: true)])
        let e = h.events.events
        let snapshot = try #require(e.firstIndex(of: "volume.snapshot"))
        let override = try #require(e.firstIndex(of: "volume.override"))
        let siren = try #require(e.firstIndex(of: "siren.start(1)"))
        #expect(snapshot < override && override < siren)
        #expect(h.selfies.count == 1 && h.selfies.first?.0 == 3 && h.selfies.first?.1 == 1.5)
        #expect(abs((h.timer.delay ?? 0) - 120.001) < 1e-9)                 // maxAlarmSeconds
    }

    @MainActor @Test("tamper inside the 2 s settling period is ignored")
    func settling() {
        let h = ControllerHarness()
        h.lockAndArm(settle: false)
        h.tamper(after: 1.0)
        #expect(h.controller.phase == .armed && h.volume.journaledAtOverride.isEmpty)
        h.tamper(after: 1.5)
        #expect(h.controller.phase == .alarming)
    }

    @MainActor @Test("every new touch is louder: level steps, spacing ≥ 1 s, capped at 4; volume re-asserted")
    func escalation() {
        let h = ControllerHarness()
        h.lockAndArm()
        var levels: [Int] = []
        h.controller.onLevelChange = { levels.append($0) }
        h.tamper()
        h.tamper(after: 0.5)                                                // too soon
        h.tamper(after: 0.6)
        h.tamper(after: 1.2)
        h.tamper(after: 1.2)
        h.tamper(after: 1.2)                                                // capped
        #expect(h.controller.level == 4 && levels == [1, 2, 3, 4])
        #expect(h.events.count("siren.level(") == 3)
        #expect(h.events.count("volume.override") == 4)                     // first override + one per step
        #expect(h.journal?.volume?.volume == 0.3)                           // the original, never the alarm level
    }

    @MainActor @Test("unlock disarms: siren off, volume and every wallpaper restored, journal file removed")
    func unlockRestoresEverything() {
        let h = ControllerHarness(settings: antiTheftOn { $0.keepAwakeLidClosed = true })
        h.lockAndArm()
        h.tamper()
        h.controller.handle(.screenUnlocked)
        #expect(h.controller.phase == .idle && h.controller.level == 0)
        #expect(h.events.events.contains("siren.stop"))
        #expect(h.volume.restored == [VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.3, muted: true)])
        #expect(h.volume.device == VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.3, muted: true))
        for (id, original) in h.originals { #expect(h.desktop.pictures[id]?.url == original) }
        #expect(h.keepAwake == [true, false] && h.tamperMonitor == [true, false])
        #expect(!h.journalExists && !h.controller.hasActiveChanges)
        #expect(h.events.events.last == "cue(\(EventKey.alarmDisarmed))")
        #expect(h.phases == [.arming, .armed, .alarming, .idle])
    }

    @MainActor @Test("owner authentication disarms the same way (menu 解除防盜 after 立即啟動防盜)")
    func armNowAndAuthenticate() {
        let h = ControllerHarness()
        h.controller.handle(.armNow)
        h.timer.fireNow(clock: h.clock)
        h.clock.now += 3
        h.tamper()
        h.controller.handle(.ownerAuthenticated)
        #expect(h.controller.phase == .idle && h.volume.restored.count == 1 && !h.journalExists)
    }

    @MainActor @Test("alarm timeout: back to armed, siren off and volume restored, wallpaper stays")
    func alarmTimeout() throws {
        let h = ControllerHarness()
        h.lockAndArm()
        h.tamper()
        h.timer.fireNow(clock: h.clock)                                     // 120 s without a new touch
        #expect(h.controller.phase == .armed)
        #expect(h.events.events.contains("siren.stop") && h.volume.restored.count == 1)
        let journal = try #require(h.journal)
        #expect(journal.volume == nil && journal.wallpapers.count == 2)
        #expect(h.desktop.pictures[fakeScreenA.id]?.url != h.originals[fakeScreenA.id])
        h.tamper()                                                          // can trigger again
        #expect(h.controller.phase == .alarming && h.volume.journaledAtOverride.count == 2)
    }

    @MainActor @Test("unlock while arming: nothing was changed, timer cancelled")
    func unlockWhileArming() {
        let h = ControllerHarness()
        h.controller.handle(.screenLocked)
        h.clock.now += 4
        h.controller.handle(.screenUnlocked)
        #expect(h.controller.phase == .idle && h.timer.delay == nil)
        #expect(h.desktop.sets.isEmpty && !h.journalExists && h.tamperMonitor.isEmpty)
    }

    @MainActor @Test("shutdown while alarming undoes everything synchronously; later inputs are ignored")
    func shutdown() {
        let h = ControllerHarness(settings: antiTheftOn { $0.keepAwakeLidClosed = true })
        h.lockAndArm()
        h.tamper()
        h.controller.shutdown()
        #expect(h.events.events.contains("siren.stop") && h.volume.restored.count == 1)
        for (id, original) in h.originals { #expect(h.desktop.pictures[id]?.url == original) }
        #expect(h.keepAwake == [true, false] && h.tamperMonitor.last == false)
        #expect(!h.journalExists && h.controller.phase == .disabled && h.timer.delay == nil)
        h.controller.handle(.screenLocked)
        #expect(h.controller.phase == .disabled && h.logged("ignored after shutdown"))
        h.controller.shutdown()                                             // idempotent
    }

    @MainActor @Test("switching Anti-Theft off restores; switching single features off restores them now")
    func applySettings() throws {
        let h = ControllerHarness()
        h.lockAndArm()
        h.tamper()
        h.controller.apply(antiTheftOn { $0.overrideSystemVolume = false })
        #expect(h.volume.restored.count == 1 && h.journal?.volume == nil && h.controller.phase == .alarming)
        h.controller.apply(antiTheftOn { $0.overrideSystemVolume = false; $0.swapWallpaper = false })
        #expect(h.journal == nil && h.desktop.pictures[fakeScreenB.id]?.url == h.originals[fakeScreenB.id])
        h.controller.apply(AntiTheftSettings())                             // enabled = false
        #expect(h.controller.phase == .disabled && h.events.events.contains("siren.stop"))
        #expect(h.tamperMonitor.last == false && !h.controller.hasActiveChanges)
        h.controller.apply(antiTheftOn())
        #expect(h.controller.phase == .idle)
    }

    @MainActor @Test("safety net: a machine that forgets its restore actions still leaves nothing behind")
    func safetyNet() {
        let h = ControllerHarness(settings: antiTheftOn { $0.keepAwakeLidClosed = true }, dropRestores: true)
        h.lockAndArm()
        h.tamper()
        h.controller.handle(.screenUnlocked)
        #expect(h.controller.phase == .idle)
        #expect(h.events.events.contains("siren.stop") && h.volume.restored.count == 1)
        #expect(h.keepAwake == [true, false] && h.tamperMonitor == [true, false] && !h.journalExists)
        #expect(h.logged("safety net"))
    }

    @MainActor @Test("tamper reasons follow the trigger settings", arguments: [
        (TamperReason.lidMoved(degrees: 6), "lid"), (.powerUnplugged, "power"), (.usbChanged, "usb"),
    ])
    func triggerFilters(reason: TamperReason, kind: String) {
        let off = ControllerHarness(settings: antiTheftOn { $0.lidTriggers = false })
        off.lockAndArm()
        off.tamper(reason)
        #expect(off.controller.phase == .armed && off.logged("ignored"))
        let on = ControllerHarness(settings: antiTheftOn {
            $0.lidTriggers = kind == "lid"; $0.powerUnplugTriggers = kind == "power"; $0.usbTriggers = kind == "usb"
        })
        on.lockAndArm()
        on.tamper(reason)
        #expect(on.controller.phase == .alarming)
        let motion = ControllerHarness(settings: antiTheftOn { $0.lidTriggers = false })
        motion.lockAndArm()
        motion.tamper(.motion(peakG: 0.08, tiltDegrees: 0))
        #expect(motion.controller.phase == .alarming)                       // motion always counts
    }

    @MainActor @Test("SAFE_MODE / MUTE: volume, wallpaper, selfies and keep-awake are logged no-ops", arguments: [
        "SLAPPER_SAFE_MODE", "SLAPPER_MUTE",
    ])
    func safeMode(reason: String) {
        let h = ControllerHarness(settings: antiTheftOn { $0.selfieEnabled = true; $0.keepAwakeLidClosed = true },
                        disabledReason: reason)
        h.lockAndArm()
        h.tamper()
        h.tamper(after: 1.5)
        h.controller.handle(.screenUnlocked)
        #expect(h.phases == [.arming, .armed, .alarming, .idle])
        #expect(h.events.count("volume.") == 0 && h.desktop.sets.isEmpty && h.selfies.isEmpty && h.keepAwake.isEmpty)
        #expect(!h.journalExists)
        #expect(h.events.events.contains("siren.start(1)") && h.events.events.contains("siren.level(2)"))
        for action in ["overrideSystemVolume", "swapWallpaper", "takeSelfies count=3 interval=1.5", "keepAwake true",
                       "restoreSystemVolume", "restoreWallpaper", "keepAwake false"] {
            #expect(h.logged("anti-theft \(action)") && h.logs.contains { $0.contains(action) && $0.contains("no-op (\(reason))") },
                    "missing no-op line for \(action)")
        }
        #expect(h.logged("system changes=no-op (\(reason))"))
    }

    @MainActor @Test("journal write failure: the volume is left alone")
    func journalFailure() {
        let folder = RuntimeTempFolder()
        let blocker = folder.file("blocker")
        let h = ControllerHarness(journalURL: blocker.appendingPathComponent("restore-journal.json"))
        h.lockAndArm()
        #expect(h.desktop.sets.isEmpty && h.logged("swapWallpaper failed"))
        h.tamper()
        #expect(h.controller.phase == .alarming)
        #expect(h.events.count("volume.override") == 0 && h.logged("journal write failed"))
        h.controller.handle(.screenUnlocked)
        #expect(h.volume.restored.isEmpty)
    }

    @MainActor @Test("an original left by an earlier run is kept, not replaced by the current (alarm-level) state")
    func staleVolumeRecordKept() throws {
        let h = ControllerHarness()
        try RestoreJournalStore.save({
            var j = RestoreJournal(ownerPID: pidAboveMax)
            j.volume = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.12, muted: false)
            return j
        }(), to: h.journalURL)
        h.volume.device = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.75, muted: false)
        h.lockAndArm()
        h.tamper()
        #expect(h.volume.journaledAtOverride.first??.volume == 0.12)
        h.controller.handle(.screenUnlocked)
        #expect(h.volume.restored.first?.volume == 0.12 && !h.journalExists)
    }

    @MainActor @Test("a journaled original of another device no longer blocks the override: each device has its record")
    func otherDeviceDoesNotBlockOverride() throws {
        let h = ControllerHarness()
        try RestoreJournalStore.save({
            var j = RestoreJournal(ownerPID: pidAboveMax)
            j.volume = VolumeRecord(deviceUID: "Headphones", volume: 0.2, muted: false)
            return j
        }(), to: h.journalURL)
        h.lockAndArm()
        h.tamper()
        #expect(h.events.count("volume.override") == 1 && !h.logged("journal holds the original of"))
        let journal = try #require(h.journal)
        #expect(journal.volumeRecords.map(\.deviceUID) == ["Headphones", "BuiltInSpeakerDevice"])
        #expect(journal.volume?.deviceUID == "Headphones" && journal.additionalVolumes?.first?.volume == 0.3)
        // The original journaled before the override is the speakers' own state.
        #expect(h.volume.journaledAtOverride == [VolumeRecord(deviceUID: "Headphones", volume: 0.2, muted: false)])
    }

    @MainActor @Test("override failure keeps the original journaled and restores it later")
    func overrideFailure() {
        let h = ControllerHarness()
        h.volume.overrideError = RuntimeFakeError()
        h.lockAndArm()
        h.tamper()
        #expect(h.journal?.volume != nil && h.logged("overrideSystemVolume failed"))
        h.controller.handle(.screenUnlocked)
        #expect(h.volume.restored.count == 1 && !h.journalExists)
    }

    @MainActor @Test("restore failure keeps the original journaled for the next launch")
    func restoreFailure() throws {
        let h = ControllerHarness()
        h.volume.restoreError = RuntimeFakeError()
        h.lockAndArm()
        h.tamper()
        h.controller.handle(.screenUnlocked)
        let journal = try #require(h.journal)
        #expect(journal.volume?.volume == 0.3 && journal.wallpapers.isEmpty && journal.ownerPID == getpid())
        #expect(h.logged("original kept in the journal"))
        #expect(h.controller.hasPendingRestores && !h.controller.hasActiveChanges)
        h.controller.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 0)))  // idle: no retry on every input
        #expect(h.events.count("volume.restore") == 1)
        h.controller.shutdown()                                             // one more try at quit
        #expect(h.events.count("volume.restore") == 2 && h.journal?.volume != nil)
    }

    @MainActor @Test("no volume control or no output device: the alarm still sounds")
    func noVolume() {
        let h = ControllerHarness(withVolume: false)
        h.lockAndArm()
        h.tamper()
        #expect(h.controller.phase == .alarming && h.logged("no volume control"))
        let h2 = ControllerHarness()
        h2.volume.device = nil
        h2.lockAndArm()
        h2.tamper()
        #expect(h2.events.count("volume.override") == 0 && h2.logged("no output device") && h2.journal?.volume == nil)
    }

    @MainActor @Test("keep-awake is journaled before the guard is asked to start")
    func keepAwakeJournaledFirst() {
        let h = ControllerHarness(settings: antiTheftOn { $0.keepAwakeLidClosed = true })
        var flagAtCall: [Bool?] = []
        h.onKeepAwake = { [unowned h] _ in flagAtCall.append(h.journal?.keepAwakeActive) }
        h.lockAndArm()
        h.controller.handle(.screenUnlocked)
        #expect(flagAtCall == [true, true])                                 // still set while releasing
        #expect(!h.journalExists)
    }

    @MainActor @Test("a readable custom wallpaper replaces the generated one; an unreadable one falls back")
    func customWallpaper() throws {
        let folder = RuntimeTempFolder()
        let custom = folder.file("mine.png")
        let h = ControllerHarness(settings: antiTheftOn { $0.customWallpaperPath = custom.path })
        h.lockAndArm()
        #expect(h.desktop.sets.map(\.url) == [custom, custom])
        let h2 = ControllerHarness(settings: antiTheftOn { $0.customWallpaperPath = "/nonexistent/x.png" })
        h2.lockAndArm()
        #expect(h2.desktop.sets.allSatisfy { WallpaperSwapper.isGeneratedAlarmImage($0.url) })
        #expect(h2.logged("custom wallpaper unreadable"))
    }

    @MainActor @Test("inputs sent from inside a callback are processed after the current one")
    func reentrancy() {
        let h = ControllerHarness()
        h.controller.onPhaseChange = { [unowned h] phase in
            h.phases.append(phase)
            if phase == .armed { h.controller.handle(.screenUnlocked) }
        }
        h.lockAndArm()
        #expect(h.phases == [.arming, .armed, .idle] && !h.journalExists)
    }

    @MainActor @Test("disabled controller ignores locks; enabling arms on the next lock")
    func disabled() {
        let h = ControllerHarness(settings: AntiTheftSettings())
        h.controller.handle(.screenLocked)
        #expect(h.controller.phase == .disabled && h.timer.delay == nil)
        h.controller.apply(antiTheftOn())
        h.controller.handle(.screenLocked)
        #expect(h.controller.phase == .arming)
    }

    @MainActor @Test("decision lines describe inputs without sensor streams")
    func descriptions() {
        #expect(AntiTheftController.describe(.tamper(.motion(peakG: 0.1234, tiltDegrees: 5.55))) == "tamper motion peak=0.123g tilt=5.5°"
                || AntiTheftController.describe(.tamper(.motion(peakG: 0.1234, tiltDegrees: 5.55))) == "tamper motion peak=0.123g tilt=5.6°")
        #expect(AntiTheftController.describe(.tamper(.lidMoved(degrees: 6))) == "tamper lid 6.0°")
        #expect(AntiTheftController.describe(.enable(true)) == "enable(true)")
        #expect(AntiTheftController.describe(VolumeRecord(deviceUID: "D", volume: 0.5, muted: true)) == "device=D volume=0.50 muted=true")
    }
}
