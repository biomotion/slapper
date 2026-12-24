// FollowSlapPackTests.swift — (C-app) usb.followSlapPack: SlapMac's USB Moaner plays the Slap Mode pack ("same
// voice packs but no slapping required"). Default on for fresh installs and for documents that never changed the
// USB pack; a document from before the field that picked its own USB pack keeps it.
import Foundation
import Testing
@testable import SlapCore

@Suite("usb.followSlapPack (phase C)")
struct FollowSlapPackTests {
    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    @Test("fresh install and M1 migration: on, the USB mode pack is the slap pack")
    func defaults() {
        let fresh = SlapperSettings()
        #expect(fresh.usb.followSlapPack)
        #expect(fresh.usbModePackID == fresh.slap.packID)
        #expect(SettingsCodecV2.load(v2Data: nil, v1: nil).settings.usb.followSlapPack)
        #expect(SettingsMigration.migrate(AppSettings()).usb.followSlapPack)
        var s = SlapperSettings()
        s.slap.packID = "goat"
        #expect(s.usbModePackID == "goat")
        s.usb.followSlapPack = false
        #expect(s.usbModePackID == "usb")
    }

    @Test("a document without the key and the default USB pack: on (the user never changed it)")
    func olderDocumentDefaultPack() {
        let s = SettingsCodecV2.decode(json(["usb": ["enabled": true, "packID": "usb"], "slap": ["packID": "man"]]))
        #expect(s.usb.enabled && s.usb.followSlapPack)
        #expect(s.usbModePackID == "man")
        let noPackKey = SettingsCodecV2.decode(json(["usb": ["enabled": true]]))
        #expect(noPackKey.usb.followSlapPack)
        let noUSB = SettingsCodecV2.decode(json(["slap": ["cooldown": 0.5]]))
        #expect(noUSB.usb.followSlapPack)
    }

    @Test("a document without the key that chose another USB pack keeps playing it")
    func olderDocumentChosenPack() {
        let s = SettingsCodecV2.decode(json(["usb": ["enabled": true, "packID": "goat"]]))
        #expect(!s.usb.followSlapPack)
        #expect(s.usbModePackID == "goat")
    }

    @Test("a stored value wins over the migration rule; round trip keeps it")
    func storedValue() {
        let off = SettingsCodecV2.decode(json(["usb": ["packID": "usb", "followSlapPack": false]]))
        #expect(!off.usb.followSlapPack)
        let on = SettingsCodecV2.decode(json(["usb": ["packID": "goat", "followSlapPack": true]]))
        #expect(on.usb.followSlapPack && on.usbModePackID == on.slap.packID)
        var s = SlapperSettings()
        s.usb.followSlapPack = false
        s.usb.packID = "metal"
        let back = SettingsCodecV2.decode(SettingsCodecV2.encode(s))
        #expect(back == s.sanitized())
        // A wrong type keeps the default (on), like every other leaf.
        let bad = SettingsCodecV2.decode(json(["usb": ["packID": "goat", "followSlapPack": "yes"]]))
        #expect(bad.usb.followSlapPack)
    }
}
