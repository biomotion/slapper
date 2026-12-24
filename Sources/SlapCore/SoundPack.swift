// SoundPack.swift — a sound-pack folder (manifest.json + audio files), validated on load.
import Foundation

public enum SoundPackError: Error, Equatable {
    case manifestMissing(URL)
    case manifestInvalid(String)
    case fileMissing(String)
    case empty
}

extension SoundPackError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .manifestMissing(let url): "找不到 manifest.json：\(url.path)"
        case .manifestInvalid(let why): "manifest.json 格式錯誤：\(why)"
        case .fileMissing(let name): "找不到音檔：\(name)"
        case .empty: "音效包裡沒有任何音效（每個群組的 files 都是空的）"
        }
    }
}

/// A sound-pack folder: manifest.json + audio files.
///
/// Validation on load: manifest.json must exist and decode; `id` must not be blank; file names must be
/// relative paths that stay inside the folder; every listed file must exist (as a file, not a folder);
/// `gain` must be ≥ 0 and `rateJitter` within 0...0.5; at least one group must list a file; then the v2
/// rules of `validateV2()` (Packs/PackValidationV2.swift).
public struct SoundPack: Sendable {
    public static let manifestFileName = "manifest.json"
    /// Largest accepted `rateJitter` (rate stays within 0.5...1.5, inside AVAudioUnitVarispeed's range).
    public static let maxRateJitter = 0.5

    public let directory: URL
    public let manifest: SoundPackManifest

    /// Reads and validates manifest.json (every listed file must exist; at least one non-empty group).
    public init(directory: URL) throws {
        let url = directory.appendingPathComponent(Self.manifestFileName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw SoundPackError.manifestMissing(url)
        }
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw SoundPackError.manifestInvalid("cannot read: \(error.localizedDescription)")
        }
        let manifest: SoundPackManifest
        do { manifest = try JSONDecoder().decode(SoundPackManifest.self, from: data) } catch let e as DecodingError {
            throw SoundPackError.manifestInvalid(Self.describe(e))
        } catch {
            throw SoundPackError.manifestInvalid("\(error)")
        }
        try self.init(directory: directory, manifest: manifest)
    }

    /// Validates an in-memory manifest against the files in `directory` (same rules as init(directory:)).
    public init(directory: URL, manifest: SoundPackManifest) throws {
        if manifest.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SoundPackError.manifestInvalid("\"id\" is empty")
        }
        let fm = FileManager.default
        var anyFile = false
        for key in manifest.groups.keys.sorted() {
            let group = manifest.groups[key]!
            if let gain = group.gain, !(gain >= 0 && gain.isFinite) {
                throw SoundPackError.manifestInvalid("groups.\(key).gain must be ≥ 0 (got \(gain))")
            }
            if let j = group.rateJitter, !(0...Self.maxRateJitter).contains(j) {
                throw SoundPackError.manifestInvalid("groups.\(key).rateJitter must be within 0...\(Self.maxRateJitter) (got \(j))")
            }
            for name in group.files {
                guard Self.isContained(name) else {
                    throw SoundPackError.manifestInvalid("groups.\(key): \"\(name)\" must be a relative path inside the pack folder")
                }
                var isDir: ObjCBool = false
                let path = directory.appendingPathComponent(name).path
                guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                    throw SoundPackError.fileMissing(name)
                }
                anyFile = true
            }
        }
        guard anyFile else { throw SoundPackError.empty }
        self.directory = directory
        self.manifest = manifest
        try validateV2()
    }

    /// Files for `key`, falling back along the prefix chain ("slap.punch" → "slap"). Empty if none.
    public func urls(for key: String) -> [URL] {
        guard let (_, group) = resolve(key) else { return [] }
        return urls(of: group)
    }

    /// Every file referenced by the manifest (for preloading), de-duplicated, in group-key order.
    public var allURLs: [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        for key in manifest.groups.keys.sorted() {
            for url in urls(of: manifest.groups[key]!) where seen.insert(url.standardizedFileURL.path).inserted {
                out.append(url)
            }
        }
        return out
    }

    /// The group used for `key`: the first non-empty group along "a.b.c" → "a.b" → "a", with its key.
    public func resolve(_ key: String) -> (key: String, group: SoundGroup)? {
        for candidate in Self.fallbackChain(key) {
            if let group = manifest.groups[candidate], !group.files.isEmpty { return (candidate, group) }
        }
        return nil
    }

    /// Absolute URLs of a group's files, in manifest order.
    public func urls(of group: SoundGroup) -> [URL] {
        group.files.map { directory.appendingPathComponent($0) }
    }

    /// "a.b.c" → ["a.b.c", "a.b", "a"]. Empty segments are kept as written ("a..b" → "a.", "a").
    public static func fallbackChain(_ key: String) -> [String] {
        var chain = [key]
        var current = Substring(key)
        while let dot = current.lastIndex(of: ".") {
            current = current[..<dot]
            if current.isEmpty { break }
            chain.append(String(current))
        }
        return chain
    }

    // MARK: - Helpers

    /// A relative path that stays inside the pack folder (no absolute path, "~" or ".." component).
    static func isContained(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.hasPrefix("~") else { return false }
        return !name.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ ctx: DecodingError.Context, _ extra: CodingKey? = nil) -> String {
            let keys = ctx.codingPath + (extra.map { [$0] } ?? [])
            let p = keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            return p.isEmpty ? "(top level)" : String(p.drop { $0 == "." })
        }
        switch error {
        case .keyNotFound(let key, let ctx): return "missing key \"\(path(ctx, key))\""
        case .typeMismatch(let type, let ctx): return "wrong type at \(path(ctx)) (expected \(type))"
        case .valueNotFound(let type, let ctx): return "missing value at \(path(ctx)) (expected \(type))"
        case .dataCorrupted(let ctx):
            return ctx.codingPath.isEmpty ? "not valid JSON" : "invalid value at \(path(ctx)): \(ctx.debugDescription)"
        @unknown default: return "\(error)"
        }
    }
}
