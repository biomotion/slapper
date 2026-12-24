// PlayModeResolutionTests.swift — PlayMode.resolved(forKeys:) (what the 音效包 tab shows from PackSummary.keys)
// agrees with SlapPlanner.resolvedPlayMode (what plays) for every shipped pack and every requested mode.
import Foundation
import Testing
@testable import SlapCore

private let packsRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Packs", isDirectory: true)

@Suite("PlayMode.resolved")
struct PlayModeResolutionTests {
    @Test("built-in packs × every mode: the picker's resolution equals the planner's")
    func builtInPacksAgree() throws {
        let lib = PackLibrary(roots: [PackRoot(url: packsRoot, source: .builtIn)])
        #expect(!lib.summaries.isEmpty)
        for summary in lib.summaries where summary.hasSlapSounds {
            let pack = try lib.pack(id: summary.id)
            for mode in PlayMode.allCases {
                let planner = SlapPlanner(pack: pack, options: SlapPlannerOptions(playMode: mode, masterVolume: 1, cooldown: 1), seed: 1)
                #expect(mode.resolved(forKeys: summary.keys) == planner.resolvedPlayMode, "\(summary.id) \(mode)")
            }
        }
        // A voice pack asked to play combo plays tiered (no combo.hit* clips); the combo pack plays combo.
        let whiny = try #require(lib.summary(id: "whiny"))
        #expect(PlayMode.combo.resolved(forKeys: whiny.keys) == .tiered)
        #expect(PlayMode.escalation.resolved(forKeys: whiny.keys) == .escalation)
        let combo = try #require(lib.summary(id: "combo"))
        #expect(PlayMode.combo.resolved(forKeys: combo.keys) == .combo)
    }

    @Test("fallback rules on bare key sets (prefix chain included)")
    func keySets() {
        let tieredOnly = ["slap.tap", "slap.punch"]
        for mode in [PlayMode.random, .forceOrdered, .escalation, .combo] {
            #expect(mode.resolved(forKeys: tieredOnly) == .tiered, "\(mode)")
        }
        #expect(PlayMode.random.resolved(forKeys: ["slap"]) == .random)
        #expect(PlayMode.combo.resolved(forKeys: ["combo.hit"]) == .combo)          // combo.hit.* → combo.hit
        #expect(PlayMode.combo.resolved(forKeys: ["combo.hit.heavy"]) == .combo)
        #expect(PlayMode.combo.resolved(forKeys: ["combo.tier1", "combo.ko"]) == .tiered)
        #expect(PlayMode.tiered.resolved(forKeys: []) == .tiered)
    }
}
