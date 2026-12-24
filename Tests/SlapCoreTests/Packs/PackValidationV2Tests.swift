// PackValidationV2Tests.swift — every v2 rule of SoundPack.validateV2 (run by SoundPack.init) and the v2 accessors.
import Foundation
import Testing
@testable import SlapCore

@Suite("Pack validation v2")
struct PackValidationV2Tests {
    /// Loads a one-folder pack with the given top-level JSON members; files a.caf, h.caf, c.caf exist.
    private func reason(_ members: String, groups: String = #""slap": {"files": ["a.caf"]}"#) throws -> String? {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let json = #"{"id": "x", "name": "X", "groups": {\#(groups)}\#(members.isEmpty ? "" : ", " + members)}"#
        let dir = try fx.pack("p", json: json, files: ["a.caf", "h.caf", "c.caf"])
        if let why = packsInvalidReason(dir) { return why }
        if let other = packsLoadError(dir) { return "unexpected \(other)" }
        return nil
    }

    @Test("combo: thresholds strictly increasing, first ≥ 2, 1…16 tiers")
    func comboThresholds() throws {
        #expect(try reason(#""combo": {"tierThresholds": [2, 4, 8], "koMinTier": 3, "heavyFromTier": 3}"#) == nil)
        #expect(try reason(#""combo": {"tierThresholds": [2, 2, 3], "koMinTier": 1}"#)?.contains("strictly increasing") == true)
        #expect(try reason(#""combo": {"tierThresholds": [3, 2], "koMinTier": 1}"#)?.contains("combo.tierThresholds") == true)
        #expect(try reason(#""combo": {"tierThresholds": [1, 2], "koMinTier": 1}"#)?.contains("combo.tierThresholds[0]") == true)
        #expect(try reason(#""combo": {"tierThresholds": []}"#)?.contains("1...16 tiers") == true)
        let seventeen = (2...18).map(String.init).joined(separator: ",")
        #expect(try reason(#""combo": {"tierThresholds": [\#(seventeen)]}"#)?.contains("1...16 tiers") == true)
        let sixteen = (2...17).map(String.init).joined(separator: ",")
        #expect(try reason(#""combo": {"tierThresholds": [\#(sixteen)]}"#) == nil)
        #expect(try reason(#""combo": {}"#) == nil)                                   // all defaults
    }

    @Test("combo: chainWindow, announcer delay/gain and tier references are range-checked")
    func comboRanges() throws {
        #expect(try reason(#""combo": {"chainWindow": 0.1}"#)?.contains("combo.chainWindow") == true)
        #expect(try reason(#""combo": {"chainWindow": 10.5}"#)?.contains("combo.chainWindow") == true)
        #expect(try reason(#""combo": {"chainWindow": 0.2}"#) == nil)
        #expect(try reason(#""combo": {"chainWindow": 10}"#) == nil)
        #expect(try reason(#""combo": {"announcerDelay": -0.1}"#)?.contains("combo.announcerDelay") == true)
        #expect(try reason(#""combo": {"announcerDelay": 2.5}"#)?.contains("combo.announcerDelay") == true)
        #expect(try reason(#""combo": {"announcerGain": 2.01}"#)?.contains("combo.announcerGain") == true)
        #expect(try reason(#""combo": {"announcerGain": 0}"#) == nil)
        #expect(try reason(#""combo": {"heavyFromTier": 9}"#)?.contains("combo.heavyFromTier") == true)   // 8 tiers
        #expect(try reason(#""combo": {"heavyFromTier": 0}"#)?.contains("combo.heavyFromTier") == true)
        #expect(try reason(#""combo": {"heavyFromTier": null}"#) == nil)
        #expect(try reason(#""combo": {"koMinTier": 0}"#)?.contains("combo.koMinTier") == true)
        #expect(try reason(#""combo": {"koMinTier": 9}"#)?.contains("combo.koMinTier") == true)
        #expect(try reason(#""combo": {"tierThresholds": [2, 3], "koMinTier": 2, "heavyFromTier": 2}"#) == nil)
    }

    @Test("escalation: halfLife > 0, resetAfter ≥ halfLife, levels ≥ 1, scale > 0")
    func escalation() throws {
        #expect(try reason(#""escalation": {}"#) == nil)
        #expect(try reason(#""escalation": {"halfLife": 20, "resetAfter": 20, "levels": 1, "scale": 0.5}"#) == nil)
        #expect(try reason(#""escalation": {"halfLife": 0}"#)?.contains("escalation.halfLife") == true)
        #expect(try reason(#""escalation": {"halfLife": -5}"#)?.contains("escalation.halfLife") == true)
        #expect(try reason(#""escalation": {"halfLife": 30, "resetAfter": 29}"#)?.contains("escalation.resetAfter") == true)
        #expect(try reason(#""escalation": {"levels": 0}"#)?.contains("escalation.levels") == true)
        #expect(try reason(#""escalation": {"scale": 0}"#)?.contains("escalation.scale") == true)
        #expect(try reason(#""escalation": {"scale": -1}"#)?.contains("escalation.scale") == true)
    }

