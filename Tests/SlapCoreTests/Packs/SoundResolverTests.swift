// SoundResolverTests.swift — every fallback path of SoundResolver (docs/ARCHITECTURE.md §9).
import Foundation
import Testing
@testable import SlapCore

@Suite("SoundResolver")
struct SoundResolverTests {
    @Test("fallbackKeys: prefix chain, then voice clips for non-slap keys", arguments: [
        ("usb.attach", true, ["usb.attach", "usb", "slap.slap", "slap"]),
        ("usb.attach", false, ["usb.attach", "usb"]),
        ("usb.detach", true, ["usb.detach", "usb", "slap.tap", "slap"]),
        ("lid.open", true, ["lid.open", "lid", "slap.slap", "slap"]),
        ("lid.close", true, ["lid.close", "lid", "slap.tap", "slap"]),
        ("power.connect", true, ["power.connect", "power", "slap.slap", "slap"]),
        ("power.disconnect", true, ["power.disconnect", "power", "slap.tap", "slap"]),
        ("combo.tier3", true, ["combo.tier3", "combo", "slap"]),
        ("combo.hit.heavy", true, ["combo.hit.heavy", "combo.hit", "combo", "slap"]),
        ("alarm.siren1", true, ["alarm.siren1", "alarm", "slap.punch", "slap"]),
        ("alarm.armed", false, ["alarm.armed", "alarm"]),
        ("usb.attach.dock", true, ["usb.attach.dock", "usb.attach", "usb", "slap.slap", "slap"]),
        ("slap.punch", true, ["slap.punch", "slap"]),
        ("slap", true, ["slap"]),
        ("lid.creak", true, ["lid.creak", "lid"]),
        ("weird", true, ["weird"]),
    ] as [(String, Bool, [String])])
    func fallbackKeys(key: String, voice: Bool, expected: [String]) {
        #expect(SoundResolver.fallbackKeys(for: key, allowVoiceClips: voice) == expected)
    }

    /// goat: slap + slap.slap (no slap.tap/punch); usb: usb.* + power.*; lid; creak; combo; alarm;
    /// custom: files in two groups with gains; generic: a plain "usb" group.
    private func packs(_ fx: PacksFixture) throws -> [String: SoundPack] {
        try fx.pack("goat", name: "山羊", groups: ["slap": ["g1.caf", "g2.caf"], "slap.slap": ["gs.caf"]])
        try fx.pack("usb", name: "USB", groups: ["usb.attach": ["ua.caf"], "usb.detach": ["ud.caf"],
                                                  "power.connect": ["pc.caf"], "power.disconnect": ["pd.caf"]])
        try fx.pack("lid", name: "Lid", groups: ["lid.open": ["lo.caf"], "lid.close": ["lc.caf"]])
        try fx.pack("creak", name: "Creak", groups: ["lid.creak": ["cr1.caf", "cr2.caf"]])
        try fx.pack("combo", name: "Combo", groups: ["combo.hit.light": ["hl.caf"], "combo.tier3": ["t3.caf"], "combo.ko": ["ko.caf"]])
        try fx.pack("alarm", name: "Alarm", groups: ["alarm.siren2": ["s2.caf"], "alarm.armed": ["ar.caf"]])
        try fx.pack("custom", name: "Custom", groups: ["slap": ["a.caf", "b.caf"], "usb.attach": ["b.caf"], "lid.open": []]) {
            $0.groups["slap"]?.gain = 0.5
            $0.groups["usb.attach"]?.gain = 1.5
        }
        try fx.file("custom/unlisted.caf")
        try fx.pack("generic", name: "Generic", groups: ["usb": ["gen.caf"], "slap.tap": ["tap.caf"], "slap.punch": ["pun.caf"]])
        var out: [String: SoundPack] = [:]
        for id in ["goat", "usb", "lid", "creak", "combo", "alarm", "custom", "generic"] {
            out[id] = try SoundPack(directory: fx.url(id))
        }
        return out
    }

    private func names(_ r: SoundResolution?) -> [String] { r?.urls.map(\.lastPathComponent) ?? [] }

