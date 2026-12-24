// PackService.swift — the pack index (PackLibrary), slap-pack loading, previews, import and removal, all on
// one serial queue ("slapper.packs"), so scanning, decoding and transcoding never run on the main thread and
// one import at a time touches the user packs folder. Results are plain Sendable values; the controller
// publishes them on the main actor.
//
// Memory: only the selected slap pack is decoded (SoundEngine.preload), plus the files the enabled event modes
// may play (USB, open/close, creak, charger: `setEventURLs`, a few MB); every load evicts the rest of the
// cache (SoundEngine.evictCache(keeping:)) first. Preloading stops at `preloadBudgetBytes` (a large imported
// pack: up to 200 clips × 15 s ≈ 1.1 GB decoded); the remaining clips are decoded when they first play and the
// engine's cacheLimitBytes (AppController) releases the least recently used ones. A preview of another pack is
// decoded on demand and trimmed again by `trimCache()` a little later.
import Foundation
import SlapCore
@preconcurrency import SlapAudio

/// What pickers show (PackLibrary.summaries / issues after a scan).
struct PackIndexSnapshot: Sendable, Equatable {
    var summaries: [PackSummary]
    var issues: [PackLoadIssue]
}

/// Result of loading the slap pack for a requested id.
struct SlapPackLoad: Sendable {
    var requested: String
    /// The pack actually loaded (requested, else PackFormat.defaultSlapPackID, else the first slap-capable pack).
    var id: String?
    var pack: SoundPack?
    var name: String?
    /// Every candidate failed (or no pack has slap sounds).
    var failure: String?
    /// Some clips of the loaded pack could not be decoded (it still plays the others).
    var preloadProblem: String?
    var decodedFiles = 0
    /// Clips of the pack (decodedFiles of them were preloaded; the rest decode when first played).
    var totalFiles = 0
    var cachedBytes = 0
}

enum PackImportOutcome: Sendable {
    case imported(plan: PackImportPlan, result: ImportResult, index: PackIndexSnapshot)
    case failed(plan: PackImportPlan?, error: String, index: PackIndexSnapshot)
}

final class PackService: @unchecked Sendable {
    /// Decoded audio preloaded for the slap pack at most (≈ 170 s of clips; every built-in pack is far below).
    static let preloadBudgetBytes = 64 * 1_000_000
    /// Decoded audio preloaded for the event modes at most (the built-in event clips are far below).
    static let eventPreloadBudgetBytes = 24 * 1_000_000

    let queue = DispatchQueue(label: "slapper.packs", qos: .userInitiated)
    let roots: [PackRoot]
    let userRoot: URL
    private let sound: SoundEngine
    // Queue-confined.
    private var library: PackLibrary?
    private var activeURLs: Set<URL> = []
    /// Files of the enabled event modes (kept decoded next to the slap pack).
    private var eventURLs: Set<URL> = []

    init(roots: [PackRoot], userRoot: URL, sound: SoundEngine) {
        self.roots = roots
        self.userRoot = userRoot
        self.sound = sound
    }

    // MARK: - On `queue` only

    /// Scans (first call) or rescans every root.
    func rescan() -> PackIndexSnapshot {
        if library == nil {
            library = PackLibrary(roots: roots)
        } else {
            library?.rescan()
        }
        return snapshot()
    }

    func snapshot() -> PackIndexSnapshot {
        let lib = ensureLibrary()
        return PackIndexSnapshot(summaries: lib.summaries, issues: lib.issues)
    }

