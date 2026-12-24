// PackImportPlannerTests.swift — file-name convention, plan building (loose files, folders, manifest folders),
// limits and pack ids. Fake audio files only: the planner never decodes.
import Foundation
import Testing
@testable import SlapCore

@Suite("PackImportPlanner")
struct PackImportPlannerTests {
    @Test("file name → group key", arguments: [
        ("slap-punch_03.wav", "slap.punch"),
        ("Slap Tap (2).mp3", "slap.tap"),
        ("usb_attach.m4a", "usb.attach"),
        ("usb_attach.mp3", "usb.attach"),
        ("USB-Detach-7.flac", "usb.detach"),
        ("open.wav", "lid.open"),
        ("close.aiff", "lid.close"),
        ("charger-in.caf", "power.connect"),
        ("charger_out (4).ogg", "power.disconnect"),
        ("random.flac", "slap"),
        ("random_2.flac", "slap"),
        ("tap_3.wav", "slap.tap"),
        ("PUNCH-12.OGG", "slap.punch"),
        ("hit.opus", "slap.slap"),
        ("plug.wav", "usb.attach"),
        ("unplug-2.wav", "usb.detach"),
        ("combo-hit-heavy_04.caf", "combo.hit.heavy"),
        ("combo-hit.wav", "combo.hit"),
        ("combo-tier1_01.caf", "combo.tier1"),
        ("combo-tier12.caf", "combo.tier12"),
        ("combo_ko.wav", "combo.ko"),
        ("lid-creak_01.caf", "lid.creak"),
        ("alarm-siren2.caf", "alarm.siren2"),
        ("alarm_armed (3).wav", "alarm.armed"),
        ("power.connect.aif", "power.connect"),
        ("slap.wav", "slap"),
        ("slap_03 (2).wav", "slap"),
        ("lid.wav", "lid"),
        ("usb 2.wav", "usb"),
        ("creak.wav", "lid.creak"),
        ("siren.wav", "alarm.siren1"),
        ("combo-tier.wav", "slap"),                 // "combo.tier" is not a whole-segment prefix
        ("power-ranger.wav", "slap"),
        ("slap-me-harder.wav", "slap"),
        ("好痛_01.wav", "slap"),
        ("03.wav", "slap"),
        ("(3).wav", "slap"),
        ("slap3.wav", "slap"),
        ("a.WAV", "slap"),
        ("dir/sub/slap-tap_2.wav", "slap.tap"),
    ] as [(String, String)])
    func groupKeys(name: String, key: String) {
        #expect(PackImportPlanner.groupKey(forFileName: name) == key)
    }

    @Test("non-audio names have no group", arguments: ["notes.txt", "README", "movie.mp4", "CREDITS.md", "x.caf.zip", ""])
    func nonAudio(name: String) {
        #expect(PackImportPlanner.groupKey(forFileName: name) == nil)
    }

    @Test("stem normalisation")
    func normalize() {
        #expect(PackImportPlanner.normalizedStem("Slap  Tap__(2)") == "slap.tap")
        #expect(PackImportPlanner.normalizedStem("--slap--") == "slap")
        #expect(PackImportPlanner.normalizedStem("slap_03 (2)") == "slap")
        #expect(PackImportPlanner.normalizedStem("combo-tier1_01") == "combo.tier1")
        #expect(PackImportPlanner.normalizedStem("x (a)") == "x.(a)")
        #expect(PackImportPlanner.normalizedStem("_03") == "")
    }

