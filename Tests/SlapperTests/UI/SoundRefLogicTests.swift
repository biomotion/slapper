// SoundRefLogicTests.swift — (B-ui) The picker's resolution mirror agrees with the real
// SoundResolver over every built-in pack, key and slot; candidates, key/file choices, switching and captions.
import Foundation
import Testing
@testable import Slapper
import SlapCore

@Suite("B-ui SoundRefLogic")
@MainActor
struct SoundRefLogicTests {
    let packs = Fixture.packs()
    let builtIn = Fixture.builtIn

    /// Group lists from the real manifests (built-ins) and the fixture's imported pack.
    var groups: PackGroupsLookup {
        let builtIn = self.builtIn
        let custom = PackManifestIndex.shared.groups(for: Fixture.customSummary)
        return { id in
            if id == "custom-cat" { return custom }
            return builtIn[id].map { $0.manifest.groups.filter { !$0.value.files.isEmpty }.mapValues(\.files) }
        }
    }

    private func mirror(_ r: SoundRefResolution) -> (String, String)? {
        switch r {
        case .group(let p, let k, _): (p, k)
        case .file(let p, _, let k): (p, k ?? "?")
        case .silent: nil
        }
    }

    @Test("fixture loads every built-in pack")
    func fixture() {
        #expect(builtIn.count >= 14)
        for id in ["usb", "lid", "creak", "whiny", "goat", "combo", "alarm"] { #expect(builtIn[id] != nil, "missing \(id)") }
    }

    @Test("resolution matches SoundResolver for every slot, pack, key and file (built-in packs)")
    func agreesWithSoundResolver() {
        let resolver = SoundResolver(packs: builtIn)
        let summaries = Fixture.builtInSummaries()
        var slots: [SoundSlot] = [.lid(.opened), .lid(.closed), .power(.connected), .power(.disconnected)]
        for mode in builtIn.keys.sorted() + ["missing-pack"] {
            for voice in [true, false] {
                for key in [EventKey.usbAttach, EventKey.usbDetach] {
                    slots.append(SoundSlot(defaultKey: key, modePackID: mode, allowVoiceClips: voice))
                }
            }
        }
        slots.append(SoundSlot(defaultKey: "usb.attach.dock", modePackID: "usb", allowVoiceClips: true))
        slots.append(SoundSlot(defaultKey: "alarm.siren2", modePackID: "whiny", allowVoiceClips: true))
        var refs: [SoundRef] = [.none, .packDefault, .pack(id: "missing-pack", key: nil), .file(packID: "usb", file: "nope.caf")]
        for (id, pack) in builtIn {
            refs.append(.pack(id: id, key: nil))
            for key in pack.keys {
                refs.append(.pack(id: id, key: key))
                if let file = pack.manifest.groups[key]?.files.first { refs.append(.file(packID: id, file: file)) }
            }
        }
        var compared = 0
        for slot in slots {
            for ref in refs {
                let real = resolver.resolve(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID,
                                            allowVoiceClips: slot.allowVoiceClips).map { ($0.packID, $0.groupKey) }
                let mine = mirror(SoundRefLogic.resolve(ref, slot: slot, packs: summaries, groups: groups))
                #expect(real?.0 == mine?.0 && real?.1 == mine?.1, "\(ref) in \(slot): resolver \(String(describing: real)) vs UI \(String(describing: mine))")
                compared += 1
            }
        }
        #expect(compared > 2000)
    }

    @Test("fallback kinds: exact, prefix, voice, event pack, missing pack, chosen silence, missing file")
    func fallbackKinds() {
        let usbVoice = SoundSlot(defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: true)
        let usbPlain = SoundSlot(defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: false)
        #expect(SoundRefLogic.resolve(.pack(id: "usb", key: nil), slot: usbVoice, packs: packs) == .group(packID: "usb", key: "usb.attach", fallback: .exact))
        #expect(SoundRefLogic.resolve(.packDefault, slot: usbVoice, packs: packs) == .group(packID: "goat", key: "slap.slap", fallback: .voice))
        #expect(SoundRefLogic.resolve(.packDefault, slot: usbPlain, packs: packs)
                == .group(packID: "usb", key: "usb.attach", fallback: .eventPack(requested: "goat")))
        let dock = SoundSlot(defaultKey: "usb.attach.dock", modePackID: "usb", allowVoiceClips: true)
        #expect(SoundRefLogic.resolve(.packDefault, slot: dock, packs: packs) == .group(packID: "usb", key: "usb.attach", fallback: .prefix))
        #expect(SoundRefLogic.resolve(.pack(id: "gone", key: nil), slot: .lid(.opened), packs: packs)
                == .group(packID: "lid", key: "lid.open", fallback: .eventPack(requested: "gone")))
        #expect(SoundRefLogic.resolve(.none, slot: .lid(.opened), packs: packs) == .silent(.chosen))
        #expect(SoundRefLogic.resolve(.pack(id: "gone", key: "no.such"), slot: .lid(.opened), packs: packs) == .silent(.missingPack("gone")))
        #expect(SoundRefLogic.resolve(.pack(id: "usb", key: "no.such"), slot: .lid(.opened), packs: packs) == .silent(.missingKey("no.such")))
        #expect(SoundRefLogic.resolve(.file(packID: "custom-cat", file: "purr.caf"), slot: .lid(.closed), packs: packs, groups: groups)
                == .file(packID: "custom-cat", file: "purr.caf", key: "lid.close"))
        #expect(SoundRefLogic.resolve(.file(packID: "custom-cat", file: "x.caf"), slot: .lid(.closed), packs: packs, groups: groups)
                == .silent(.missingFile(packID: "custom-cat", file: "x.caf")))
        #expect(SoundRefLogic.resolve(.file(packID: "gone", file: "x.caf"), slot: .lid(.closed), packs: packs, groups: groups)
                == .silent(.missingPack("gone")))
        // Unknown file lists are trusted.
        #expect(SoundRefLogic.resolve(.file(packID: "custom-cat", file: "x.caf"), slot: .lid(.closed), packs: packs)
                == .file(packID: "custom-cat", file: "x.caf", key: nil))
    }

    @Test("slots: USB follows the USB Moaner settings; lid → lid pack; charger → usb pack; voice clips for lid/power")
    func slots() {
        var s = SlapperSettings()
        s.usb.packID = "whiny"
        s.usb.useVoiceClips = false
        #expect(SoundSlot.usb(.attached, settings: s) == SoundSlot(defaultKey: "usb.attach", modePackID: "whiny", allowVoiceClips: false))
        #expect(SoundSlot.usb(.detached, settings: s).defaultKey == "usb.detach")
        #expect(SoundSlot.lid(.opened) == SoundSlot(defaultKey: "lid.open", modePackID: "lid", allowVoiceClips: true))
        #expect(SoundSlot.lid(.closed).defaultKey == "lid.close")
        #expect(SoundSlot.power(.connected) == SoundSlot(defaultKey: "power.connect", modePackID: "usb", allowVoiceClips: true))
        #expect(SoundSlot.power(.disconnected).defaultKey == "power.disconnect")
        // The v2 defaults resolve to the built-in event packs.
        let d = SlapperSettings()
        #expect(SoundRefLogic.resolve(d.lid.openSound, slot: .lid(.opened), packs: packs) == .group(packID: "lid", key: "lid.open", fallback: .exact))
        #expect(SoundRefLogic.resolve(d.power.connectSound, slot: .power(.connected), packs: packs)
                == .group(packID: "usb", key: "power.connect", fallback: .exact))
        var chimes = d
        chimes.usb.followSlapPack = false            // phase C: USB Moaner follows the slap pack by default
        #expect(SoundRefLogic.resolve(.packDefault, slot: .usb(.detached, settings: chimes), packs: packs)
                == .group(packID: "usb", key: "usb.detach", fallback: .exact))
        #expect(SoundRefLogic.resolve(.packDefault, slot: .usb(.detached, settings: d), packs: packs)
                == .group(packID: "whiny", key: "slap.tap", fallback: .voice))
    }

    @Test("candidate packs: event key first, then voice packs, then the rest; loops-only and hidden packs left out")
    func candidates() {
        let slot = SoundSlot.usb(.attached, settings: SlapperSettings())
        let ids = SoundRefLogic.candidatePacks(packs, slot: slot).map(\.id)
        #expect(ids.first == "usb")
        #expect(!ids.contains("creak"))                          // only a loop
        let firstVoice = ids.firstIndex(of: "whiny")!, lid = ids.firstIndex(of: "lid")!, alarm = ids.firstIndex(of: "alarm")!
        #expect(ids.firstIndex(of: "custom-cat")! == 1)          // has usb.attach (fitness 0), after usb by picker order
        #expect(firstVoice < lid && firstVoice < alarm)          // voice before explicit-key-only packs
        let hidden = SoundRefLogic.candidatePacks(packs, slot: slot, hidden: ["whiny", "creak"]).map(\.id)
        #expect(!hidden.contains("whiny"))
        let kept = SoundRefLogic.candidatePacks(packs, slot: slot, hidden: ["whiny"], including: "whiny").map(\.id)
        #expect(kept.contains("whiny"))
        // A selected loop-only pack stays listed (at the end) so the picker keeps a tag.
        #expect(SoundRefLogic.candidatePacks(packs, slot: slot, including: "creak").map(\.id).last == "creak")
        // Without voice clips, voice packs drop behind the packs that have the key (still offered with a key).
        let plain = SoundSlot(defaultKey: "usb.attach", modePackID: "usb", allowVoiceClips: false)
        #expect(SoundRefLogic.fitness(packs.first { $0.id == "whiny" }!, slot: plain) == 2)
        #expect(SoundRefLogic.fitness(packs.first { $0.id == "whiny" }!, slot: slot) == 1)
        #expect(SoundRefLogic.fitness(packs.first { $0.id == "creak" }!, slot: slot) == nil)
    }

    @Test("key and file choices: slot keys first, loops excluded")
    func keyAndFileChoices() {
        let usb = packs.first { $0.id == "usb" }!
        #expect(SoundRefLogic.keyChoices(usb, slot: .power(.connected)) == ["power.connect", "power.disconnect", "usb.attach", "usb.detach"])
        let whiny = packs.first { $0.id == "whiny" }!
        #expect(SoundRefLogic.keyChoices(whiny, slot: .lid(.opened)).prefix(2) == ["slap.slap", "slap"])
        let alarm = packs.first { $0.id == "alarm" }!
        #expect(SoundRefLogic.keyChoices(alarm, slot: .lid(.opened)) == ["alarm.armed", "alarm.disarmed"])
        let catGroups = groups("custom-cat")!
        let files = SoundRefLogic.fileChoices(catGroups, slot: .lid(.closed))
        #expect(files.map(\.key) == ["lid.close", "slap", "usb.attach"])
        #expect(files[1].files == ["meow_01.caf", "meow_02.caf"])
        let creak = SoundRefLogic.fileChoices(groups("creak")!, slot: .lid(.closed))
        #expect(creak.isEmpty)
    }

    @Test("switching choices rewrites the ref sensibly")
    func switching() {
        var chimes = SlapperSettings()
        chimes.usb.followSlapPack = false            // the USB pack itself (phase C default: the slap pack)
        let slot = SoundSlot.usb(.attached, settings: chimes)
        #expect(SoundRefLogic.switching(.none, to: .packDefault, slot: slot, packs: packs, groups: groups) == .packDefault)
        #expect(SoundRefLogic.switching(.packDefault, to: .none, slot: slot, packs: packs, groups: groups) == .none)
        #expect(SoundRefLogic.switching(.packDefault, to: .pack, slot: slot, packs: packs, groups: groups) == .pack(id: "usb", key: nil))
        #expect(SoundRefLogic.switching(.file(packID: "custom-cat", file: "purr.caf"), to: .pack, slot: slot, packs: packs, groups: groups)
                == .pack(id: "custom-cat", key: nil))
        // To a single file: the imported pack's file for the slot first.
        #expect(SoundRefLogic.switching(.packDefault, to: .file, slot: slot, packs: packs, groups: groups)
                == .file(packID: "custom-cat", file: "plug-meow.caf"))
        // From an explicit pack: that pack's file for the explicit key.
        let goatFile = builtIn["goat"]!.manifest.groups["slap.tap"]!.files.first!
        #expect(SoundRefLogic.switching(.pack(id: "goat", key: "slap.tap"), to: .file, slot: slot, packs: packs, groups: groups)
                == .file(packID: "goat", file: goatFile))
        // Same choice keeps the ref; nothing with files → unchanged.
        let ref = SoundRef.pack(id: "lid", key: "lid.close")
        #expect(SoundRefLogic.switching(ref, to: .pack, slot: slot, packs: packs, groups: groups) == ref)
        #expect(SoundRefLogic.switching(.packDefault, to: .file, slot: slot, packs: packs, groups: { _ in nil }) == .packDefault)
    }

    @Test("setting the pack keeps an explicit key only if the new pack has it")
    func settingPack() {
        let slot = SoundSlot.power(.connected)
        #expect(SoundRefLogic.settingPack("whiny", in: .pack(id: "usb", key: "usb.detach"), slot: slot, packs: packs, groups: groups)
                == .pack(id: "whiny", key: nil))
        #expect(SoundRefLogic.settingPack("usb", in: .pack(id: "custom-cat", key: "usb.attach"), slot: slot, packs: packs, groups: groups)
                == .pack(id: "usb", key: "usb.attach"))
        #expect(SoundRefLogic.settingPack("lid", in: .packDefault, slot: slot, packs: packs, groups: groups) == .pack(id: "lid", key: nil))
        let usbFile = builtIn["usb"]!.manifest.groups["power.connect"]!.files.first!
        #expect(SoundRefLogic.settingPack("usb", in: .file(packID: "custom-cat", file: "purr.caf"), slot: slot, packs: packs, groups: groups)
                == .file(packID: "usb", file: usbFile))
        #expect(SoundRefLogic.settingPack("creak", in: .file(packID: "usb", file: usbFile), slot: slot, packs: packs, groups: groups)
                == .file(packID: "usb", file: usbFile))          // creak has no one-shot file: unchanged
    }

    @Test("captions say what plays and why")
    func captions() {
        let slot = SoundSlot(defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: true)
        func text(_ ref: SoundRef, _ s: SoundSlot? = nil) -> String {
            let s = s ?? slot
            return SoundRefLogic.describe(SoundRefLogic.resolve(ref, slot: s, packs: packs, groups: groups), slot: s, packs: packs, groups: groups)
        }
        #expect(text(.pack(id: "usb", key: nil)) == "會播放「USB 插拔」的「USB 插入」（6 個音效隨機）。")
        #expect(text(.packDefault) == "「山羊（咩咩叫到崩潰尖叫）」沒有 USB 插入音效，改用它的「拍打」（8 個音效隨機）。")
        let plain = SoundSlot(defaultKey: EventKey.usbAttach, modePackID: "goat", allowVoiceClips: false)
        #expect(text(.packDefault, plain) == "「山羊（咩咩叫到崩潰尖叫）」沒有 USB 插入音效，改用內建「USB 插拔」的「USB 插入」（6 個音效隨機）。")
        #expect(text(.pack(id: "gone", key: nil), .lid(.opened)).contains("「gone」已經不存在，改用內建「開蓋／闔蓋」的「開蓋」"))
        #expect(text(.none) == "不出聲。")
        #expect(text(.file(packID: "custom-cat", file: "purr.caf"), .lid(.closed)) == "只播放「我家的貓」裡的 purr.caf。")
        #expect(text(.file(packID: "custom-cat", file: "x.caf"), .lid(.closed)) == "「我家的貓」裡沒有 x.caf，不會出聲。")
        #expect(text(.pack(id: "gone", key: "no.such"), .lid(.opened)) == "找不到音效包「gone」，不會出聲。")
        #expect(text(.pack(id: "usb", key: "no.such"), .lid(.opened)) == "找不到可用的開蓋音效，不會出聲。")
        #expect(text(.file(packID: "custom-cat", file: "plug-meow.caf")).contains("plug-meow.caf"))
    }

    @Test("預設 stands for the slot's default ref where one is given (charger rules → the mode's sound)")
    func effectiveRef() {
        let mode = SoundRef.pack(id: "lid", key: "lid.open")
        #expect(SoundRefLogic.effective(.packDefault, defaultRef: mode) == mode)
        #expect(SoundRefLogic.effective(.packDefault, defaultRef: nil) == .packDefault)
        #expect(SoundRefLogic.effective(.none, defaultRef: mode) == .none)
        #expect(SoundRefLogic.effective(.pack(id: "usb", key: nil), defaultRef: mode) == .pack(id: "usb", key: nil))
        // Agrees with the rule engine: a matched rule left at 預設 plays the mode's sound.
        var s = PowerModeSettings()
        s.connectSound = mode
        var rule = ChargerRule()
        rule.match.minWatts = 60
        s.chargerRules = [rule]
        let (sound, _) = ChargerRuleEngine.sound(for: .connected, adapter: Fixture.magsafe, settings: s)
        #expect(sound == SoundRefLogic.effective(rule.connect, defaultRef: s.connectSound))
    }

    @Test("short labels for rule rows")
    func shortLabels() {
        #expect(SoundRefLogic.shortLabel(.none, packs: packs) == "不出聲")
        #expect(SoundRefLogic.shortLabel(.packDefault, packs: packs) == "預設")
        #expect(SoundRefLogic.shortLabel(.pack(id: "usb", key: nil), packs: packs) == "USB 插拔")
        #expect(SoundRefLogic.shortLabel(.pack(id: "usb", key: "usb.detach"), packs: packs) == "USB 插拔・USB 拔除")
        #expect(SoundRefLogic.shortLabel(.pack(id: "gone", key: nil), packs: packs) == "gone")
        #expect(SoundRefLogic.shortLabel(.file(packID: "custom-cat", file: "sub/purr.caf"), packs: packs) == "purr.caf")
        #expect(ChargerRuleRow.label(.packDefault, packs) == "同上方設定")
        #expect(ChargerRuleRow.label(.none, packs) == "不出聲")
        #expect(SoundRefLogic.shortLabel(.pack(id: "lid", key: "lid.close"), packs: packs) == "開蓋／闔蓋・闔蓋")
    }

    @Test("pack names: the two built-in packs with the old wording show the current terms; others as they are")
    func packNames() {
        let lid = packs.first { $0.id == "lid" }!
        let creak = packs.first { $0.id == "creak" }!
        #expect(!PackNames.display(lid).contains("開合") && !PackNames.display(creak).contains("開合"))
        #expect(PackNames.display(creak).contains("蓋子吱嘎聲") || creak.name != "開合吱嘎聲")
        #expect(PackNames.display(id: "usb", packs: packs) == "USB 插拔")
        #expect(PackNames.display(id: "gone", packs: packs) == "gone")
        // Only built-in packs with exactly the old name are renamed (an imported pack keeps its own name).
        var imported = lid
        imported.source = .user
        #expect(PackNames.display(imported) == lid.name)
        var renamed = lid
        renamed.name = "開關蓋"
        #expect(PackNames.display(renamed) == "開關蓋")
        #expect(SoundRefPicker.packLabel(creak).hasSuffix(PackNames.display(creak)))
        for p in packs { #expect(!SoundRefPicker.packLabel(p).contains("開合"), "\(p.id)") }
    }

    @Test("manifest index reads file lists, caches, re-reads after a change, nil for missing manifests")
    func manifestIndex() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bui-index-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("manifest.json")
        try Data(#"{"id":"x","name":"X","groups":{"slap":{"files":["a.caf"]},"empty":{"files":[]}}}"#.utf8).write(to: url)
        let summary = PackSummary(id: "x", name: "X", category: .custom, playMode: .random, keys: ["slap"], fileCount: 1,
                                  source: .user, directory: dir)
        let index = PackManifestIndex()
        #expect(index.groups(for: summary) == ["slap": ["a.caf"]])
        try Data(#"{"id":"x","name":"X","groups":{"slap":{"files":["a.caf","b.caf"]}}}"#.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)
        #expect(index.groups(for: summary) == ["slap": ["a.caf", "b.caf"]])
        let missing = PackSummary(id: "y", name: "Y", category: .custom, playMode: .random, keys: [], fileCount: 0,
                                  source: .user, directory: dir.appendingPathComponent("nope"))
        #expect(index.groups(for: missing) == nil)
        #expect(index.lookup([summary])("x") == ["slap": ["a.caf", "b.caf"]])
        #expect(index.lookup([summary])("y") == nil)
    }
}
