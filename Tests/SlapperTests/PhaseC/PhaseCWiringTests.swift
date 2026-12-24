// PhaseCWiringTests.swift — (C-app) pure pieces of the phase C wiring: siren and cue slots, the siren gain per level,
// USB Moaner following the slap pack (resolution and decoded files), the event-sound demand of Anti-Theft, the new
// SLAPPER_DEBUG_ACTIONS and the controller's view of the keep-awake switch.
import Foundation
import Testing
import SlapCore
@testable import Slapper

@Suite("Phase C wiring")
struct PhaseCWiringTests {
    @Test("siren slots: alarm.sirenN of the siren pack, or the voice pack's punch clips; the loop plays the last one")
    func sirenSlots() throws {
        var a = AntiTheftSettings()
        let r1 = try #require(EventSlot.siren(a).resolve(TestPacks.resolver))
        #expect(r1.packID == "alarm" && r1.groupKey == "alarm.siren1" && r1.urls.count == 1)
        a.siren = .siren3
        #expect(EventSlot.siren(a).resolve(TestPacks.resolver)?.groupKey == "alarm.siren3")
        a.siren = .voicePack
        a.sirenVoicePackID = "whiny"
        let voice = try #require(EventSlot.siren(a).resolve(TestPacks.resolver))
        #expect(voice.packID == "whiny" && voice.groupKey == "slap.punch")
        #expect(voice.urls.last?.lastPathComponent == voice.urls.max(by: { $0.lastPathComponent < $1.lastPathComponent })?.lastPathComponent)
        let cue = try #require(EventSlot.alarmCue(EventKey.alarmArmed, settings: a).resolve(TestPacks.resolver))
        #expect(cue.packID == "alarm" && cue.groupKey == "alarm.armed")
    }

    @Test("siren gain: louder per level, its own (never × the master volume), × group gain, capped at 1")
    func sirenGain() {
        let g = (1...4).map { SirenPlayer.gain(level: $0, groupGain: 1) }
        #expect(g == [0.7, 0.8, 0.9, 1.0].map { Float($0) })
        #expect(SirenPlayer.gain(level: 9, groupGain: 1) == 1)
        #expect(SirenPlayer.gain(level: 0, groupGain: 1) == Float(0.7))
        #expect(SirenPlayer.gain(level: 4, groupGain: 3) == 1)
        #expect(SirenPlayer.gain(level: 2, groupGain: 0.5) == Float(0.4))
        #expect(SirenPlayer.gain(level: 2, groupGain: .nan) == Float(0.8))
    }

    @Test("USB Moaner follows the slap pack by default: voice clips of whiny, decoded for the mode")
    func usbFollowsSlapPack() throws {
        var s = SlapperSettings()
        s.usb.enabled = true
        let slot = EventSlot.usb(.packDefault, edge: .attached, settings: s)
        #expect(slot.modePackID == "whiny")
        let r = try #require(slot.resolve(TestPacks.resolver))
        #expect(r.packID == "whiny" && r.groupKey == "slap.slap")
        let detach = try #require(EventSlot.usb(.packDefault, edge: .detached, settings: s).resolve(TestPacks.resolver))
        #expect(detach.packID == "whiny" && detach.groupKey == "slap.tap")
        #expect(EventSoundDemand.urls(s, resolver: TestPacks.resolver).allSatisfy { $0.path.contains("/whiny/") })
        s.slap.packID = "goat"
        #expect(EventSlot.usb(.packDefault, edge: .attached, settings: s).resolve(TestPacks.resolver)?.packID == "goat")
        #expect(SoundSlot.usb(.attached, settings: s).modePackID == "goat")
        s.usb.followSlapPack = false
        let chime = try #require(EventSlot.usb(.packDefault, edge: .attached, settings: s).resolve(TestPacks.resolver))
        #expect(chime.packID == "usb" && chime.groupKey == "usb.attach")
        #expect(SoundSlot.usb(.attached, settings: s).modePackID == "usb")
    }

    @Test("Anti-Theft on: the siren and both cues are decoded ahead (event sound demand)")
    func antiTheftDemand() {
        var s = SlapperSettings()
        #expect(EventSoundDemand.slots(s).isEmpty)
        s.antiTheft.enabled = true
        let keys = EventSoundDemand.slots(s).map(\.defaultKey)
        #expect(keys == [EventKey.alarmSiren(1), EventKey.alarmArmed, EventKey.alarmDisarmed])
        let urls = EventSoundDemand.urls(s, resolver: TestPacks.resolver)
        #expect(urls.contains { $0.lastPathComponent == "alarm-siren1_01.caf" } && urls.count == 7)
    }

    @Test("the controller never sees the keep-awake switch (the coordinator owns the guard)")
    func controllerSettings() {
        var a = AntiTheftSettings()
        a.keepAwakeLidClosed = true
        a.selfieEnabled = true
        let c = AntiTheftCoordinator.controllerSettings(a)
        #expect(!c.keepAwakeLidClosed && c.selfieEnabled)
        #expect(!AntiTheftConfig(settings: c).keepAwake)
    }

    @Test("phase C debug actions parse; unknown switches are errors")
    func debugActions() {
        let (actions, errors) = DebugAction.parse("antiTheft.arm@1,antiTheft.disarm@2,keepAwake.on@3,keepAwake.off@4,keepAwake.repair@5,testSiren@6,motionCues.recenter@7,motionCues.reset@8,lidEffects.preview@9,setting=motionCues.enabled:on@10,setting=usb.followSlapPack:off@11,setting=foo:on@12,setting=antiTheft.enabled:maybe@13")
        #expect(actions.map(\.kind) == [.antiTheftArm, .antiTheftDisarm, .keepAwake(true), .keepAwake(false), .keepAwakeRepair,
                                       .testSiren, .motionCuesRecenter, .motionCuesReset, .lidEffectsPreview,
                                       .setting("motionCues.enabled", true), .setting("usb.followSlapPack", false)])
        #expect(errors.count == 2)
    }

    @Test("flow words for the log: accelerating → down, braking → up, turns → sideways")
    func flowWords() {
        #expect(VisualCoordinator.flowWords((0, 0.5)) == "down: accelerating")
        #expect(VisualCoordinator.flowWords((0, -0.5)) == "up: braking")
        #expect(VisualCoordinator.flowWords((0.3, 0)) == "right: turning left")
        #expect(VisualCoordinator.flowWords((0, 0)) == "still")
    }

    @Test("AppEnvironment reads the phase C switches (lenient safety flags, strict dry-run flags)")
    func environment() {
        let e = AppEnvironment(["SLAPPER_SAFE_MODE": "yes", "SLAPPER_SYSTEM_DRY_RUN": "1", "SLAPPER_MOTIONCUES_DRY_RUN": "1",
                                "SLAPPER_LIDFX_DRY_RUN": "true", "SLAPPER_SELFIE_DRY_RUN": "on"])
        #expect(e.safeMode && e.systemDryRun && e.motionCuesDryRun && e.lidEffectsDryRun && e.selfieDryRun)
        let off = AppEnvironment(["SLAPPER_SAFE_MODE": "0", "SLAPPER_SYSTEM_DRY_RUN": "no"])
        #expect(!off.safeMode && !off.systemDryRun && !off.motionCuesDryRun && !off.lidEffectsDryRun)
        #expect(AppEnvironment(["SLAPPER_SAFE_MODE": "please"]).safeMode)
    }
}