    @Test("pack ids: custom-<slug>, unique, transliterated, bounded")
    func packIDs() {
        #expect(PackImportPlanner.makePackID(name: "My Sounds", existing: []) == "custom-my-sounds")
        #expect(PackImportPlanner.makePackID(name: "My Sounds", existing: ["custom-my-sounds"]) == "custom-my-sounds-2")
        #expect(PackImportPlanner.makePackID(name: "My Sounds", existing: ["custom-my-sounds", "custom-my-sounds-2"]) == "custom-my-sounds-3")
        #expect(PackImportPlanner.makePackID(name: "My Sounds", existing: ["CUSTOM-MY-SOUNDS"]) == "custom-my-sounds-2")
        #expect(PackImportPlanner.makePackID(name: "Café Olé!", existing: []) == "custom-cafe-ole")
        #expect(PackImportPlanner.makePackID(name: "我的音效", existing: []) == "custom-wo-de-yin-xiao")
        #expect(PackImportPlanner.makePackID(name: "", existing: []) == "custom-pack")
        #expect(PackImportPlanner.makePackID(name: "!!!", existing: []) == "custom-pack")
        #expect(PackImportPlanner.makePackID(name: "custom-foo", existing: []) == "custom-foo")
        #expect(PackImportPlanner.makePackID(name: "Custom", existing: []) == "custom-pack")
        #expect(PackImportPlanner.makePackID(name: "whiny", existing: ["whiny"]) == "custom-whiny")
        let long = PackImportPlanner.makePackID(name: String(repeating: "abc ", count: 40), existing: [])
        #expect(long.hasPrefix("custom-abc-abc") && !long.hasSuffix("-") && PackLibrary.isValidPackID(long))
        var taken: Set<String> = []
        for _ in 0..<120 { taken.insert(PackImportPlanner.makePackID(name: String(repeating: "z", count: 80), existing: taken)) }
        #expect(taken.count == 120 && taken.allSatisfy { PackLibrary.isValidPackID($0) })
    }

    /// A folder of fake clips in mixed naming styles.
    private func soundsFolder(_ fx: PacksFixture) throws -> URL {
        for f in ["slap-punch_03.wav", "slap-punch_1.wav", "slap-punch_10.wav", "Slap Tap (2).mp3", "usb_attach.m4a",
                  "open.wav", "charger-in.caf", "random.flac", "random_2.flac", "notes.txt", ".DS_Store",
                  "punch/ow_01.wav", "sub/x.wav", "a/b/deep.wav", "CREDITS.md"] {
            try fx.file("My Sounds/\(f)")
        }
        return fx.url("My Sounds")
    }

    @Test("a folder without manifest: groups by convention, natural order, folder hints, skips with reasons")
    func looseFolder() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let folder = try soundsFolder(fx)
        let plan = PackImportPlanner.plan(items: [folder], suggestedName: "", existingIDs: ["whiny"])
        #expect(plan.name == "My Sounds" && plan.packID == "custom-my-sounds")
        let byKey = Dictionary(grouping: plan.entries, by: \.groupKey).mapValues { $0.map(\.targetFileName) }
        #expect(byKey["slap.punch"] == ["ow_01.caf", "slap-punch_1.caf", "slap-punch_03.caf", "slap-punch_10.caf"])
        #expect(byKey["slap.tap"] == ["Slap Tap (2).caf"])
        #expect(byKey["usb.attach"] == ["usb_attach.caf"] && byKey["lid.open"] == ["open.caf"])
        #expect(byKey["power.connect"] == ["charger-in.caf"])
        #expect(byKey["slap"] == ["random.caf", "random_2.caf", "x.caf"])
        #expect(plan.entries.count == 11)

