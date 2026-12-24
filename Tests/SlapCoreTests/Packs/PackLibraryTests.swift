// PackLibraryTests.swift — roots, ids, scanning, precedence, categories, ordering and slap-pack resolution.
import Foundation
import Testing
@testable import SlapCore

@Suite("PackLibrary")
struct PackLibraryTests {
    @Test("default roots: development (if set) → built-in → user")
    func defaultRoots() {
        let support = URL(fileURLWithPath: "/Users/u/Library/Application Support", isDirectory: true)
        let res = URL(fileURLWithPath: "/Applications/Slapper.app/Contents/Resources", isDirectory: true)
        let all = PackLibrary.defaultRoots(environment: ["SLAPPER_PACKS_DIR": "~/dev/packs"], bundleResourceURL: res,
                                           applicationSupport: support)
        #expect(all.map(\.source) == [.development, .builtIn, .user])
        #expect(all[0].url.path == (NSString(string: "~/dev/packs").expandingTildeInPath))
        #expect(all[1].url.path == "/Applications/Slapper.app/Contents/Resources/Packs")
        #expect(all[2].url.path == "/Users/u/Library/Application Support/Slapper/Packs")
        #expect(PackLibrary.userPacksDirectory(applicationSupport: support) == all[2].url)

        let plain = PackLibrary.defaultRoots(environment: ["SLAPPER_PACKS_DIR": "  "], bundleResourceURL: res, applicationSupport: support)
        #expect(plain.map(\.source) == [.builtIn, .user])
        let noBundle = PackLibrary.defaultRoots(environment: [:], bundleResourceURL: nil, applicationSupport: support)
        #expect(noBundle.map(\.source) == [.user])
    }

    @Test("pack ids are single folder names of ≤ 64 characters")
    func validIDs() {
        for ok in ["whiny", "custom-my-sounds-2", "我的包", "a", String(repeating: "x", count: 64), "a.b", "a b"] {
            #expect(PackLibrary.isValidPackID(ok), "\(ok)")
        }
        for bad in ["", "a/b", "/abs", "a:b", ".hidden", "..", String(repeating: "x", count: 65)] {
            #expect(!PackLibrary.isValidPackID(bad), "\(bad)")
        }
    }

    @Test("category inference")
    func categories() {
        #expect(PackLibrary.inferredCategory(keys: ["combo.hit.light", "slap"], source: .builtIn) == .combo)
        #expect(PackLibrary.inferredCategory(keys: ["alarm.siren1"], source: .builtIn) == .alarm)
        #expect(PackLibrary.inferredCategory(keys: ["usb.attach", "power.connect"], source: .builtIn) == .event)
        #expect(PackLibrary.inferredCategory(keys: ["lid.creak"], source: .user) == .event)
        #expect(PackLibrary.inferredCategory(keys: ["slap", "slap.tap"], source: .user) == .custom)
        #expect(PackLibrary.inferredCategory(keys: ["slap.punch"], source: .builtIn) == .voice)
        #expect(PackLibrary.inferredCategory(keys: ["slap"], source: .development) == .voice)
    }

