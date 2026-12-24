// PackImporter.swift — executes a PackImportPlan: decode each source, optionally trim and normalise, write
// 48 kHz 16-bit CAF files plus manifest.json into a NEW folder under the user packs directory (atomic: written
// to "<id>.importing" and renamed). Never touches built-in packs. See docs/ARCHITECTURE.md §8.
import AVFAudio
import Foundation
import SlapCore

/// Measured properties of one audio file.
public struct AudioStats: Sendable, Equatable {
    public var duration: Double
    public var sampleRate: Double
    public var channels: Int
    /// Linear peak 0...1 (max over channels).
    public var peak: Double
    /// Gated RMS (blocks above −50 dBFS), linear.
    public var rms: Double

    public init(duration: Double, sampleRate: Double, channels: Int, peak: Double, rms: Double) {
        self.duration = duration; self.sampleRate = sampleRate; self.channels = channels; self.peak = peak; self.rms = rms
    }

    /// 20·log10(peak), −∞ for silence.
    public var peakdBFS: Double { ImportDSP.dBFS(peak) }
    /// 20·log10(rms), −∞ when every block is below the gate.
    public var rmsdBFS: Double { ImportDSP.dBFS(rms) }
}

public struct ImportOptions: Sendable, Equatable {
    /// Scale each clip to `targetRMSdBFS`, limited so the peak stays ≤ `peakCeilingdBFS` (no limiter, no clipping).
    public var normalizeLoudness: Bool = true
    public var targetRMSdBFS: Double = -16
    public var peakCeilingdBFS: Double = -1
    /// Trim leading/trailing silence below −45 dBFS (keeping 5 ms pre-roll), then 5 ms / 10 ms fades.
    public var trimSilence: Bool = true
    /// Longer clips are cut (with a 50 ms fade-out); loops are never trimmed or faded.
    public var maxClipSeconds: Double = 15
    public init() {}
}

public struct ImportResult: Sendable, Equatable {
    public var packID: String
    public var directory: URL
    /// Target file names written.
    public var written: [String]
    /// Sources that failed to decode or were rejected, with the reason (Traditional Chinese for the UI).
    public var failed: [ImportSkip]

    public init(packID: String, directory: URL, written: [String], failed: [ImportSkip]) {
        self.packID = packID; self.directory = directory; self.written = written; self.failed = failed
    }
}

public enum PackImportError: Error, Equatable, Sendable {
    case invalidPackID(String)
    /// A pack folder with this id already exists (imports never overwrite).
    case destinationExists(URL)
    /// Nothing could be written; the reasons per source.
    case nothingImported([ImportSkip])
    /// The written pack did not pass SoundPack validation (the folder was removed).
    case validationFailed(String)
    case writeFailed(String)
    /// remove(): the folder is not a pack folder directly inside the user packs directory.
    case notAUserPack(URL)
}

extension PackImportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidPackID(let id): "音效包 ID 不合法：\(id)"
        case .destinationExists(let url): "已經有同名的音效包資料夾：\(url.lastPathComponent)"
        case .nothingImported(let why):
            why.isEmpty ? "沒有可以匯入的音檔"
                : "沒有可以匯入的音檔：" + why.prefix(3).map { "\($0.source.lastPathComponent)（\($0.reason)）" }.joined(separator: "、")
        case .validationFailed(let why): "匯入後的音效包驗證失敗：\(why)"
        case .writeFailed(let why): "無法寫入音效包：\(why)"
        case .notAUserPack(let url): "只能刪除自己匯入的音效包：\(url.path)"
        }
    }
}

public enum AudioAnalysis {
    /// Longest stretch analyze() decodes.
    public static let maxAnalysisSeconds = 600.0

    public static func analyze(_ url: URL) throws -> AudioStats {
        let buffer = try AudioDecoder.read(url, maxSeconds: maxAnalysisSeconds)
        return stats(of: buffer)
    }

    static func stats(of buffer: AVAudioPCMBuffer) -> AudioStats {
        let sr = buffer.format.sampleRate
        let ch = ImportDSP.channels(of: buffer)
        return AudioStats(duration: sr > 0 ? Double(buffer.frameLength) / sr : 0, sampleRate: sr,
                          channels: Int(buffer.format.channelCount), peak: ImportDSP.peak(ch),
                          rms: ImportDSP.gatedRMS(ch, sampleRate: sr))
    }
}

public enum PackImporter {
    /// Output format of every imported clip.
    public static let outputSampleRate = 48_000.0
    /// Audio decoded per source: a one-shot may carry this much leading silence beyond maxClipSeconds;
    /// loops are kept whole up to `maxLoopSeconds` (SoundEngine plays at most 60 s of any clip).
    static let leadingSilenceAllowance = 30.0
    public static let maxLoopSeconds = 60.0

