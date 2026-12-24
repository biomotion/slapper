// PackLibrary.swift — discovers and indexes sound packs from all roots (development, built-in, user).
// See docs/ARCHITECTURE.md §7–§9.
import Foundation

public enum PackSource: String, Codable, Sendable, CaseIterable {
    /// Slapper.app/Contents/Resources/Packs (read-only, shipped).
    case builtIn
    /// ~/Library/Application Support/Slapper/Packs (imported; deletable).
    case user
    /// $SLAPPER_PACKS_DIR (development override, searched first).
    case development
}

public struct PackRoot: Sendable, Equatable {
    public var url: URL
    public var source: PackSource
    public init(url: URL, source: PackSource) { self.url = url; self.source = source }
}

/// What pickers show about a pack (no audio decoded).
public struct PackSummary: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var description: String?
    public var symbol: String?
    /// manifest category, else inferred: combo.* → .combo, alarm.* → .alarm, only event keys → .event,
    /// user root → .custom, else .voice.
    public var category: PackCategory
    /// manifest playMode, else PlayMode.inferred(for:).
    public var playMode: PlayMode
    /// Non-empty group keys, sorted.
    public var keys: [String]
    public var fileCount: Int
    /// Sum of clip durations if known (filled lazily by the app; nil until measured).
    public var totalSeconds: Double?
    public var source: PackSource
    public var directory: URL
    public var contentWarning: String?
    public var formatVersion: Int

    public init(id: String, name: String, description: String? = nil, symbol: String? = nil, category: PackCategory,
                playMode: PlayMode, keys: [String], fileCount: Int, totalSeconds: Double? = nil, source: PackSource,
                directory: URL, contentWarning: String? = nil, formatVersion: Int = 1) {
        self.id = id; self.name = name; self.description = description; self.symbol = symbol; self.category = category
        self.playMode = playMode; self.keys = keys; self.fileCount = fileCount; self.totalSeconds = totalSeconds
        self.source = source; self.directory = directory; self.contentWarning = contentWarning
        self.formatVersion = formatVersion
    }

    /// True if the pack can serve the slap mode (has a "slap" group or a slap.* / combo.hit.* group).
    public var hasSlapSounds: Bool { keys.contains { $0 == "slap" || $0.hasPrefix("slap.") || $0.hasPrefix("combo.hit") } }

    /// Only user packs can be deleted (moved to the Trash by PackImporter.remove).
    public var isDeletable: Bool { source == .user }
}

/// A folder that could not be loaded (shown in Settings › 音效包, never fatal).
public struct PackLoadIssue: Sendable, Equatable {
    public var directory: URL
    public var message: String
    public init(directory: URL, message: String) { self.directory = directory; self.message = message }
}

public enum PackLibraryError: Error, Equatable, Sendable {
    /// No valid pack with this id under any root (or it disappeared since the last rescan).
    case unknownPack(String)
}

extension PackLibraryError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unknownPack(let id): "找不到音效包：\(id)"
        }
    }
}

/// Index of every pack under the roots. Scanning reads manifests only (cheap); audio is decoded by the app
/// for the packs the enabled modes actually use. Not thread-safe: own it on one queue (the app: main actor,
/// rescans on a background task and publishes the result).
///
/// Precedence when two roots hold the same id: development > built-in > user. An import never produces a
/// clashing id (PackImportPlanner.makePackID), so a user pack cannot shadow a built-in one.
///
/// A pack's id is its folder name (as in M1, where settings name the folder); the manifest's `id` is only
/// informational. `init(roots:)` scans once; `rescan()` re-reads after imports or deletions.
public struct PackLibrary: Sendable {
    /// Subfolder of Application Support that holds imported packs.
    public static let userPacksFolderName = "Packs"
    /// Folder suffix of an import in progress (PackImporter); such folders are never listed.
    public static let importingSuffix = ".importing"
    /// Longest accepted pack id (folder name).
    public static let maxPackIDLength = 64

    /// [$SLAPPER_PACKS_DIR (development)] + <bundle resources>/Packs (builtIn) + <appSupport>/Slapper/Packs (user).
    public static func defaultRoots(environment: [String: String], bundleResourceURL: URL?, applicationSupport: URL) -> [PackRoot] {
        var roots: [PackRoot] = []
        if let dev = environment["SLAPPER_PACKS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !dev.isEmpty {
            let path = (dev as NSString).expandingTildeInPath
            roots.append(PackRoot(url: URL(fileURLWithPath: path, isDirectory: true), source: .development))
        }
        if let res = bundleResourceURL {
            roots.append(PackRoot(url: res.appendingPathComponent("Packs", isDirectory: true), source: .builtIn))
        }
        roots.append(PackRoot(url: userPacksDirectory(applicationSupport: applicationSupport), source: .user))
        return roots
    }

    /// ~/Library/Application Support/Slapper/Packs (created on first import, not by scanning).
    public static func userPacksDirectory(applicationSupport: URL) -> URL {
        applicationSupport
            .appendingPathComponent("Slapper", isDirectory: true)
            .appendingPathComponent(userPacksFolderName, isDirectory: true)
    }