    /// dev: whiny (override), broken; builtIn: whiny, goat, usb, combo, alarm, bad JSON, missing file, bad v2,
    /// an .importing folder, a hidden folder, a stray file; user: custom-a, goat (clash), usb-only.
    private func makeRoots(_ fx: PacksFixture) throws -> [PackRoot] {
        try fx.pack("dev/whiny", name: "Dev 哭哭", groups: ["slap": ["d1.caf"]])
        try fx.pack("dev/broken", json: "{ nope", files: [])
        try fx.pack("builtin/whiny", name: "哭哭哀怨", groups: ["slap": ["w1.caf", "w2.caf"], "slap.tap": ["w1.caf"]])
        try fx.pack("builtin/goat", name: "山羊", groups: ["slap": ["g1.caf"], "slap.slap": ["g2.caf"]]) {
            $0.description = "咩"; $0.symbol = "🐐"; $0.contentWarning = "很吵"; $0.category = .effect; $0.formatVersion = 2
        }
        try fx.pack("builtin/usb", name: "USB 插拔", groups: ["usb.attach": ["u1.caf"], "power.connect": ["p1.caf"], "usb.detach": []])
        try fx.pack("builtin/combo", name: "連段", groups: ["combo.hit.light": ["h1.caf"], "combo.tier1": ["t1.caf"]])
        try fx.pack("builtin/alarm", name: "警報", groups: ["alarm.siren1": ["s1.caf"]])
        try fx.pack("builtin/badjson", json: #"{"id": "x", "name": "X"}"#, files: [])
        try fx.pack("builtin/missingfile", json: #"{"id": "m", "name": "M", "groups": {"slap": {"files": ["gone.caf"]}}}"#, files: [])
        try fx.pack("builtin/badv2", json: #"{"id": "b", "name": "B", "playMode": "escalation", "groups": {"slap.tap": {"files": ["a.caf"]}}}"#,
                    files: ["a.caf"])
        try fx.pack("builtin/half.importing", name: "Half", groups: ["slap": ["h.caf"]])
        try fx.pack("builtin/.hidden", name: "Hidden", groups: ["slap": ["h.caf"]])
        try fx.file("builtin/stray.caf")
        try fx.folder("builtin/empty-folder")
        try fx.pack("user/custom-a", name: "我的聲音", groups: ["slap": ["a.caf", "b.caf"]])
        try fx.pack("user/goat", name: "冒牌山羊", groups: ["slap": ["x.caf"]])
        try fx.pack("user/custom-usb", name: "USB 自訂", groups: ["usb.attach": ["a.caf"]])
        return [PackRoot(url: fx.url("dev"), source: .development),
                PackRoot(url: fx.url("builtin"), source: .builtIn),
                PackRoot(url: fx.url("user"), source: .user)]
    }

    @Test("scan: precedence development > built-in > user, issues for broken folders, junk ignored")
    func scan() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let lib = PackLibrary(roots: try makeRoots(fx))
        let ids = Set(lib.summaries.map(\.id))
        #expect(ids == ["whiny", "goat", "usb", "combo", "alarm", "custom-a", "custom-usb"])
        #expect(lib.summary(id: "whiny")?.source == .development && lib.summary(id: "whiny")?.name == "Dev 哭哭")
        #expect(lib.summary(id: "goat")?.source == .builtIn && lib.summary(id: "goat")?.name == "山羊")
        #expect(lib.summary(id: "custom-a")?.source == .user)
        #expect(lib.summary(id: "half.importing") == nil && lib.summary(id: ".hidden") == nil)

        let issueDirs = Set(lib.issues.map(\.directory.lastPathComponent))
        #expect(issueDirs == ["broken", "badjson", "missingfile", "badv2", "empty-folder"])
        #expect(lib.issues.first { $0.directory.lastPathComponent == "missingfile" }?.message == "找不到音檔：gone.caf")
        #expect(lib.issues.first { $0.directory.lastPathComponent == "badv2" }?.message.contains("slap") == true)
        #expect(lib.issues.first { $0.directory.lastPathComponent == "empty-folder" }?.message.hasPrefix("找不到 manifest.json") == true)
    }

    @Test("precedence does not depend on root order; an invalid override falls back to the next root")
    func precedenceOrder() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        try fx.pack("u/same", name: "User", groups: ["slap": ["a.caf"]])
        try fx.pack("b/same", name: "Built", groups: ["slap": ["a.caf"]])
        try fx.pack("d/same", name: "Dev", groups: ["slap": ["a.caf"]])
        let roots = [PackRoot(url: fx.url("u"), source: .user), PackRoot(url: fx.url("b"), source: .builtIn),
                     PackRoot(url: fx.url("d"), source: .development)]
        #expect(PackLibrary(roots: roots).summary(id: "same")?.name == "Dev")
        try fx.pack("d/same", json: "{ broken", files: [])
        let lib = PackLibrary(roots: roots)
        #expect(lib.summary(id: "same")?.name == "Built")
        #expect(lib.issues.count == 1)
    }

    @Test("summaries: fields, categories, built-ins first then by name")
    func summaries() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        var lib = PackLibrary(roots: try makeRoots(fx))
        let issues = lib.rescan()
        #expect(issues == lib.issues)
        let s = lib.summaries
        // Shipped (development + built-in) first, then user; each part by name (locale-independent:
        // "Dev 哭哭" < "USB 插拔" < "山羊" < "警報" < "連段"; "USB 自訂" < "我的聲音").
        #expect(s.map(\.id) == ["whiny", "usb", "goat", "alarm", "combo", "custom-usb", "custom-a"])

        let goat = try #require(lib.summary(id: "goat"))
        #expect(goat.description == "咩" && goat.symbol == "🐐" && goat.contentWarning == "很吵")
        #expect(goat.category == .effect && goat.formatVersion == 2 && goat.playMode == .tiered)
        #expect(goat.keys == ["slap", "slap.slap"] && goat.fileCount == 2 && goat.hasSlapSounds && !goat.isDeletable)
        #expect(goat.directory.lastPathComponent == "goat" && goat.totalSeconds == nil)

