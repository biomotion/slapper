// TestPaths.swift — the repository root, from this file's location (Tests/SlapperTests/Support/).
import Foundation

enum TestPaths {
    static let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let builtInPacks = repoRoot.appendingPathComponent("Resources/Packs")
}