    /// Runs on the calling thread (call it from a background task). Throws only if nothing could be written;
    /// partial failures are reported in `failed`. The written pack is re-validated with SoundPack(directory:).
    /// Run one import at a time per root (the planner's unique ids are checked against the folders on disk).
    public static func perform(_ plan: PackImportPlan, intoUserPacks root: URL, options: ImportOptions = ImportOptions()) throws -> ImportResult {
        let fm = FileManager.default
        guard PackLibrary.isValidPackID(plan.packID), !plan.packID.hasSuffix(PackLibrary.importingSuffix) else {
            throw PackImportError.invalidPackID(plan.packID)
        }
        do { try fm.createDirectory(at: root, withIntermediateDirectories: true) } catch {
            throw PackImportError.writeFailed(error.localizedDescription)
        }
        let final = root.appendingPathComponent(plan.packID, isDirectory: true)
        guard !fm.fileExists(atPath: final.path) else { throw PackImportError.destinationExists(final) }
        let staging = root.appendingPathComponent(plan.packID + PackLibrary.importingSuffix, isDirectory: true)
        do {
            // A leftover of a crashed import of the same id is incomplete by definition.
            if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        } catch {
            throw PackImportError.writeFailed(error.localizedDescription)
        }

        do {
            let result = try fill(staging, plan: plan, options: options)
            guard !fm.fileExists(atPath: final.path) else { throw PackImportError.destinationExists(final) }
            do { try fm.moveItem(at: staging, to: final) } catch {
                throw PackImportError.writeFailed(error.localizedDescription)
            }
            return ImportResult(packID: plan.packID, directory: final, written: result.written, failed: result.failed)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    /// Deletes an imported pack folder (user packs only; refuses anything outside `root`). Moves it to the
    /// Trash (FileManager.trashItem), never hard-deletes.
    public static func remove(packDirectory: URL, userPacksRoot root: URL) throws {
        try remove(packDirectory: packDirectory, userPacksRoot: root) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// `trash` performs the move (tests pass a fake so nothing reaches the user's Trash).
    static func remove(packDirectory: URL, userPacksRoot root: URL, trash: (URL) throws -> Void) throws {
        let dir = packDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              PackLibrary.isValidPackID(dir.lastPathComponent),
              samePath(dir.deletingLastPathComponent(), base) else {
            throw PackImportError.notAUserPack(packDirectory)
        }
        try trash(dir)
    }

    // MARK: - Private

    private struct Filled { var written: [String]; var failed: [ImportSkip] }

    private struct Failure: Error { let reason: String }

    private static func samePath(_ a: URL, _ b: URL) -> Bool {
        func norm(_ u: URL) -> String {
            var p = u.standardizedFileURL.path
            while p.count > 1, p.hasSuffix("/") { p.removeLast() }
            return p
        }
        return norm(a) == norm(b)
    }

    /// Writes clips, copies and manifest.json into `staging`, then validates it as a pack.
    private static func fill(_ staging: URL, plan: PackImportPlan, options: ImportOptions) throws -> Filled {
        let fm = FileManager.default
        var written: [String] = []
        var writtenSet = Set<String>()
        var failed: [ImportSkip] = []
        for entry in plan.entries {
            let target = entry.targetFileName
            guard isPlainFileName(target), target.lowercased().hasSuffix(".caf"),
                  target.lowercased() != SoundPack.manifestFileName else {
                failed.append(ImportSkip(source: entry.source, reason: "目標檔名不合法：\(target)"))
                continue
            }
            guard !writtenSet.contains(target.lowercased()) else { continue }
            let destination = staging.appendingPathComponent(target)
            do {
                let clip = try process(entry.source, isLoop: isLoop(target, entry: entry, manifest: plan.manifest), options: options)
                try write(clip, to: destination)
                written.append(target)
                writtenSet.insert(target.lowercased())
            } catch {
                try? fm.removeItem(at: destination)            // no half-written clip left behind
                let reason = (error as? Failure)?.reason ?? "無法轉檔：\(error.localizedDescription)"
                failed.append(ImportSkip(source: entry.source, reason: reason))
            }
        }
        guard !written.isEmpty else { throw PackImportError.nothingImported(plan.skipped + failed) }

        var copied: Set<String> = []
        for copy in plan.copies where isPlainFileName(copy.targetFileName) && !writtenSet.contains(copy.targetFileName.lowercased())
            && copy.targetFileName.lowercased() != SoundPack.manifestFileName {
            if (try? fm.copyItem(at: copy.source, to: staging.appendingPathComponent(copy.targetFileName))) != nil {
                copied.insert(copy.targetFileName)
            }
        }

        let manifest = finalManifest(plan, written: Set(written), copied: copied)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: staging.appendingPathComponent(SoundPack.manifestFileName), options: .atomic)
        } catch {
            throw PackImportError.writeFailed(error.localizedDescription)
        }
        do { _ = try SoundPack(directory: staging) } catch {
            throw PackImportError.validationFailed((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
        return Filled(written: written, failed: failed)
    }

    /// The plan's manifest restricted to what was written (empty groups dropped, "slap" re-derived from the
    /// tiers if its own clips all failed), with the pack's id and name.
    static func finalManifest(_ plan: PackImportPlan, written: Set<String>, copied: Set<String>) -> SoundPackManifest {
        var m = plan.manifest
        m.id = plan.packID
        let name = plan.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { m.name = name } else if m.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { m.name = plan.packID }
        m.formatVersion = PackFormat.currentVersion
        var groups: [String: SoundGroup] = [:]
        for (key, group) in m.groups {
            var g = group
            g.files = group.files.filter { written.contains($0) }
            if !g.files.isEmpty { groups[key] = g }
        }
        m.groups = PackImportPlanner.withSlapGroup(groups)
        if let credits = m.credits, !copied.contains(credits) { m.credits = nil }
        // A play mode whose groups failed to import falls back to the inferred one (validateV2 would refuse it).
        switch m.playMode {
        case .escalation?, .forceOrdered?:
            if m.groups[EventKey.slap] == nil { m.playMode = nil }
        case .combo?:
            if !m.groups.keys.contains(where: SoundPack.isComboHitKey) { m.playMode = nil }
        default:
            break
        }
        return m
    }

    private static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains(":") && !name.hasPrefix(".")
    }

    /// Loop if any manifest group listing the target is a loop group (explicit `loop`, else by key).
    private static func isLoop(_ target: String, entry: ImportEntry, manifest: SoundPackManifest) -> Bool {
        let listing = manifest.groups.filter { $0.value.files.contains(target) }
        if listing.isEmpty { return manifest.groups[entry.groupKey]?.loop ?? PackFormat.isLoopKey(entry.groupKey) }
        return listing.contains { $0.value.loop ?? PackFormat.isLoopKey($0.key) }
    }

    /// Decode → 48 kHz (mono stays mono, > 2 channels are mixed to stereo) → trim + fades (one-shots) →
    /// cut to maxClipSeconds (one-shots) → loudness normalisation (scale only).
    static func process(_ url: URL, isLoop: Bool, options: ImportOptions) throws -> AVAudioPCMBuffer {
        let readSeconds = isLoop ? maxLoopSeconds : max(options.maxClipSeconds, 0.1) + leadingSilenceAllowance
        let decoded: AVAudioPCMBuffer
        do { decoded = try AudioDecoder.read(url, maxSeconds: readSeconds) } catch let e as SoundEngineError {
            if case .empty = e { throw Failure(reason: "音檔裡沒有聲音資料") }
            throw Failure(reason: "無法解碼這個音檔（\(e.description)）")
        }
        let outChannels = AVAudioChannelCount(min(Int(decoded.format.channelCount), 2))
        guard let target = AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: outChannels) else {
            throw Failure(reason: "無法建立輸出格式")
        }
        let converted: AVAudioPCMBuffer
        do { converted = try AudioDecoder.convert(decoded, to: target) } catch {
            throw Failure(reason: "無法轉換取樣率（\(AudioDecoder.describe(error))）")
        }

        let sr = outputSampleRate
        var clip = ImportDSP.channels(of: converted)
        if !isLoop {
            if options.trimSilence {
                guard let range = ImportDSP.trimRange(clip, sampleRate: sr) else {
                    throw Failure(reason: "音檔幾乎是靜音（低於 −45 dBFS）")
                }
                clip = ImportDSP.slice(clip, range)
            }
            let maxFrames = Int((options.maxClipSeconds * sr).rounded())
            var outFade = options.trimSilence ? Int((ImportDSP.fadeOutSeconds * sr).rounded()) : 0
            if maxFrames > 0, (clip.first?.count ?? 0) > maxFrames {
                clip = ImportDSP.slice(clip, 0..<maxFrames)
                outFade = Int((ImportDSP.truncateFadeSeconds * sr).rounded())
            }
            let inFade = options.trimSilence ? Int((ImportDSP.fadeInSeconds * sr).rounded()) : 0
            ImportDSP.fade(&clip, inFrames: inFade, outFrames: outFade)
        }

        let peak = ImportDSP.peak(clip)
        if options.normalizeLoudness {
            let rms = ImportDSP.gatedRMS(clip, sampleRate: sr)
            ImportDSP.scale(&clip, by: ImportDSP.normalizationGain(rms: rms, peak: peak, targetRMSdBFS: options.targetRMSdBFS,
                                                                    peakCeilingdBFS: options.peakCeilingdBFS))
        } else if peak > 1 {
            // Float sources can exceed full scale; 16-bit output would clip, so scale down instead.
            ImportDSP.scale(&clip, by: ImportDSP.linear(dB: options.peakCeilingdBFS) / peak)
        }
        guard let out = ImportDSP.buffer(clip, sampleRate: sr) else { throw Failure(reason: "處理後沒有剩下任何聲音") }
        return out
    }

    /// 48 kHz 16-bit little-endian interleaved LPCM in a CAF container (the file type follows the extension).
    static func write(_ buffer: AVAudioPCMBuffer, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: buffer.format.sampleRate,
            AVNumberOfChannelsKey: Int(buffer.format.channelCount),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        do {
            // The file is finalized when `file` is released at the end of this scope.
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        } catch {
            throw Failure(reason: "無法寫入 CAF 檔（\(AudioDecoder.describe(error))）")
        }
    }
}