        let reasons = Dictionary(uniqueKeysWithValues: plan.skipped.map { ($0.source.lastPathComponent, $0.reason) })
        #expect(reasons["notes.txt"]?.hasPrefix("不是支援的音訊格式") == true)
        #expect(reasons["b"]?.contains("層數") == true)                  // a/b is deeper than 2 levels
        #expect(reasons[".DS_Store"] == nil && reasons["CREDITS.md"] == nil)
        // Folder listings report resolved paths (/var → /private/var), so compare resolved URLs.
        #expect(plan.copies.map(\.targetFileName) == ["CREDITS.md"])
        #expect(plan.copies.map { $0.source.resolvingSymlinksInPath() }
                == [folder.appendingPathComponent("CREDITS.md").resolvingSymlinksInPath()])

        let m = plan.manifest
        #expect(m.id == plan.packID && m.name == "My Sounds" && m.formatVersion == 2 && m.category == .custom)
        #expect(m.credits == "CREDITS.md" && m.playMode == nil)
        #expect(m.groups["slap.punch"]?.files == byKey["slap.punch"])
        #expect(m.groups["slap"]?.files == ["random.caf", "random_2.caf", "x.caf"])   // present: not synthesised
        #expect(PlayMode.inferred(for: m) == .tiered)
    }

    @Test("the planned manifest passes SoundPack validation once the targets exist")
    func manifestValidates() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let plan = PackImportPlanner.plan(items: [try soundsFolder(fx)], suggestedName: "測試", existingIDs: [])
        #expect(plan.name == "測試")
        let out = try fx.folder("out")
        for e in plan.entries { try fx.file("out/\(e.targetFileName)") }
        let pack = try SoundPack(directory: out, manifest: plan.manifest)
        #expect(pack.allURLs.count == plan.entries.count)
        #expect(Set(plan.entries.map(\.targetFileName)).count == plan.entries.count)
        #expect(plan.entries.allSatisfy { $0.targetFileName.hasSuffix(".caf") })
    }

    @Test("a slap group is synthesised from slap tiers (else combo hits) mildest → most intense")
    func synthesizedSlap() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let tiers = [try fx.file("t/punch_1.wav"), try fx.file("t/tap_1.wav"), try fx.file("t/tap_2.wav"), try fx.file("t/hit.wav")]
        let plan = PackImportPlanner.plan(items: tiers, suggestedName: "Tiers", existingIDs: [])
        #expect(plan.manifest.groups["slap"]?.files == ["tap_1.caf", "tap_2.caf", "hit.caf", "punch_1.caf"])
        #expect(!plan.entries.contains { $0.groupKey == "slap" })

        let hits = [try fx.file("c/combo-hit-heavy.wav"), try fx.file("c/combo-hit-light.wav"), try fx.file("c/combo-tier1.wav")]
        let combo = PackImportPlanner.plan(items: hits, suggestedName: "Combo", existingIDs: [])
        #expect(combo.manifest.groups["slap"]?.files == ["combo-hit-light.caf", "combo-hit-heavy.caf"])
        #expect(PlayMode.inferred(for: combo.manifest) == .combo)

        let events = PackImportPlanner.plan(items: [try fx.file("e/usb_attach.wav")], suggestedName: "E", existingIDs: [])
        #expect(events.manifest.groups["slap"] == nil && events.manifest.groups.count == 1)
    }

    @Test("withSlapGroup: keeps a non-empty slap group, replaces an empty one, de-duplicates")
    func withSlapGroup() {
        let tiers: [String: SoundGroup] = ["slap.punch": SoundGroup(files: ["p.caf"]), "slap.tap": SoundGroup(files: ["t.caf", "p.caf"])]
        #expect(PackImportPlanner.withSlapGroup(tiers)["slap"] == SoundGroup(files: ["t.caf", "p.caf"]))
        var empty = tiers
        empty["slap"] = SoundGroup(files: [], gain: 2)
        #expect(PackImportPlanner.withSlapGroup(empty)["slap"]?.files == ["t.caf", "p.caf"])
        var own = tiers
        own["slap"] = SoundGroup(files: ["own.caf"], gain: 0.5)
        #expect(PackImportPlanner.withSlapGroup(own) == own)
        let none: [String: SoundGroup] = ["lid.open": SoundGroup(files: ["o.caf"])]
        #expect(PackImportPlanner.withSlapGroup(none) == none)
    }

    @Test("manifest folders without a slap group get one, which also serves an explicit escalation mode")
    func manifestFolderSlapGroup() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let folder = try fx.pack("T", json: #"{"id": "t", "name": "T", "playMode": "escalation", "groups": {"slap.tap": {"files": ["1.wav"]}, "slap.punch": {"files": ["2.wav"]}}}"#,
                                 files: ["1.wav", "2.wav"])
        let plan = PackImportPlanner.plan(items: [folder], suggestedName: "", existingIDs: [])
        #expect(plan.manifest.groups["slap"]?.files == ["1.caf", "2.caf"] && plan.manifest.playMode == .escalation)
        #expect(plan.skipped.isEmpty)
    }

    @Test("loose files: target names stay unique (case-insensitive) and the fallback name is used")
    func looseFiles() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let items = [try fx.file("x/a.wav"), try fx.file("y/a.mp3"), try fx.file("z/A.flac"), try fx.file("x/manifest.wav"),
                     fx.url("x/missing.wav")]
        let plan = PackImportPlanner.plan(items: items, suggestedName: "  ", existingIDs: [])
        #expect(plan.name == "自訂音效" && plan.packID == "custom-zi-ding-yin-xiao")
        #expect(Set(plan.entries.map { $0.targetFileName.lowercased() }).count == 4)
        #expect(plan.entries.map(\.targetFileName).filter { $0.lowercased().hasPrefix("a") }.count == 3)
        #expect(plan.entries.contains { $0.targetFileName == "manifest.caf" })
        #expect(plan.skipped.map(\.reason) == ["找不到這個檔案或資料夾"])
    }

    @Test("limits: empty and > 50 MB files are skipped; at most 200 files, the rest in natural order are skipped")
    func limits() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        try fx.sparseFile("big/huge.wav", size: UInt64(PackImportPlanner.maxFileBytes) + 1)
        try fx.sparseFile("big/edge.wav", size: UInt64(PackImportPlanner.maxFileBytes))
        try fx.file("big/empty.wav", bytes: 0)
        let big = PackImportPlanner.plan(items: [fx.url("big")], suggestedName: "Big", existingIDs: [])
        #expect(big.entries.map(\.targetFileName) == ["edge.caf"])
        let reasons = Dictionary(uniqueKeysWithValues: big.skipped.map { ($0.source.lastPathComponent, $0.reason) })
        #expect(reasons["huge.wav"]?.contains("50 MB") == true && reasons["empty.wav"] == "檔案是空的")

        for i in 1...(PackImportPlanner.maxFiles + 3) { try fx.file("many/clip_\(i).wav") }
        let many = PackImportPlanner.plan(items: [fx.url("many")], suggestedName: "Many", existingIDs: [])
        #expect(many.entries.count == PackImportPlanner.maxFiles)
        #expect(many.entries.last?.targetFileName == "clip_200.caf")
        #expect(many.skipped.map(\.source.lastPathComponent) == ["clip_201.wav", "clip_202.wav", "clip_203.wav"])
        #expect(many.skipped.allSatisfy { $0.reason.contains("200") })
    }

    @Test("a folder with manifest.json keeps its v2 fields; files become .caf targets")
    func manifestFolder() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let folder = try fx.pack("Mine", json: """
        {"formatVersion": 2, "id": "mine", "name": "我的包", "description": "說明", "symbol": "🎵",
         "playMode": "escalation", "escalation": {"levels": 4}, "contentWarning": "很大聲", "credits": "CREDITS.md",
         "combo": {"chainWindow": 1.5},
         "groups": {"slap": {"files": ["a.wav", "b.mp3", "gone.wav"], "gain": 0.8, "rateJitter": 0.02},
                    "slap.punch": {"files": ["b.mp3"]},
                    "lid.creak": {"files": ["creak.wav"], "loop": true},
                    "usb.attach": {"files": ["../outside.wav", "notes.txt"]},
                    "slap.tap": {"files": []}}}
        """, files: ["a.wav", "b.mp3", "creak.wav", "notes.txt", "CREDITS.md"])
        try fx.file("outside.wav")
        let plan = PackImportPlanner.plan(items: [folder], suggestedName: "ignored", existingIDs: ["custom-mine"])
        #expect(plan.packID == "custom-mine-2" && plan.name == "我的包")
        #expect(plan.entries.map(\.targetFileName) == ["creak.caf", "a.caf", "b.caf"])     // group-key order, b once
        #expect(plan.entries.map(\.groupKey) == ["lid.creak", "slap", "slap"])

        let m = plan.manifest
        #expect(m.id == "custom-mine-2" && m.formatVersion == 2 && m.category == .custom)
        #expect(m.description == "說明" && m.symbol == "🎵" && m.contentWarning == "很大聲")
        #expect(m.playMode == .escalation && m.escalation?.levels == 4 && m.combo?.chainWindow == 1.5)
        #expect(m.groups["slap"] == SoundGroup(files: ["a.caf", "b.caf"], gain: 0.8, rateJitter: 0.02))
        #expect(m.groups["slap.punch"]?.files == ["b.caf"])
        #expect(m.groups["lid.creak"]?.files == ["creak.caf"] && m.groups["lid.creak"]?.loop == true)
        #expect(m.groups["usb.attach"] == nil && m.groups["slap.tap"] == nil)
        #expect(m.credits == "CREDITS.md" && plan.copies.map(\.targetFileName) == ["CREDITS.md"])

        let reasons = Dictionary(uniqueKeysWithValues: plan.skipped.map { ($0.source.lastPathComponent, $0.reason) })
        #expect(reasons["gone.wav"] == "manifest 列出的音檔不存在")
        #expect(reasons["outside.wav"] == "manifest 裡的路徑不在資料夾內")
        #expect(reasons["notes.txt"]?.hasPrefix("不是支援的音訊格式") == true)
        #expect(plan.skipped.count == 3)

        let out = try fx.folder("out")
        for e in plan.entries { try fx.file("out/\(e.targetFileName)") }
        #expect(throws: Never.self) { try SoundPack(directory: out, manifest: m) }
    }

    @Test("manifest folders: explicit category kept, unservable play mode dropped, bad JSON falls back")
    func manifestEdgeCases() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let combo = try fx.pack("C", json: #"{"id": "", "name": " ", "category": "combo", "playMode": "combo", "groups": {"combo.hit.light": {"files": ["gone.wav"]}, "slap": {"files": ["s.wav"]}}}"#,
                                files: ["s.wav"])
        let p = PackImportPlanner.plan(items: [combo], suggestedName: "", existingIDs: [])
        #expect(p.name == "C" && p.packID == "custom-c" && p.manifest.category == .combo)
        #expect(p.manifest.playMode == nil)
        #expect(p.skipped.contains { $0.reason.contains("combo") && $0.source.lastPathComponent == "manifest.json" })

        let broken = try fx.pack("Broken", json: "{ not json", files: ["slap-tap_1.wav", "random.wav"])
        let b = PackImportPlanner.plan(items: [broken], suggestedName: "", existingIDs: [])
        #expect(b.packID == "custom-broken" && b.manifest.category == .custom)
        #expect(Set(b.entries.map(\.groupKey)) == ["slap.tap", "slap"])
        #expect(b.skipped.contains { $0.source.lastPathComponent == "manifest.json" && $0.reason.contains("檔名分群") })

        let second = try fx.pack("Second", name: "Second", groups: ["slap": ["x.wav"]])
        let loose = try fx.file("loose.wav")
        let two = PackImportPlanner.plan(items: [combo, second, loose], suggestedName: "", existingIDs: [])
        #expect(two.packID == "custom-c")
        #expect(two.skipped.filter { $0.reason.contains("一次只能匯入一個") }.map(\.source.lastPathComponent) == ["Second", "loose.wav"])
    }
}
