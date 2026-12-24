// PackImporterTests.swift — custom-sound import end to end on synthetic sines (files only: nothing is played,
// no audio device is opened): output format, loudness, trimming, truncation, loops, atomicity, removal.
import AVFAudio
import Foundation
import SlapCore
import Testing
@testable import SlapAudio

private let sr44 = 44_100.0
private let sr48 = 48_000.0

/// Reads a whole file in its processing format.
private func readAll(_ url: URL) throws -> AVAudioPCMBuffer { try AudioDecoder.read(url, maxSeconds: 600) }

@Suite("PackImporter")
struct PackImporterTests {
    let dir: ImportScratch
    init() throws { dir = try ImportScratch() }

    private var root: URL { dir.path("Slapper/Packs") }

    private func importFiles(_ urls: [URL], name: String = "測試包", options: ImportOptions = ImportOptions()) throws -> ImportResult {
        let plan = PackImportPlanner.plan(items: urls, suggestedName: name, existingIDs: [])
        return try PackImporter.perform(plan, intoUserPacks: root, options: options)
    }

    @Test("quiet sine with silence: trimmed, normalised to −16 dBFS RMS, 48 kHz 16-bit CAF, loadable pack")
    func normaliseAndFormat() throws {
        let tone = ImportSignal.silence(sr44, seconds: 0.5) + ImportSignal.sine(sr44, seconds: 1.0, amp: 0.05)
            + ImportSignal.silence(sr44, seconds: 0.5)
        let src = try dir.write("in/slap-punch_01.wav", sampleRate: sr44, channels: [tone])
        let result = try importFiles([src])
        #expect(result.packID == "custom-ce-shi-bao" && result.written == ["slap-punch_01.caf"] && result.failed.isEmpty)
        #expect(result.directory == root.appendingPathComponent("custom-ce-shi-bao", isDirectory: true))
        #expect(dir.listing(root) == ["custom-ce-shi-bao"])                    // no .importing left behind

        let out = result.directory.appendingPathComponent("slap-punch_01.caf")
        let header = try FileHandle(forReadingFrom: out).readData(ofLength: 4)
        #expect(String(decoding: header, as: UTF8.self) == "caff")
        let file = try AVAudioFile(forReading: out)
        let asbd = file.fileFormat.streamDescription.pointee
        #expect(file.fileFormat.sampleRate == sr48 && file.fileFormat.channelCount == 1)
        #expect(asbd.mFormatID == kAudioFormatLinearPCM && asbd.mBitsPerChannel == 16)
        #expect(asbd.mFormatFlags & kAudioFormatFlagIsFloat == 0)

        let stats = try AudioAnalysis.analyze(out)
        #expect(abs(stats.rmsdBFS - -16) <= 1, "rms \(stats.rmsdBFS)")
        #expect(stats.peakdBFS <= -1 + 0.01, "peak \(stats.peakdBFS)")
        #expect(stats.sampleRate == sr48 && stats.channels == 1)
        // 1 s of tone + 5 ms pre-roll + 10 ms post-roll; the 0.5 s silences are gone.
        #expect(abs(stats.duration - 1.015) < 0.01, "duration \(stats.duration)")
        let pcm = try readAll(out)
        let d = pcm.floatChannelData![0]
        #expect(d[0] == 0 && d[Int(pcm.frameLength) - 1] == 0)                  // fades start and end at zero

        let pack = try SoundPack(directory: result.directory)
        #expect(pack.manifest.formatVersion == 2 && pack.manifest.category == .custom && pack.manifest.name == "測試包")
        #expect(pack.keys == ["slap", "slap.punch"])                            // slap synthesised from the tier
        let lib = PackLibrary(roots: [PackRoot(url: root, source: .user)])
        #expect(lib.issues.isEmpty && lib.summary(id: result.packID)?.category == .custom)
        #expect(lib.summary(id: result.packID)?.isDeletable == true)
    }

    @Test("loud stereo input is scaled down to the target and stays stereo")
    func loudStereo() throws {
        let l = ImportSignal.sine(sr48, seconds: 0.8, freq: 300, amp: 0.9)
        let r = ImportSignal.sine(sr48, seconds: 0.8, freq: 500, amp: 0.9)
        let src = try dir.write("in/loud.wav", sampleRate: sr48, channels: [l, r])
        let result = try importFiles([src])
        let stats = try AudioAnalysis.analyze(result.directory.appendingPathComponent("loud.caf"))
        #expect(stats.channels == 2 && stats.sampleRate == sr48)
        #expect(abs(stats.rmsdBFS - -16) <= 1, "rms \(stats.rmsdBFS)")
        #expect(stats.peakdBFS < -1)
    }