    /// A pack ID is one folder name: non-empty, no "/", ":" or leading ".", ≤ 64 characters.
    public static func isValidPackID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= maxPackIDLength && !id.contains("/") && !id.contains(":") && !id.hasPrefix(".")
    }

    /// Category for a pack without a manifest `category`: any combo.* key → .combo; any alarm.* key → .alarm;
    /// no slap sounds (only event keys) → .event; user root → .custom; otherwise .voice.
    public static func inferredCategory(keys: [String], source: PackSource) -> PackCategory {
        if keys.contains(where: { $0.hasPrefix("combo.") }) { return .combo }
        if keys.contains(where: { $0.hasPrefix("alarm.") }) { return .alarm }
        if !keys.contains(where: { $0 == EventKey.slap || $0.hasPrefix("slap.") }) { return .event }
        if source == .user { return .custom }
        return .voice
    }

    public private(set) var roots: [PackRoot]
    /// Problems found by the last scan (init or rescan()).
    public private(set) var issues: [PackLoadIssue] = []

    private var byID: [String: PackSummary] = [:]
    private var ordered: [PackSummary] = []

    public init(roots: [PackRoot]) {
        self.roots = roots
        rescan()
    }

    /// Re-reads every root. Returns the folders that failed (invalid manifest, missing files, v2 validation).
    @discardableResult
    public mutating func rescan() -> [PackLoadIssue] {
        let fm = FileManager.default
        var found: [String: (summary: PackSummary, rank: Int)] = [:]
        var problems: [PackLoadIssue] = []

        for (index, root) in roots.enumerated() {
            // Precedence: development > builtIn > user; earlier roots win between roots of the same source.
            let rank = Self.precedence(root.source) * 1_000 + index
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.url.path, isDirectory: &isDir), isDir.boolValue else {
                if root.source == .development {
                    problems.append(PackLoadIssue(directory: root.url, message: "找不到開發用音效包資料夾（SLAPPER_PACKS_DIR）"))
                }
                continue
            }
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])
            } catch {
                problems.append(PackLoadIssue(directory: root.url, message: "無法讀取音效包資料夾：\(error.localizedDescription)"))
                continue
            }
            for dir in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = dir.lastPathComponent
                // fileExists follows symlinks, so a linked pack folder counts as a folder.
                var childIsDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &childIsDir), childIsDir.boolValue else { continue }
                if name.hasSuffix(Self.importingSuffix) { continue }
                guard Self.isValidPackID(name) else {
                    problems.append(PackLoadIssue(directory: dir, message: "資料夾名稱不能當音效包 ID：\(name)"))
                    continue
                }
                let pack: SoundPack
                do { pack = try SoundPack(directory: dir) } catch {
                    problems.append(PackLoadIssue(directory: dir, message: Self.describe(error)))
                    continue
                }
                if let existing = found[name], existing.rank < rank { continue }
                found[name] = (Self.summary(of: pack, id: name, source: root.source), rank)
            }
        }

        byID = found.mapValues(\.summary)
        ordered = byID.values.sorted(by: Self.pickerOrder)
        issues = problems
        return problems
    }

    /// All valid packs, built-ins first, then by name.
    public var summaries: [PackSummary] { ordered }

    public func summary(id: String) -> PackSummary? {
        byID[id]
    }

    /// Loads and validates (v1 + v2 rules) the pack with `id`.
    public func pack(id: String) throws -> SoundPack {
        guard let s = byID[id] else { throw PackLibraryError.unknownPack(id) }
        return try SoundPack(directory: s.directory)
    }

    /// The first existing pack of `preferred`, else the first pack with slap sounds (never nil if any exists).
    /// `preferred` must itself have slap sounds; the fallback tries PackFormat.defaultSlapPackID first, then
    /// the picker order.
    public func resolveSlapPackID(_ preferred: String) -> String? {
        for id in [preferred, PackFormat.defaultSlapPackID] {
            if let s = byID[id], s.hasSlapSounds { return id }
        }
        return ordered.first(where: \.hasSlapSounds)?.id
    }

    // MARK: - Private

    private static func precedence(_ source: PackSource) -> Int {
        switch source {
        case .development: 0
        case .builtIn: 1
        case .user: 2
        }
    }

    /// Shipped packs (built-in or their development override) first, then user packs; by name, then id.
    private static func pickerOrder(_ a: PackSummary, _ b: PackSummary) -> Bool {
        let ga = a.source == .user ? 1 : 0, gb = b.source == .user ? 1 : 0
        if ga != gb { return ga < gb }
        switch a.name.compare(b.name, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.id < b.id
        }
    }

    private static func summary(of pack: SoundPack, id: String, source: PackSource) -> PackSummary {
        let m = pack.manifest
        let keys = pack.keys
        let name = m.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return PackSummary(
            id: id,
            name: name.isEmpty ? id : name,
            description: m.description.flatMap { $0.isEmpty ? nil : $0 },
            symbol: m.symbol.flatMap { $0.isEmpty ? nil : $0 },
            category: m.category ?? inferredCategory(keys: keys, source: source),
            playMode: pack.effectivePlayMode,
            keys: keys,
            fileCount: pack.allURLs.count,
            source: source,
            directory: pack.directory,
            contentWarning: m.contentWarning.flatMap { $0.isEmpty ? nil : $0 },
            formatVersion: pack.formatVersion)
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}
