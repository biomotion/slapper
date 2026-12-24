// PacksFixture.swift — throwaway folder trees for the Packs tests (fake audio files: the SlapCore side never
// decodes audio). Separate from SoundPackTests' TempPack so the Packs tests own their helper.
import Foundation
@testable import SlapCore

struct PacksFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("slapcore-packs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }

    /// Creates `relative` (and its parent folders) with a few placeholder bytes, or `bytes` of zeros.
    @discardableResult
    func file(_ relative: String, bytes: Int? = nil) throws -> URL {
        let u = url(relative)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (bytes.map { Data(count: $0) } ?? Data("RIFF".utf8)).write(to: u)
        return u
    }

    /// A sparse file of `size` bytes (no disk space used on APFS).
    @discardableResult
    func sparseFile(_ relative: String, size: UInt64) throws -> URL {
        let u = try file(relative, bytes: 0)
        let h = try FileHandle(forWritingTo: u)
        try h.truncate(atOffset: size)
        try h.close()
        return u
    }

    @discardableResult
    func folder(_ relative: String) throws -> URL {
        let u = url(relative)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// A pack folder `<relative>/` with manifest.json `json` and placeholder `files`.
    @discardableResult
    func pack(_ relative: String, json: String, files: [String]) throws -> URL {
        let dir = try folder(relative)
        for f in files { try file("\(relative)/\(f)") }
        try Data(json.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }

    /// A pack whose groups are `groups` (key → files); every file is created.
    @discardableResult
    func pack(_ relative: String, id: String? = nil, name: String, groups: [String: [String]],
              configure: (inout SoundPackManifest) -> Void = { _ in }) throws -> URL {
        let dir = try folder(relative)
        var m = SoundPackManifest(id: id ?? (relative as NSString).lastPathComponent, name: name,
                                  groups: groups.mapValues { SoundGroup(files: $0) })
        configure(&m)
        for f in Set(groups.values.flatMap { $0 }) { try file("\(relative)/\(f)") }
        try JSONEncoder().encode(m).write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

/// The error a pack folder fails with, nil if it loads.
func packsLoadError(_ dir: URL) -> SoundPackError? {
    do { _ = try SoundPack(directory: dir); return nil } catch { return error as? SoundPackError }
}

/// The manifestInvalid reason, nil if the pack loads or fails differently.
func packsInvalidReason(_ dir: URL) -> String? {
    if case .manifestInvalid(let why)? = packsLoadError(dir) { return why }
    return nil
}