    @Test("a spiky clip is limited by the −1 dBFS peak ceiling (scale only, no clipping)")
    func peakCeiling() throws {
        var x = ImportSignal.sine(sr48, seconds: 1.0, amp: 0.02)
        x[24_000] = 0.5                                                         // one sharp click
        let src = try dir.write("in/click.wav", sampleRate: sr48, channels: [x])
        let result = try importFiles([src])
        let stats = try AudioAnalysis.analyze(result.directory.appendingPathComponent("click.caf"))
        #expect(stats.peakdBFS <= -1 + 0.01 && stats.peakdBFS >= -1.2, "peak \(stats.peakdBFS)")
        #expect(stats.rmsdBFS < -17, "rms \(stats.rmsdBFS) — the ceiling must win over the RMS target")
        // Pure scaling: the click/tone ratio is unchanged.
        let pcm = try readAll(result.directory.appendingPathComponent("click.caf"))
        let peakTone = (1_000..<20_000).map { abs(pcm.floatChannelData![0][$0]) }.max()!
        #expect(abs(Double(peakTone) / Double(stats.peak) - 0.04) < 0.002)
    }

    @Test("clips longer than maxClipSeconds are cut with a fade-out")
    func truncation() throws {
        var options = ImportOptions()
        options.maxClipSeconds = 1.0
        let src = try dir.write("in/long.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 2.5, amp: 0.3)])
        let result = try importFiles([src], options: options)
        let pcm = try readAll(result.directory.appendingPathComponent("long.caf"))
        #expect(pcm.frameLength == 48_000)
        let d = pcm.floatChannelData![0]
        #expect((47_990..<48_000).allSatisfy { abs(d[$0]) < 0.01 })
        #expect((40_000..<45_000).map { abs(d[$0]) }.max()! > 0.1)              // before the 50 ms fade
    }

    @Test("loops keep their length and leading silence (no trim, no fade) but are normalised")
    func loops() throws {
        let x = ImportSignal.silence(sr48, seconds: 0.3) + ImportSignal.sine(sr48, seconds: 1.0, amp: 0.05)
        let src = try dir.write("in/lid-creak_01.wav", sampleRate: sr48, channels: [x])
        let result = try importFiles([src])
        let out = result.directory.appendingPathComponent("lid-creak_01.caf")
        let pcm = try readAll(out)
        #expect(pcm.frameLength == AVAudioFrameCount(x.count))
        #expect((0..<14_000).allSatisfy { pcm.floatChannelData![0][$0] == 0 })
        let stats = try AudioAnalysis.analyze(out)
        #expect(abs(stats.rmsdBFS - -16) <= 1, "rms \(stats.rmsdBFS)")       // gate ignores the silence
        let pack = try SoundPack(directory: result.directory)
        #expect(pack.isLoop("lid.creak") && pack.keys == ["lid.creak"])
    }

    @Test("options off: no trim, no normalisation; mono 44.1 kHz AAC resampled to 48 kHz")
    func optionsOffAndAAC() throws {
        var options = ImportOptions()
        options.trimSilence = false
        options.normalizeLoudness = false
        let x = ImportSignal.silence(sr44, seconds: 0.2) + ImportSignal.sine(sr44, seconds: 0.5, amp: 0.25)
        let wav = try dir.write("in/plain.wav", sampleRate: sr44, channels: [x])
        let aac = try dir.write("in/aac.m4a", sampleRate: sr44, channels: [ImportSignal.sine(sr44, seconds: 0.5, amp: 0.25)])
        let result = try importFiles([wav, aac], options: options)
        #expect(Set(result.written) == ["plain.caf", "aac.caf"])
        let plain = try AudioAnalysis.analyze(result.directory.appendingPathComponent("plain.caf"))
        #expect(abs(plain.duration - 0.7) < 0.002 && abs(plain.peak - 0.25) < 0.005)
        let enc = try AudioAnalysis.analyze(result.directory.appendingPathComponent("aac.caf"))
        #expect(enc.sampleRate == sr48 && enc.channels == 1 && enc.duration > 0.45 && abs(enc.peak - 0.25) < 0.05)
    }

    @Test("partial failure: a silent and an undecodable clip are reported, the rest is imported")
    func partialFailure() throws {
        let silent = try dir.write("in/random_1.wav", sampleRate: sr48, channels: [ImportSignal.silence(sr48, seconds: 1)])
        let good = try dir.write("in/random_2.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 0.5, amp: 0.2)])
        let garbage = try dir.bytes("in/random_3.wav", Data("definitely not audio".utf8))
        let result = try importFiles([silent, good, garbage])
        #expect(result.written == ["random_2.caf"])
        let reasons = Dictionary(uniqueKeysWithValues: result.failed.map { ($0.source.lastPathComponent, $0.reason) })
        #expect(reasons["random_1.wav"]?.contains("靜音") == true)
        #expect(reasons["random_3.wav"]?.hasPrefix("無法解碼") == true)
        #expect(dir.listing(result.directory) == ["manifest.json", "random_2.caf"])
        #expect(try SoundPack(directory: result.directory).manifest.groups["slap"]?.files == ["random_2.caf"])
    }

    @Test("when the plain slap clips fail, the slap group is re-derived from the tiers that were written")
    func slapGroupAfterFailure() throws {
        let silent = try dir.write("in/random.wav", sampleRate: sr48, channels: [ImportSignal.silence(sr48, seconds: 0.5)])
        let tap = try dir.write("in/tap_1.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 0.3, amp: 0.2)])
        let punch = try dir.write("in/punch_1.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 0.3, amp: 0.4)])
        let result = try importFiles([silent, tap, punch])
        #expect(result.failed.map(\.source.lastPathComponent) == ["random.wav"])
        let pack = try SoundPack(directory: result.directory)
        #expect(pack.manifest.groups["slap"]?.files == ["tap_1.caf", "punch_1.caf"])
        #expect(pack.keys == ["slap", "slap.punch", "slap.tap"])
    }

    @Test("nothing importable: throws and leaves no folder behind")
    func nothingImported() throws {
        let garbage = try dir.bytes("in/bad.wav", Data("RIFF....".utf8))
        let plan = PackImportPlanner.plan(items: [garbage], suggestedName: "Bad", existingIDs: [])
        let error = #expect(throws: PackImportError.self) { try PackImporter.perform(plan, intoUserPacks: root) }
        guard case .nothingImported(let why)? = error else { Issue.record("unexpected \(String(describing: error))"); return }
        #expect(why.count == 1 && why[0].reason.hasPrefix("無法解碼"))
        #expect(error?.localizedDescription.hasPrefix("沒有可以匯入的音檔") == true)
        #expect(dir.listing(root).isEmpty)

        let empty = PackImportPlanner.plan(items: [dir.path("in/none.wav")], suggestedName: "None", existingIDs: [])
        #expect(throws: PackImportError.self) { try PackImporter.perform(empty, intoUserPacks: root) }
        #expect(dir.listing(root).isEmpty)
    }

    @Test("never overwrites; replaces a stale .importing folder; refuses invalid ids")
    func atomicity() throws {
        let src = try dir.write("in/x.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 0.3, amp: 0.2)])
        let plan = PackImportPlanner.plan(items: [src], suggestedName: "Atomic", existingIDs: [])
        try FileManager.default.createDirectory(at: root.appendingPathComponent(plan.packID), withIntermediateDirectories: true)
        try dir.bytes("Slapper/Packs/\(plan.packID)/keep.txt", Data("mine".utf8))
        #expect(throws: PackImportError.destinationExists(root.appendingPathComponent(plan.packID, isDirectory: true))) {
            try PackImporter.perform(plan, intoUserPacks: root)
        }
        #expect(dir.listing(root.appendingPathComponent(plan.packID)) == ["keep.txt"])

        var fresh = plan
        fresh.packID = "custom-atomic-2"
        fresh.manifest.id = fresh.packID
        try dir.bytes("Slapper/Packs/custom-atomic-2.importing/junk.txt", Data("crash".utf8))
        let result = try PackImporter.perform(fresh, intoUserPacks: root)
        #expect(dir.listing(root) == ["custom-atomic", "custom-atomic-2"])
        #expect(dir.listing(result.directory) == ["manifest.json", "x.caf"])

        for bad in ["../evil", "", ".hidden", "a/b", "custom-x.importing"] {
            var p = plan
            p.packID = bad
            #expect(throws: PackImportError.invalidPackID(bad)) { try PackImporter.perform(p, intoUserPacks: root) }
        }
        #expect(!FileManager.default.fileExists(atPath: dir.path("Slapper/evil").path))
    }

    @Test("a folder with manifest.json keeps its v2 fields, order and credits")
    func manifestFolder() throws {
        try dir.write("Src/b.wav", sampleRate: sr48, channels: [ImportSignal.sine(sr48, seconds: 0.3, amp: 0.1)])
        try dir.write("Src/a.wav", sampleRate: sr44, channels: [ImportSignal.sine(sr44, seconds: 0.3, amp: 0.3)])
        try dir.bytes("Src/CREDITS.md", Data("# Credits\nCC0".utf8))
        try dir.bytes("Src/manifest.json", Data("""
        {"id": "src", "name": "來源包", "description": "說明", "symbol": "🎵", "playMode": "forceOrdered",
         "contentWarning": "大聲", "credits": "CREDITS.md",
         "groups": {"slap": {"files": ["b.wav", "a.wav"], "gain": 0.7}, "slap.punch": {"files": ["a.wav"]}}}
        """.utf8))
        let plan = PackImportPlanner.plan(items: [dir.path("Src")], suggestedName: "", existingIDs: [])
        let result = try PackImporter.perform(plan, intoUserPacks: root)
        #expect(result.packID == "custom-src")
        let pack = try SoundPack(directory: result.directory)
        let m = pack.manifest
        #expect(m.id == "custom-src" && m.name == "來源包" && m.description == "說明" && m.symbol == "🎵")
        #expect(m.contentWarning == "大聲" && m.credits == "CREDITS.md" && m.formatVersion == 2 && m.category == .custom)
        #expect(pack.effectivePlayMode == .forceOrdered)
        #expect(m.groups["slap"] == SoundGroup(files: ["b.caf", "a.caf"], gain: 0.7))
        #expect(m.groups["slap.punch"]?.files == ["a.caf"])
        #expect(try String(contentsOf: result.directory.appendingPathComponent("CREDITS.md"), encoding: .utf8) == "# Credits\nCC0")
        for f in ["a.caf", "b.caf"] {
            let s = try AudioAnalysis.analyze(result.directory.appendingPathComponent(f))
            #expect(s.sampleRate == sr48 && abs(s.rmsdBFS - -16) <= 1, "\(f)")
        }
    }

    @Test("finalManifest drops failed files, empty groups, missing credits and an unservable play mode")
    func finalManifest() {
        var m = SoundPackManifest(id: "old", name: "N", groups: [
            "slap": SoundGroup(files: ["a.caf", "b.caf"]), "slap.tap": SoundGroup(files: ["b.caf"]),
            "lid.open": SoundGroup(files: ["c.caf"]),
        ])
        m.playMode = .escalation
        m.credits = "CREDITS.md"
        let plan = PackImportPlan(packID: "custom-n", name: "新名字", entries: [], skipped: [], manifest: m)
        let out = PackImporter.finalManifest(plan, written: ["c.caf"], copied: [])
        #expect(out.id == "custom-n" && out.name == "新名字" && out.formatVersion == 2)
        #expect(out.groups == ["lid.open": SoundGroup(files: ["c.caf"])])
        #expect(out.playMode == nil && out.credits == nil)
        let kept = PackImporter.finalManifest(plan, written: ["a.caf", "b.caf"], copied: ["CREDITS.md"])
        #expect(kept.playMode == .escalation && kept.credits == "CREDITS.md" && kept.groups.count == 2)
    }

    @Test("remove: only folders directly inside the user packs root, moved by the trash function")
    func remove() throws {
        let packs = root
        try FileManager.default.createDirectory(at: packs.appendingPathComponent("custom-x/sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.path("Elsewhere/custom-y"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: packs.appendingPathComponent("custom-link"),
                                                   withDestinationURL: dir.path("Elsewhere/custom-y"))
        try dir.bytes("Slapper/Packs/file.caf", Data("x".utf8))
        var trashed: [URL] = []
        func attempt(_ url: URL) throws { try PackImporter.remove(packDirectory: url, userPacksRoot: packs) { trashed.append($0) } }

        for refused in [dir.path("Elsewhere/custom-y"), packs, packs.appendingPathComponent("custom-x/sub"),
                        packs.appendingPathComponent("missing"), packs.appendingPathComponent("custom-link"),
                        packs.appendingPathComponent("file.caf"), packs.appendingPathComponent("custom-x/../../Packs"),
                        dir.url] {
            #expect(throws: PackImportError.notAUserPack(refused)) { try attempt(refused) }
        }
        #expect(trashed.isEmpty)
        try attempt(packs.appendingPathComponent("custom-x"))
        try attempt(packs.appendingPathComponent("sub/../custom-x", isDirectory: true))
        #expect(trashed.map { $0.resolvingSymlinksInPath().path }
                == Array(repeating: packs.appendingPathComponent("custom-x").resolvingSymlinksInPath().path, count: 2))
        #expect(FileManager.default.fileExists(atPath: packs.appendingPathComponent("custom-x").path))   // fake trash
        #expect(PackImportError.notAUserPack(packs).localizedDescription.hasPrefix("只能刪除自己匯入的音效包"))
    }

    @Test("AudioAnalysis: peak, gated RMS (silence does not dilute it), duration")
    func analysis() throws {
        let x = ImportSignal.sine(sr48, seconds: 1, amp: 0.5) + ImportSignal.silence(sr48, seconds: 1)
        let url = try dir.write("a.wav", sampleRate: sr48, channels: [x, x])
        let s = try AudioAnalysis.analyze(url)
        #expect(s.channels == 2 && s.sampleRate == sr48 && abs(s.duration - 2) < 1e-6)
        #expect(abs(s.peak - 0.5) < 1e-3)
        #expect(abs(s.rms - 0.5 / 2.0.squareRoot()) < 0.005, "rms \(s.rms)")
        #expect(throws: SoundEngineError.self) { try AudioAnalysis.analyze(dir.path("missing.wav")) }
    }

    @Test("DSP helpers")
    func dsp() {
        let sr = 1_000.0
        #expect(ImportDSP.gatedRMS([[Float](repeating: 0, count: 500)], sampleRate: sr) == 0)
        #expect(ImportDSP.gatedRMS([[Float](repeating: 0.001, count: 500)], sampleRate: sr) == 0)   // −60 dBFS: gated
        #expect(abs(ImportDSP.gatedRMS([[Float](repeating: 0.1, count: 500)], sampleRate: sr) - 0.1) < 1e-6)
        #expect(ImportDSP.normalizationGain(rms: 0, peak: 0, targetRMSdBFS: -16, peakCeilingdBFS: -1) == 1)
        let g = ImportDSP.normalizationGain(rms: 0.01, peak: 0.02, targetRMSdBFS: -16, peakCeilingdBFS: -1)
        #expect(abs(g - ImportDSP.linear(dB: -16) / 0.01) < 1e-9)
        let limited = ImportDSP.normalizationGain(rms: 0.01, peak: 0.5, targetRMSdBFS: -16, peakCeilingdBFS: -1)
        #expect(abs(limited * 0.5 - ImportDSP.linear(dB: -1)) < 1e-9)
        #expect(ImportDSP.trimRange([[Float](repeating: 0.001, count: 100)], sampleRate: sr) == nil)
        var x = [Float](repeating: 0, count: 100)
        x[40] = 0.5; x[60] = -0.5
        #expect(ImportDSP.trimRange([x], sampleRate: sr) == 35..<71)            // 5 ms pre-roll, 10 ms post-roll
        var ones = [[Float](repeating: 1, count: 100)]
        ImportDSP.fade(&ones, inFrames: 10, outFrames: 20)
        #expect(ones[0][0] == 0 && ones[0][99] == 0 && ones[0][50] == 1 && abs(ones[0][5] - 0.5) < 1e-6)
        var short = [[Float](repeating: 1, count: 4)]
        ImportDSP.fade(&short, inFrames: 10, outFrames: 10)                     // limited to half the clip
        #expect(short[0] == [0, 0.5, 0.5, 0])
        #expect(ImportDSP.buffer([[]], sampleRate: sr) == nil)
    }
}