    /// Loads, validates and decodes the slap pack for `requested` (with the PackLibrary fallbacks) and evicts
    /// every other decoded clip.
    func loadSlapPack(_ requested: String) -> SlapPackLoad {
        let lib = ensureLibrary()
        var out = SlapPackLoad(requested: requested)
        var candidates: [String] = []
        var ordered: [String] = []
        if let resolved = lib.resolveSlapPackID(requested) { ordered.append(resolved) }
        ordered.append(PackFormat.defaultSlapPackID)
        ordered += lib.summaries.filter(\.hasSlapSounds).map(\.id)
        for id in ordered where lib.summary(id: id)?.hasSlapSounds == true && !candidates.contains(id) {
            candidates.append(id)
        }
        var errors: [String] = []
        for id in candidates {
            do {
                let pack = try lib.pack(id: id)
                let urls = pack.allURLs
                activeURLs = Set(urls)
                sound.evictCache(keeping: activeURLs.union(eventURLs))
                var preloaded = 0
                for url in urls {
                    guard sound.cachedBytes < Self.preloadBudgetBytes else { break }
                    do { try sound.preload([url]) } catch { if out.preloadProblem == nil { out.preloadProblem = "\(error)" } }
                    preloaded += 1
                }
                out.id = id
                out.pack = pack
                out.name = lib.summary(id: id)?.name ?? pack.manifest.name
                out.decodedFiles = preloaded
                out.totalFiles = urls.count
                out.cachedBytes = sound.cachedBytes
                out.failure = nil
                return out
            } catch {
                errors.append("\(id): \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            }
        }
        activeURLs = []
        sound.evictCache(keeping: eventURLs)
        out.failure = errors.isEmpty ? "沒有可用的拍打音效包" : errors.joined(separator: "; ")
        return out
    }

    /// A preview plan for pack `id` with the current settings (a fresh planner: no heat or combo state).
    func previewPlan(id: String, settings: SlapperSettings) -> Result<SlapPlan, PackServiceError> {
        let lib = ensureLibrary()
        guard lib.summary(id: id) != nil else { return .failure(.message("找不到音效包：\(id)")) }
        do {
            let pack = try lib.pack(id: id)
            var planner = SlapPlanner(pack: pack, options: SlapPlannerOptions(settings: settings, packID: id, pack: pack))
            return .success(planner.preview())
        } catch {
            return .failure(.message((error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
    }

    /// Drops decoded clips that do not belong to the loaded slap pack (after previews of other packs).
    func trimCache() -> Int {
        sound.evictCache(keeping: activeURLs.union(eventURLs))
        return sound.cachedBytes
    }

    /// Every valid pack (manifests validated, nothing decoded): the SoundResolver of the event modes.
    func eventPacks() -> [String: SoundPack] {
        let lib = ensureLibrary()
        var packs: [String: SoundPack] = [:]
        for summary in lib.summaries {
            if let pack = try? lib.pack(id: summary.id) { packs[summary.id] = pack }
        }
        return packs
    }

    /// The event modes' files: decode the new ones (within eventPreloadBudgetBytes, the rest decode when first
    /// played) and release the ones no longer needed. Returns (decoded, total, first problem).
    func setEventURLs(_ urls: [URL]) -> (decoded: Int, total: Int, problem: String?) {
        let wanted = Set(urls)
        if wanted != eventURLs {
            eventURLs = wanted
            sound.evictCache(keeping: activeURLs.union(eventURLs))
        }
        var decoded = 0
        var problem: String?
        let start = sound.cachedBytes
        for url in urls {
            guard sound.cachedBytes - start < Self.eventPreloadBudgetBytes else { break }
            do { try sound.preload([url]) } catch { if problem == nil { problem = "\(url.lastPathComponent): \(error)" } }
            decoded += 1
        }
        return (decoded, urls.count, problem)
    }

    func importPacks(_ urls: [URL], suggestedName: String) -> PackImportOutcome {
        let lib = ensureLibrary()
        var existing = Set(lib.summaries.map(\.id))
        // Folders already in the user root (also broken or half-imported ones) are taken names too.
        if let names = try? FileManager.default.contentsOfDirectory(atPath: userRoot.path) { existing.formUnion(names) }
        let plan = PackImportPlanner.plan(items: urls, suggestedName: suggestedName, existingIDs: existing)
        do {
            let result = try PackImporter.perform(plan, intoUserPacks: userRoot)
            return .imported(plan: plan, result: result, index: rescan())
        } catch {
            return .failed(plan: plan, error: (error as? LocalizedError)?.errorDescription ?? "\(error)", index: rescan())
        }
    }

    /// Moves a user pack to the Trash (PackImporter.remove refuses anything outside the user packs folder).
    func removePack(id: String) -> Result<PackIndexSnapshot, PackServiceError> {
        let lib = ensureLibrary()
        guard let summary = lib.summary(id: id), summary.isDeletable else {
            return .failure(.message("只能刪除匯入的音效包"))
        }
        do {
            try PackImporter.remove(packDirectory: summary.directory, userPacksRoot: userRoot)
            return .success(rescan())
        } catch {
            return .failure(.message((error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
    }

    private func ensureLibrary() -> PackLibrary {
        if let library { return library }
        let lib = PackLibrary(roots: roots)
        library = lib
        return lib
    }
}

enum PackServiceError: Error, Sendable {
    case message(String)

    var text: String {
        switch self {
        case .message(let m): m
        }
    }
}
