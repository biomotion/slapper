import Foundation
import Testing
@testable import SlapCore

/// A throwaway pack folder under the temporary directory, removed by `cleanup()`.
struct TempPack {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("slapcore-pack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func touch(_ names: String...) throws {
        for n in names {
            let url = dir.appendingPathComponent(n)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("RIFF".utf8).write(to: url)
        }
    }

    func manifest(_ json: String) throws {
        try Data(json.utf8).write(to: dir.appendingPathComponent("manifest.json"))
    }

    func manifest(_ m: SoundPackManifest) throws {
        try JSONEncoder().encode(m).write(to: dir.appendingPathComponent("manifest.json"))
    }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

private func loadError(_ dir: URL) -> SoundPackError? {
    do { _ = try SoundPack(directory: dir); return nil } catch { return error as? SoundPackError }
}

@Suite("SoundPack")
struct SoundPackTests {
    @Test("a valid pack loads; lookups fall back along the prefix chain")
    func validAndFallback() throws {
        let p = try TempPack(); defer { p.cleanup() }
        try p.touch("ow1.caf", "ow2.caf", "punch.wav", "sub/creak.m4a", "abc.wav")
        try p.manifest("""
        {"id": "default", "name": "預設",
         "groups": {
           "slap": {"files": ["ow1.caf", "ow2.caf"], "gain": 0.9},
           "slap.punch": {"files": ["punch.wav"], "rateJitter": 0.05},
           "slap.tap": {"files": []},
           "lid.close": {"files": ["sub/creak.m4a", "ow1.caf"]},
           "a.b": {"files": ["abc.wav"]}
         }}
        """)
        let pack = try SoundPack(directory: p.dir)
        #expect(pack.manifest.id == "default")
        #expect(pack.manifest.name == "預設")
        #expect(pack.urls(for: "slap.punch").map(\.lastPathComponent) == ["punch.wav"])
        #expect(pack.urls(for: EventKey.slap(.slap)).map(\.lastPathComponent) == ["ow1.caf", "ow2.caf"])
        #expect(pack.urls(for: "slap.tap").map(\.lastPathComponent) == ["ow1.caf", "ow2.caf"])   // empty → fallback
        #expect(pack.urls(for: "slap").count == 2)
        #expect(pack.urls(for: "a.b.c").map(\.lastPathComponent) == ["abc.wav"])                // "a.b.c" → "a.b"
        #expect(pack.urls(for: "a.x.y").isEmpty)                                                 // "a" missing too
        #expect(pack.urls(for: EventKey.usbAttach).isEmpty)
        #expect(pack.urls(for: EventKey.lidClose).first == p.dir.appendingPathComponent("sub/creak.m4a"))
        #expect(pack.resolve("slap.tap.extra")?.key == "slap")
        #expect(pack.resolve("slap.punch")?.group.rateJitter == 0.05)
    }

    @Test("allURLs lists every referenced file once")
    func allURLs() throws {
        let p = try TempPack(); defer { p.cleanup() }
        try p.touch("a.caf", "b.caf", "c.caf")
        try p.manifest(SoundPackManifest(id: "x", name: "X", groups: [
            "slap": SoundGroup(files: ["a.caf", "b.caf"]),
            "slap.punch": SoundGroup(files: ["b.caf", "c.caf", "c.caf"]),
            "usb.attach": SoundGroup(files: ["a.caf"]),
        ]))
        let names = try SoundPack(directory: p.dir).allURLs.map(\.lastPathComponent)
        #expect(names.count == 3)
        #expect(Set(names) == ["a.caf", "b.caf", "c.caf"])
    }

    @Test("fallback chain")
    func chain() {
        #expect(SoundPack.fallbackChain("a.b.c") == ["a.b.c", "a.b", "a"])
        #expect(SoundPack.fallbackChain("slap") == ["slap"])
        #expect(SoundPack.fallbackChain("") == [""])
    }

