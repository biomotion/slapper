// BuiltInPacksTests.swift — loads every shipped pack under Resources/Packs (read-only: nothing is written)
// through PackLibrary and SoundResolver. Tolerant of packs adding v2 fields (category, playMode …).
import Foundation
import Testing
@testable import SlapCore

@Suite("Built-in packs (Resources/Packs, read-only)")
struct BuiltInPacksTests {
    /// <repo>/Resources/Packs, found from this file's location.
    private static let packsRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()      // Packs
        .deletingLastPathComponent()      // SlapCoreTests
        .deletingLastPathComponent()      // Tests
        .deletingLastPathComponent()      // repo
        .appendingPathComponent("Resources/Packs", isDirectory: true)

    static let slapPacks = ["whiny", "man", "scream", "gentleman", "goat", "metal", "fart", "cartoon", "animals"]
    static let eventPacks = ["creak", "lid", "usb"]
    static let expected = Set(slapPacks + eventPacks + ["combo", "alarm"])

    private func library() throws -> PackLibrary {
        try #require(FileManager.default.fileExists(atPath: Self.packsRoot.appendingPathComponent("whiny/manifest.json").path))
        return PackLibrary(roots: [PackRoot(url: Self.packsRoot, source: .builtIn)])
    }

    @Test("all 14 packs load with no issues")
    func loadAll() throws {
        let lib = try library()
        // "default" was the first version's pack; an old checkout may still have its folder without the clips.
        let issues = lib.issues.filter { $0.directory.lastPathComponent != "default" }
        #expect(issues == [], "\(issues.map { "\($0.directory.lastPathComponent): \($0.message)" })")
        let ids = Set(lib.summaries.map(\.id))
        #expect(Self.expected.isSubset(of: ids), "missing: \(Self.expected.subtracting(ids).sorted())")
        for id in ids {
            let pack = try lib.pack(id: id)
            try pack.validateV2()
            #expect(!pack.allURLs.isEmpty, "\(id)")
            for url in pack.allURLs {
                #expect(PackFormat.audioExtensions.contains(url.pathExtension.lowercased()), "\(id): \(url.lastPathComponent)")
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
                #expect(size > 0, "\(id): \(url.lastPathComponent) is empty")
            }
            #expect(lib.summary(id: id)?.source == .builtIn)
        }
    }

    @Test("categories and play modes (manifest or inferred)")
    func categories() throws {
        let lib = try library()
        for id in Self.slapPacks {
            let s = try #require(lib.summary(id: id), "\(id)")
            #expect([.voice, .effect].contains(s.category), "\(id): \(s.category)")
            #expect(s.hasSlapSounds && s.keys.contains(EventKey.slap), "\(id)")
            #expect(s.keys.contains(EventKey.slap(.tap)) && s.keys.contains(EventKey.slap(.punch)), "\(id)")
            #expect([.tiered, .escalation, .forceOrdered, .random].contains(s.playMode), "\(id): \(s.playMode)")
        }
        for id in Self.eventPacks {
            let s = try #require(lib.summary(id: id), "\(id)")
            #expect(s.category == .event && !s.hasSlapSounds, "\(id)")
        }
        let combo = try #require(lib.summary(id: "combo"))
        #expect(combo.category == .combo && combo.playMode == .combo && combo.hasSlapSounds)
        for n in 1...8 { #expect(combo.keys.contains(EventKey.comboTier(n)), "combo.tier\(n)") }
        #expect(combo.keys.contains(EventKey.comboKO))
        #expect([EventKey.comboHitLight, EventKey.comboHitMedium, EventKey.comboHitHeavy].allSatisfy(combo.keys.contains))
        let alarm = try #require(lib.summary(id: "alarm"))
        #expect(alarm.category == .alarm && !alarm.hasSlapSounds)
        #expect(lib.resolveSlapPackID(PackFormat.defaultSlapPackID) == "whiny")
        // M1 users of the TTS pack keep it while it ships, and land on whiny once it is removed.
        #expect(lib.resolveSlapPackID("default") == (lib.summary(id: "default") != nil ? "default" : "whiny"))
    }

    @Test("settings defaults and fallbacks resolve against the shipped packs")
    func resolver() throws {
        let lib = try library()
        var packs: [String: SoundPack] = [:]
        for s in lib.summaries { packs[s.id] = try lib.pack(id: s.id) }
        let r = SoundResolver(packs: packs)
        let s = SlapperSettings()

        let attach = r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: s.usb.packID, allowVoiceClips: true)
        #expect(attach?.packID == "usb" && attach?.groupKey == "usb.attach" && attach?.isLoop == false)
        let detach = r.resolve(.packDefault, defaultKey: EventKey.usbDetach, modePackID: s.usb.packID, allowVoiceClips: true)
        #expect(detach?.packID == "usb" && detach?.groupKey == "usb.detach")
        let goatAttach = r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: true)
        #expect(goatAttach?.packID == "goat" && goatAttach?.groupKey == "slap.slap")
        let goatPower = r.resolve(.pack(id: "goat", key: nil), defaultKey: EventKey.powerConnect, modePackID: "x", allowVoiceClips: false)
        #expect(goatPower?.packID == "usb" && goatPower?.groupKey == "power.connect")
        for ref in [s.power.connectSound, s.power.disconnectSound] {
            let p = r.resolve(ref, defaultKey: EventKey.powerConnect, modePackID: "usb", allowVoiceClips: false)
            #expect(p?.packID == "usb" && p?.groupKey.hasPrefix("power.") == true)
        }
        let open = r.resolve(s.lid.openSound, defaultKey: EventKey.lidOpen, modePackID: s.lid.creakPackID, allowVoiceClips: false)
        #expect(open?.packID == "lid" && open?.groupKey == "lid.open")
        let close = r.resolve(s.lid.closeSound, defaultKey: EventKey.lidClose, modePackID: s.lid.creakPackID, allowVoiceClips: false)
        #expect(close?.packID == "lid" && close?.groupKey == "lid.close")
        let creak = r.resolve(.packDefault, defaultKey: EventKey.lidCreak, modePackID: s.lid.creakPackID, allowVoiceClips: false)
        #expect(creak?.packID == "creak" && creak?.isLoop == true && creak?.urls.isEmpty == false)
        for n in 1...3 {
            let siren = r.resolve(.packDefault, defaultKey: EventKey.alarmSiren(n), modePackID: s.antiTheft.sirenPackID, allowVoiceClips: false)
            #expect(siren?.packID == "alarm" && siren?.isLoop == true, "siren\(n)")
        }
        let voiceSiren = r.resolve(.packDefault, defaultKey: EventKey.alarmSiren(1), modePackID: s.antiTheft.sirenVoicePackID, allowVoiceClips: true)
        #expect(voiceSiren?.packID == "whiny" && voiceSiren?.groupKey == "slap.punch" && voiceSiren?.isLoop == false)
        let tier = r.resolve(.packDefault, defaultKey: EventKey.comboTier(8), modePackID: "whiny", allowVoiceClips: false)
        #expect(tier?.packID == "combo")
        for key in [EventKey.alarmArmed, EventKey.alarmDisarmed] {
            #expect(r.resolve(.packDefault, defaultKey: key, modePackID: "whiny", allowVoiceClips: false)?.packID == "alarm")
        }
    }
}