        let usb = try #require(lib.summary(id: "usb"))
        #expect(usb.keys == ["power.connect", "usb.attach"] && usb.category == .event && !usb.hasSlapSounds)
        #expect(usb.playMode == .random && usb.formatVersion == 1)
        #expect(lib.summary(id: "combo")?.category == .combo && lib.summary(id: "combo")?.playMode == .combo)
        #expect(lib.summary(id: "combo")?.hasSlapSounds == true)
        #expect(lib.summary(id: "alarm")?.category == .alarm)
        #expect(lib.summary(id: "whiny")?.category == .voice)
        #expect(lib.summary(id: "custom-a")?.category == .custom && lib.summary(id: "custom-a")?.isDeletable == true)
        #expect(lib.summary(id: "custom-usb")?.category == .event)
        #expect(lib.summary(id: "custom-a")?.fileCount == 2)
    }

    @Test("names sort case-insensitively and numerically")
    func nameOrder() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        for (id, name) in [("p10", "Pack 10"), ("p2", "pack 2"), ("b", "B"), ("a", "a"), ("c", "C")] {
            try fx.pack("r/\(id)", name: name, groups: ["slap": ["x.caf"]])
        }
        let lib = PackLibrary(roots: [PackRoot(url: fx.url("r"), source: .builtIn)])
        #expect(lib.summaries.map(\.id) == ["a", "b", "c", "p2", "p10"])
    }

    @Test("pack(id:) loads and validates; unknown or vanished ids throw")
    func loadPack() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let lib = PackLibrary(roots: try makeRoots(fx))
        let whiny = try lib.pack(id: "whiny")
        #expect(whiny.manifest.name == "Dev 哭哭" && whiny.directory.path.hasSuffix("dev/whiny"))
        #expect(throws: PackLibraryError.unknownPack("nope")) { try lib.pack(id: "nope") }
        #expect(PackLibraryError.unknownPack("nope").localizedDescription == "找不到音效包：nope")
        try FileManager.default.removeItem(at: fx.url("builtin/alarm"))
        #expect(throws: SoundPackError.self) { try lib.pack(id: "alarm") }
    }

    @Test("rescan picks up added and removed packs; missing roots")
    func rescan() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let roots = [PackRoot(url: fx.url("b"), source: .builtIn), PackRoot(url: fx.url("u-not-yet"), source: .user)]
        try fx.pack("b/one", name: "One", groups: ["slap": ["a.caf"]])
        var lib = PackLibrary(roots: roots)
        #expect(lib.summaries.map(\.id) == ["one"] && lib.issues.isEmpty)   // missing user root is normal
        try fx.pack("u-not-yet/custom-new", name: "New", groups: ["slap": ["a.caf"]])
        try FileManager.default.removeItem(at: fx.url("b/one"))
        #expect(lib.rescan().isEmpty)
        #expect(lib.summaries.map(\.id) == ["custom-new"] && lib.roots == roots)

        let dev = PackLibrary(roots: [PackRoot(url: fx.url("no-such-dev"), source: .development)])
        #expect(dev.summaries.isEmpty && dev.issues.count == 1)
    }

    @Test("resolveSlapPackID: preferred, then the default slap pack, then the first slap-capable pack")
    func resolveSlapPack() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let lib = PackLibrary(roots: try makeRoots(fx))
        #expect(lib.resolveSlapPackID("goat") == "goat")
        #expect(lib.resolveSlapPackID("combo") == "combo")
        #expect(lib.resolveSlapPackID("default") == "whiny")           // the removed M1 TTS pack
        #expect(lib.resolveSlapPackID("usb") == "whiny")               // exists, but has no slap sounds
        #expect(lib.resolveSlapPackID("") == "whiny")

        let fx2 = try PacksFixture(); defer { fx2.cleanup() }
        try fx2.pack("r/usb", name: "A USB", groups: ["usb.attach": ["a.caf"]])
        try fx2.pack("r/zz", name: "Zed", groups: ["slap": ["a.caf"]])
        try fx2.pack("r/mm", name: "Mid", groups: ["slap.punch": ["a.caf"]])
        let noDefault = PackLibrary(roots: [PackRoot(url: fx2.url("r"), source: .builtIn)])
        #expect(noDefault.resolveSlapPackID("whiny") == "mm")          // first in picker order with slap sounds

        let fx3 = try PacksFixture(); defer { fx3.cleanup() }
        try fx3.pack("r/usb", name: "USB", groups: ["usb.attach": ["a.caf"]])
        #expect(PackLibrary(roots: [PackRoot(url: fx3.url("r"), source: .builtIn)]).resolveSlapPackID("usb") == nil)
        #expect(PackLibrary(roots: []).resolveSlapPackID("whiny") == nil)
    }

    @Test("folder name is the id even when manifest.id differs; folder names must be valid ids")
    func folderIDs() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        try fx.pack("r/folder-name", id: "manifest-id", name: "N", groups: ["slap": ["a.caf"]])
        let long = String(repeating: "x", count: 65)
        try fx.pack("r/\(long)", name: "Long", groups: ["slap": ["a.caf"]])
        let lib = PackLibrary(roots: [PackRoot(url: fx.url("r"), source: .builtIn)])
        #expect(lib.summaries.map(\.id) == ["folder-name"])
        #expect(try lib.pack(id: "folder-name").manifest.id == "manifest-id")
        #expect(lib.issues.map(\.directory.lastPathComponent) == [long])
    }

    @Test("symlinked pack folders are followed")
    func symlinks() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let target = try fx.pack("elsewhere/real", name: "Real", groups: ["slap": ["a.caf"]])
        try fx.folder("r")
        try FileManager.default.createSymbolicLink(at: fx.url("r/linked"), withDestinationURL: target)
        let lib = PackLibrary(roots: [PackRoot(url: fx.url("r"), source: .development)])
        #expect(lib.summaries.map(\.id) == ["linked"])
    }
}