    @Test("missing manifest")
    func missingManifest() throws {
        let p = try TempPack(); defer { p.cleanup() }
        #expect(loadError(p.dir) == .manifestMissing(p.dir.appendingPathComponent("manifest.json")))
        #expect(loadError(p.dir.appendingPathComponent("nope")) != nil)
    }

    @Test("invalid manifests are reported with a readable reason")
    func invalid() throws {
        let p = try TempPack(); defer { p.cleanup() }
        try p.touch("a.caf")
        func reason(_ json: String) throws -> String? {
            try p.manifest(json)
            if case .manifestInvalid(let why) = loadError(p.dir) { return why }
            return nil
        }
        #expect(try reason("{ not json") == "not valid JSON")
        #expect(try reason(#"{"id": "x", "name": "X"}"#) == #"missing key "groups""#)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {"files": "a.caf"}}}"#)?.contains("groups.slap.files") == true)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {}}}"#) == #"missing key "groups.slap.files""#)
        #expect(try reason(#"{"id": " ", "name": "X", "groups": {"slap": {"files": ["a.caf"]}}}"#)?.contains("id") == true)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["a.caf"], "gain": -1}}}"#)?.contains("gain") == true)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["a.caf"], "rateJitter": 0.9}}}"#)?.contains("rateJitter") == true)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["../a.caf"]}}}"#)?.contains("inside the pack") == true)
        #expect(try reason(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["/etc/hosts"]}}}"#)?.contains("inside the pack") == true)
    }