    @Test("an explicit play mode needs the groups it plays")
    func playModeGroups() throws {
        let tapOnly = #""slap.tap": {"files": ["a.caf"]}"#
        #expect(try reason(#""playMode": "escalation""#) == nil)
        #expect(try reason(#""playMode": "forceOrdered""#) == nil)
        #expect(try reason(#""playMode": "escalation""#, groups: tapOnly)?.contains(#"needs a non-empty "slap" group"#) == true)
        #expect(try reason(#""playMode": "forceOrdered""#, groups: tapOnly + #", "slap": {"files": []}"#)?
            .contains("forceOrdered") == true)
        #expect(try reason(#""playMode": "combo""#)?.contains("combo.hit") == true)
        #expect(try reason(#""playMode": "combo""#, groups: #""combo.tier1": {"files": ["a.caf"]}"#)?.contains("combo.hit") == true)
        #expect(try reason(#""playMode": "combo""#, groups: #""combo.hit": {"files": ["h.caf"]}"#) == nil)
        #expect(try reason(#""playMode": "combo""#, groups: #""combo.hit.heavy": {"files": ["h.caf"]}"#) == nil)
        #expect(try reason(#""playMode": "tiered""#, groups: #""usb.attach": {"files": ["a.caf"]}"#) == nil)
        #expect(try reason(#""playMode": "random""#, groups: #""usb.attach": {"files": ["a.caf"]}"#) == nil)
        // Inferred modes are never rejected (a combo.tier-only pack infers .combo and still loads).
        #expect(try reason("", groups: #""combo.tier1": {"files": ["a.caf"]}"#) == nil)
    }

    @Test("loop groups must list a file; explicit loop overrides the key")
    func loopGroups() throws {
        let base = #""slap": {"files": ["a.caf"]}, "#
        #expect(try reason("", groups: base + #""lid.creak": {"files": []}"#)?.contains("groups.lid.creak") == true)
        #expect(try reason("", groups: base + #""alarm.siren2": {"files": []}"#)?.contains("loop group") == true)
        #expect(try reason("", groups: base + #""lid.creak": {"files": [], "loop": false}"#) == nil)
        #expect(try reason("", groups: base + #""hum": {"files": [], "loop": true}"#)?.contains("groups.hum") == true)
        #expect(try reason("", groups: base + #""lid.creak": {"files": ["c.caf"]}"#) == nil)
    }

    @Test("credits must be a contained relative path; existence is not required")
    func credits() throws {
        #expect(try reason(#""credits": "CREDITS.md""#) == nil)
        #expect(try reason(#""credits": "docs/CREDITS.md""#) == nil)
        #expect(try reason(#""credits": "../CREDITS.md""#)?.contains("credits") == true)
        #expect(try reason(#""credits": "/etc/hosts""#)?.contains("credits") == true)
        #expect(try reason(#""credits": "~/x.md""#)?.contains("credits") == true)
        #expect(try reason(#""credits": """#)?.contains("credits") == true)
    }

    @Test("v1 rules still run first and v2 runs for in-memory manifests too")
    func inMemory() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let dir = try fx.folder("mem")
        try fx.file("mem/a.caf")
        var m = SoundPackManifest(id: "m", name: "M", groups: ["slap": SoundGroup(files: ["a.caf"])])
        m.escalation = EscalationConfig()
        m.escalation?.halfLife = 0
        #expect(throws: SoundPackError.manifestInvalid("escalation.halfLife must be > 0 (got 0.0)")) {
            try SoundPack(directory: dir, manifest: m)
        }
        m.escalation = nil
        m.groups["slap"] = SoundGroup(files: ["missing.caf"])
        #expect(throws: SoundPackError.fileMissing("missing.caf")) { try SoundPack(directory: dir, manifest: m) }
    }

    @Test("accessors: effectivePlayMode, formatVersion, isLoop, keys")
    func accessors() throws {
        let fx = try PacksFixture(); defer { fx.cleanup() }
        let dir = try fx.pack("acc", json: """
        {"formatVersion": 2, "id": "acc", "name": "Acc",
         "groups": {"slap.punch": {"files": ["p.caf"]}, "slap": {"files": ["a.caf"], "loop": true},
                    "lid.creak": {"files": ["c.caf"], "loop": false}, "alarm.siren3": {"files": ["s.caf"]},
                    "usb.attach": {"files": []}, "lid.open": {"files": ["a.caf"]}}}
        """, files: ["p.caf", "a.caf", "c.caf", "s.caf"])
        let pack = try SoundPack(directory: dir)
        #expect(pack.formatVersion == 2)
        #expect(pack.effectivePlayMode == .tiered)                 // inferred from slap.punch
        #expect(pack.keys == ["alarm.siren3", "lid.creak", "lid.open", "slap", "slap.punch"])
        #expect(pack.isLoop("slap"))                                // explicit true
        #expect(!pack.isLoop("lid.creak"))                          // explicit false beats the key
        #expect(pack.isLoop("alarm.siren3"))                        // by key
        #expect(pack.isLoop("alarm.siren1"))                        // not in the pack: still by key
        #expect(!pack.isLoop("lid.open") && !pack.isLoop("slap.punch"))

        let v1 = try fx.pack("v1", json: #"{"id": "v1", "name": "V1", "playMode": "random", "groups": {"slap.tap": {"files": ["a.caf"]}}}"#,
                             files: ["a.caf"])
        let p1 = try SoundPack(directory: v1)
        #expect(p1.formatVersion == 1)
        #expect(p1.effectivePlayMode == .random)                    // explicit beats inferred .tiered
    }

    @Test("PackFormat.isLoopKey and combo.hit keys")
    func keyHelpers() {
        #expect(PackFormat.isLoopKey("lid.creak") && PackFormat.isLoopKey("lid.creak.slow"))
        #expect(PackFormat.isLoopKey("alarm.siren1") && PackFormat.isLoopKey("alarm.siren3"))
        #expect(!PackFormat.isLoopKey("lid.close") && !PackFormat.isLoopKey("alarm.armed") && !PackFormat.isLoopKey("slap"))
        #expect(SoundPack.isComboHitKey("combo.hit") && SoundPack.isComboHitKey("combo.hit.light"))
        #expect(!SoundPack.isComboHitKey("combo.hitter") && !SoundPack.isComboHitKey("combo.tier1"))
    }
}