    @Test(".none plays nothing; .packDefault uses the mode's pack")
    func basics() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let r = SoundResolver(packs: try packs(fx))
        #expect(r.resolve(.none, defaultKey: EventKey.usbAttach, modePackID: "usb", allowVoiceClips: true) == nil)
        let a = try #require(r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "usb", allowVoiceClips: true))
        #expect(a.packID == "usb" && a.groupKey == "usb.attach" && names(a) == ["ua.caf"] && !a.isLoop)
        #expect(a.urls == [fx.url("usb/ua.caf")])
        #expect(a.group == SoundGroup(files: ["ua.caf"]))
    }

    @Test("USB Moaner with a voice pack: usb.attach → slap.slap, usb.detach → slap (no slap.tap)")
    func voiceClips() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let r = SoundResolver(packs: try packs(fx))
        let attach = r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: true)
        #expect(attach?.packID == "goat" && attach?.groupKey == "slap.slap" && names(attach) == ["gs.caf"])
        let detach = r.resolve(.packDefault, defaultKey: EventKey.usbDetach, modePackID: "goat", allowVoiceClips: true)
        #expect(detach?.packID == "goat" && detach?.groupKey == "slap" && names(detach) == ["g1.caf", "g2.caf"])
        let close = r.resolve(.pack(id: "generic", key: nil), defaultKey: EventKey.lidClose, modePackID: "x", allowVoiceClips: true)
        #expect(close?.packID == "generic" && close?.groupKey == "slap.tap")
        let siren = r.resolve(.pack(id: "generic", key: EventKey.alarmSiren(1)), defaultKey: "x", modePackID: "x", allowVoiceClips: true)
        #expect(siren?.groupKey == "slap.punch" && siren?.isLoop == false)
    }

    @Test("without voice clips the event packs serve the key (power.connect lives in the usb pack)")
    func eventPackFallback() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let r = SoundResolver(packs: try packs(fx))
        let attach = r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: false)
        #expect(attach?.packID == "usb" && attach?.groupKey == "usb.attach")
        for mode in ["goat", "lid", "custom", "missing-pack"] {
            let pc = r.resolve(.packDefault, defaultKey: EventKey.powerConnect, modePackID: mode, allowVoiceClips: false)
            #expect(pc?.packID == "usb" && names(pc) == ["pc.caf"], "\(mode)")
        }
        let pd = r.resolve(.pack(id: "usb", key: EventKey.powerDisconnect), defaultKey: "x", modePackID: "x", allowVoiceClips: false)
        #expect(pd?.packID == "usb" && names(pd) == ["pd.caf"])
        let open = r.resolve(.pack(id: "missing", key: nil), defaultKey: EventKey.lidOpen, modePackID: "x", allowVoiceClips: true)
        #expect(open?.packID == "lid" && open?.groupKey == "lid.open")
        // An empty group in the selected pack is skipped (custom lists lid.open with no files).
        let customOpen = r.resolve(.pack(id: "custom", key: EventKey.lidOpen), defaultKey: "x", modePackID: "x", allowVoiceClips: false)
        #expect(customOpen?.packID == "lid")
        // Voice clips of the selected pack come before the event packs (§9 order).
        let voiceFirst = r.resolve(.pack(id: "goat", key: EventKey.powerConnect), defaultKey: "x", modePackID: "x", allowVoiceClips: true)
        #expect(voiceFirst?.packID == "goat" && voiceFirst?.groupKey == "slap.slap")
    }

    @Test("event packs use the prefix chain only, in eventPackFallback order")
    func eventPackOrder() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let all = try packs(fx)
        let r = SoundResolver(packs: all)
        // Creak is never served by voice clips: goat → (no lid.creak) → creak pack.
        let creak = r.resolve(.packDefault, defaultKey: EventKey.lidCreak, modePackID: "goat", allowVoiceClips: true)
        #expect(creak?.packID == "creak" && creak?.isLoop == true && names(creak) == ["cr1.caf", "cr2.caf"])
        let siren = r.resolve(.pack(id: "alarm", key: EventKey.alarmSiren(2)), defaultKey: "x", modePackID: "x", allowVoiceClips: true)
        #expect(siren?.packID == "alarm" && siren?.isLoop == true)
        let tier = r.resolve(.packDefault, defaultKey: EventKey.comboTier(3), modePackID: "usb", allowVoiceClips: false)
        #expect(tier?.packID == "combo" && tier?.groupKey == "combo.tier3")
        // Event packs never fall back to voice clips: combo has no slap group, so a missing tier is nil.
        #expect(r.resolve(.packDefault, defaultKey: EventKey.comboTier(5), modePackID: "usb", allowVoiceClips: true) == nil)
        // The selected pack's prefix-chain group wins over the event packs' exact key.
        let generic = r.resolve(.pack(id: "generic", key: EventKey.usbAttach), defaultKey: "x", modePackID: "x", allowVoiceClips: false)
        #expect(generic?.packID == "generic" && generic?.groupKey == "usb")
        // Custom fallback order.
        let lidFirst = SoundResolver(packs: all, eventPackFallback: ["custom", "usb"])
        let viaCustom = lidFirst.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: false)
        #expect(viaCustom?.packID == "custom" && viaCustom?.group.gain == 1.5)
        let none = SoundResolver(packs: all, eventPackFallback: [])
        #expect(none.resolve(.packDefault, defaultKey: EventKey.powerConnect, modePackID: "goat", allowVoiceClips: false) == nil)
        #expect(r.resolve(.packDefault, defaultKey: "foo.bar", modePackID: "goat", allowVoiceClips: true) == nil)
        #expect(SoundResolver(packs: [:]).resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "usb",
                                                  allowVoiceClips: true) == nil)
    }

    @Test(".file resolves only for a file the pack lists; its group (and gain) comes along")
    func fileRefs() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let r = SoundResolver(packs: try packs(fx))
        let a = try #require(r.resolve(.file(packID: "custom", file: "a.caf"), defaultKey: EventKey.usbAttach, modePackID: "x",
                                       allowVoiceClips: false))
        #expect(a.packID == "custom" && a.groupKey == "slap" && a.group.gain == 0.5 && a.urls == [fx.url("custom/a.caf")])
        // b.caf is in "slap" and "usb.attach": the slot's key chain picks usb.attach (gain 1.5) …
        let b = r.resolve(.file(packID: "custom", file: "b.caf"), defaultKey: EventKey.usbAttach, modePackID: "x", allowVoiceClips: false)
        #expect(b?.groupKey == "usb.attach" && b?.group.gain == 1.5 && names(b) == ["b.caf"])
        // … otherwise the first listing group by key.
        let b2 = r.resolve(.file(packID: "custom", file: "b.caf"), defaultKey: EventKey.lidOpen, modePackID: "x", allowVoiceClips: false)
        #expect(b2?.groupKey == "slap" && b2?.group.gain == 0.5)
        // On disk but not listed, unknown file, unknown pack → nil (no fallback for .file).
        #expect(r.resolve(.file(packID: "custom", file: "unlisted.caf"), defaultKey: "slap", modePackID: "x", allowVoiceClips: true) == nil)
        #expect(r.resolve(.file(packID: "custom", file: "zzz.caf"), defaultKey: "slap", modePackID: "x", allowVoiceClips: true) == nil)
        #expect(r.resolve(.file(packID: "nope", file: "a.caf"), defaultKey: "slap", modePackID: "x", allowVoiceClips: true) == nil)
        // A loop file keeps its loop flag.
        let cr = r.resolve(.file(packID: "creak", file: "cr2.caf"), defaultKey: EventKey.lidCreak, modePackID: "x", allowVoiceClips: false)
        #expect(cr?.isLoop == true && names(cr) == ["cr2.caf"])
    }

    @Test("settings defaults resolve against packs shaped like the built-ins")
    func settingsDefaults() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let r = SoundResolver(packs: try packs(fx))
        let s = SlapperSettings()
        let open = r.resolve(s.lid.openSound, defaultKey: EventKey.lidOpen, modePackID: s.lid.creakPackID, allowVoiceClips: false)
        #expect(open?.packID == "lid" && open?.groupKey == "lid.open")
        let close = r.resolve(s.lid.closeSound, defaultKey: EventKey.lidClose, modePackID: s.lid.creakPackID, allowVoiceClips: false)
        #expect(close?.packID == "lid" && close?.groupKey == "lid.close")
        let connect = r.resolve(s.power.connectSound, defaultKey: EventKey.powerConnect, modePackID: s.usb.packID, allowVoiceClips: false)
        #expect(connect?.packID == "usb" && connect?.groupKey == "power.connect")
        let attach = r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: s.usb.packID, allowVoiceClips: s.usb.useVoiceClips)
        #expect(attach?.packID == "usb" && attach?.groupKey == "usb.attach")
    }
}