    @Test("every listed file must exist; at least one non-empty group")
    func filesAndEmpty() throws {
        let p = try TempPack(); defer { p.cleanup() }
        try p.touch("a.caf")
        try FileManager.default.createDirectory(at: p.dir.appendingPathComponent("folder.caf"), withIntermediateDirectories: true)
        try p.manifest(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["a.caf", "missing.caf"]}}}"#)
        #expect(loadError(p.dir) == .fileMissing("missing.caf"))
        try p.manifest(#"{"id": "x", "name": "X", "groups": {"slap": {"files": ["folder.caf"]}}}"#)
        #expect(loadError(p.dir) == .fileMissing("folder.caf"))
        try p.manifest(#"{"id": "x", "name": "X", "groups": {"slap": {"files": []}, "lid.open": {"files": []}}}"#)
        #expect(loadError(p.dir) == .empty)
        try p.manifest(#"{"id": "x", "name": "X", "groups": {}}"#)
        #expect(loadError(p.dir) == .empty)
    }

    @Test("errors have Traditional Chinese descriptions")
    func descriptions() {
        #expect(SoundPackError.fileMissing("a.caf").localizedDescription == "找不到音檔：a.caf")
        #expect(SoundPackError.empty.localizedDescription.hasPrefix("音效包"))
    }
}

/// Mutating calls cannot appear inside #expect/#require (the macro captures values immutably).
private func pick(_ s: inout SoundSelector, _ key: String, _ intensity: Double = 1, _ master: Double = 1) -> SoundRequest? {
    s.request(for: key, intensity: intensity, masterVolume: master)
}

@Suite("SoundSelector")
struct SoundSelectorTests {
    private func pack(_ groups: [String: SoundGroup], files: [String]) throws -> (SoundPack, TempPack) {
        let p = try TempPack()
        for f in files { try p.touch(f) }
        try p.manifest(SoundPackManifest(id: "t", name: "T", groups: groups))
        return (try SoundPack(directory: p.dir), p)
    }

    @Test("no immediate repeats, and every bag plays each file once")
    func shuffleBag() throws {
        let files = ["1.caf", "2.caf", "3.caf", "4.caf"]
        let (pk, tmp) = try pack(["slap": SoundGroup(files: files)], files: files); defer { tmp.cleanup() }
        for seed in UInt64(0)..<20 {
            var sel = SoundSelector(pack: pk, seed: seed)
            var picks: [String] = []
            for _ in 0..<400 { picks.append(try #require(pick(&sel, "slap", 0.5, 1)).url.lastPathComponent) }
            for i in 1..<picks.count { #expect(picks[i] != picks[i - 1]) }
            for b in stride(from: 0, to: picks.count, by: files.count) {
                #expect(Set(picks[b..<b + files.count]) == Set(files))
            }
        }
    }

    @Test("two files alternate; one file always repeats")
    func smallGroups() throws {
        let (pk, tmp) = try pack(["slap": SoundGroup(files: ["a.caf", "b.caf"]), "lid.open": SoundGroup(files: ["c.caf"])],
                                 files: ["a.caf", "b.caf", "c.caf"]); defer { tmp.cleanup() }
        var sel = SoundSelector(pack: pk, seed: 7)
        var last = ""
        for _ in 0..<50 {
            let u = try #require(pick(&sel, "slap.slap", 1, 1)).url.lastPathComponent
            #expect(u != last)
            last = u
        }
        for _ in 0..<5 { #expect(pick(&sel, "lid.open", 1, 1)?.url.lastPathComponent == "c.caf") }
    }

    @Test("same seed → same sequence; different seed → different sequence")
    func determinism() throws {
        let files = (1...6).map { "\($0).caf" }
        let (pk, tmp) = try pack(["slap": SoundGroup(files: files, rateJitter: 0.1)], files: files); defer { tmp.cleanup() }
        func run(_ seed: UInt64) -> [SoundRequest] {
            var s = SoundSelector(pack: pk, seed: seed)
            return (0..<30).compactMap { _ in s.request(for: "slap", intensity: 0.4, masterVolume: 0.8) }
        }
        #expect(run(42) == run(42))
        #expect(run(42) != run(43))
    }

    @Test("volume = Loudness × gain × master, clamped; rate jitter bounds")
    func volumeAndRate() throws {
        let (pk, tmp) = try pack([
            "slap": SoundGroup(files: ["a.caf"], gain: 0.5),
            "slap.punch": SoundGroup(files: ["b.caf"], gain: 3, rateJitter: 0.05),
            "usb.attach": SoundGroup(files: ["c.caf"]),
        ], files: ["a.caf", "b.caf", "c.caf"]); defer { tmp.cleanup() }
        var sel = SoundSelector(pack: pk, seed: 1)
        let r = try #require(pick(&sel, "slap.tap", 0.3, 0.8))
        #expect(abs(Double(r.volume) - Loudness.volume(intensity: 0.3) * 0.5 * 0.8) < 1e-6)
        #expect(r.rate == 1)
        let u = try #require(pick(&sel, "usb.attach", 1, 0.6))
        #expect(abs(u.volume - 0.6) < 1e-6)
        for _ in 0..<200 {
            let p = try #require(pick(&sel, "slap.punch", 1, 1))
            #expect(p.volume == 1)                                           // 1 × 3 × 1 clamped
            #expect(p.rate >= 0.95 && p.rate <= 1.05)
        }
        #expect(pick(&sel, "slap.punch", 0, 0)?.volume == 0)
        #expect(pick(&sel, "slap", 1, .nan)?.volume == 0)
        #expect(pick(&sel, "slap", 1, -1)?.volume == 0)
    }

    @Test("nil when the key has no files")
    func missingKey() throws {
        let (pk, tmp) = try pack(["slap": SoundGroup(files: ["a.caf"]), "lid.open": SoundGroup(files: [])],
                                 files: ["a.caf"]); defer { tmp.cleanup() }
        var sel = SoundSelector(pack: pk)
        #expect(pick(&sel, EventKey.usbAttach, 1, 1) == nil)
        #expect(pick(&sel, EventKey.lidOpen, 1, 1) == nil)
        #expect(pick(&sel, EventKey.slap(.punch), 1, 1) != nil)
    }

    @Test("SplitMix64 reference values")
    func splitmix() {
        var r = SplitMix64(seed: 1234567)
        #expect(r.next() == 6457827717110365317)
        #expect(r.next() == 3203168211198807973)
    }
}
