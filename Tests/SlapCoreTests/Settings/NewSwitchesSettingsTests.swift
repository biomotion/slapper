// NewSwitchesSettingsTests.swift — (UX pass) the four switches added to settings.v2 so every feature can be turned
// on and off on its own: antiTheft.playArmCues, antiTheft.motionTriggers, usb.playOnAttach, usb.playOnDetach.
// New installs and older documents (without the keys) get true, so nobody's behaviour changes; explicit values
// round-trip; a wrong type keeps the default.
import Foundation
import Testing
@testable import SlapCore

@Suite("settings.v2: the UX pass's added switches")
struct NewSwitchesSettingsTests {
    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func allOn(_ s: SlapperSettings) -> Bool {
        s.antiTheft.playArmCues && s.antiTheft.motionTriggers && s.usb.playOnAttach && s.usb.playOnDetach
    }

    @Test("fresh install, M1 migration and an empty store: all four on")
    func defaults() {
        #expect(allOn(SlapperSettings()))
        #expect(allOn(SettingsCodecV2.load(v2Data: nil, v1: nil).settings))
        #expect(allOn(SettingsMigration.migrate(AppSettings())))
    }

    @Test("an older document without the keys decodes them as true and keeps everything else")
    func olderDocument() {
        let old = SettingsCodecV2.decode(json([
            "schemaVersion": 2,
            "usb": ["enabled": true, "packID": "usb", "useVoiceClips": false, "playForUnlistedDevices": false],
            "antiTheft": ["enabled": true, "lidTriggers": false, "usbTriggers": true, "overrideSystemVolume": false],
        ]))
        #expect(allOn(old))
        #expect(old.usb.enabled && !old.usb.useVoiceClips && !old.usb.playForUnlistedDevices)
        #expect(old.antiTheft.enabled && !old.antiTheft.lidTriggers && old.antiTheft.usbTriggers && !old.antiTheft.overrideSystemVolume)
        // A document with no usb / antiTheft section at all.
        #expect(allOn(SettingsCodecV2.decode(json(["slap": ["cooldown": 0.5]]))))
    }

    @Test("explicit values round-trip; each key changes only its own field")
    func explicitValues() throws {
        let paths: [(section: String, key: String, read: (SlapperSettings) -> Bool)] = [
            ("antiTheft", "playArmCues", { $0.antiTheft.playArmCues }),
            ("antiTheft", "motionTriggers", { $0.antiTheft.motionTriggers }),
            ("usb", "playOnAttach", { $0.usb.playOnAttach }),
            ("usb", "playOnDetach", { $0.usb.playOnDetach }),
        ]
        for p in paths {
            let s = SettingsCodecV2.decode(json([p.section: [p.key: false]]))
            #expect(!p.read(s), "\(p.key)")
            for other in paths where other.key != p.key { #expect(other.read(s), "\(p.key) changed \(other.key)") }
            var expected = SlapperSettings()
            switch p.key {
            case "playArmCues": expected.antiTheft.playArmCues = false
            case "motionTriggers": expected.antiTheft.motionTriggers = false
            case "playOnAttach": expected.usb.playOnAttach = false
            default: expected.usb.playOnDetach = false
            }
            #expect(s == expected, "\(p.key)")
            let data = try #require(SettingsCodecV2.encode(s))
            #expect(SettingsCodecV2.decode(data) == s, "\(p.key) round-trip")
        }
    }

    @Test("a wrong type keeps the default (true)")
    func wrongType() {
        let s = SettingsCodecV2.decode(json(["usb": ["playOnAttach": "no", "playOnDetach": "maybe"],
                                             "antiTheft": ["playArmCues": "yes", "motionTriggers": "off"]]))
        #expect(allOn(s))
    }
}
