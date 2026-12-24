// SettingsCodecV2Tests.swift — encode / lenient decode of "settings.v2" (docs/ARCHITECTURE.md §6).
import Foundation
import Testing
@testable import SlapCore

private typealias F = SettingsV2Fixture

@Suite("SettingsCodecV2 encode/decode")
struct SettingsCodecV2Tests {
    @Test("keys and constants")
    func constants() {
        #expect(SettingsCodecV2.key == "settings.v2")
        #expect(SettingsCodecV2.legacyKey == "settings.v1")
    }

    @Test("the fixture is valid: in range and different from the defaults in every section")
    func fixtureIsValid() {
        let s = F.custom()
        #expect(s.sanitized() == s)
        let custom = F.tree(s), defaults = F.tree(SlapperSettings())
        for section in defaults.keys where section != "schemaVersion" {
            #expect(!F.jsonEqual(custom[section], defaults[section]), "section \(section) equals the defaults")
        }
    }

    // MARK: Garbage and fresh install

    @Test("nil, empty and non-object data decode to a fresh install",
          arguments: ["", "garbage", "{", "[1,2]", "\"settings\"", "42", "true", "null", "{}", "{\"unknown\":1}"])
    func garbage(_ json: String) {
        #expect(SettingsCodecV2.decode(F.data(json)) == SlapperSettings())
    }

    @Test("nil data is a fresh install")
    func nilData() {
        #expect(SettingsCodecV2.decode(nil) == SlapperSettings())
    }

    // MARK: Round trip

    @Test("round trip: decode(encode(s)) == s for the defaults and a fully customised document")
    func roundTrip() throws {
        for s in [SlapperSettings(), F.custom()] {
            let data = try #require(SettingsCodecV2.encode(s))
            #expect(SettingsCodecV2.decode(data) == s)
        }
    }

    @Test("encode writes sorted keys deterministically (dictionaries included)")
    func sortedKeys() throws {
        let data = try #require(SettingsCodecV2.encode(F.custom()))
        #expect(SettingsCodecV2.encode(F.custom()) == data)
        let text = try #require(String(data: data, encoding: .utf8))
        let order = ["advanced", "antiTheft", "general", "lid", "lidEffects", "motionCues", "packs", "power",
                     "schemaVersion", "slap", "usb"]
        let positions = order.compactMap { text.range(of: "\"\($0)\":")?.lowerBound }
        #expect(positions.count == order.count && positions == positions.sorted())
        let custom = try #require(text.range(of: "\"custom-x\":{"))
        let whiny = try #require(text.range(of: "\"whiny\":{"))
        #expect(custom.lowerBound < whiny.lowerBound)
    }

    @Test("encode sanitises first: non-finite and out-of-range values never fail encoding")
    func encodeSanitises() throws {
        var s = F.custom()
        s.general.masterVolume = .nan
        s.slap.cooldown = .infinity
        s.motionCues.size = 1000
        let data = try #require(SettingsCodecV2.encode(s))
        let back = SettingsCodecV2.decode(data)
        #expect(back.general.masterVolume == 0.8 && back.slap.cooldown == 1.0 && back.motionCues.size == 64)
        #expect(back == s.sanitized())
    }

    @Test("a document through the merge path keeps every value exactly (JSONSerialization precision)")
    func mergePathPrecision() throws {
        var tree = F.tree(F.custom())
        tree = F.setting(nil, at: ["general", "dynamicVolume"], in: tree)    // forces the slow path
        var expected = F.custom()
        expected.general.dynamicVolume = true
        let back = SettingsCodecV2.decode(F.data(tree))
        #expect(back == expected)
        #expect(back.slap.sensitivity == 1.0 / 3.0)
    }

    // MARK: Missing keys

    @Test("a missing key (any leaf, any section) keeps that field's default and nothing else")
    func missingLeaf() throws {
        let custom = F.tree(F.custom()), defaults = F.tree(SlapperSettings())
        let paths = F.leafPaths(custom)
        #expect(paths.count > 80)
        for path in paths {
            let stored = F.setting(nil, at: path, in: custom)
            var expected = try F.exact(F.setting(F.value(at: path, in: defaults), at: path, in: custom))
            if path == ["usb", "followSlapPack"] {
                // Phase C rule (FollowSlapPackTests): a document without the key keeps an explicitly chosen USB pack.
                expected.usb.followSlapPack = F.custom().usb.packID == USBModeSettings().packID
            }
            #expect(SettingsCodecV2.decode(F.data(stored)) == expected, "missing \(path.joined(separator: "."))")
        }
    }

    @Test("a missing object (whole section or sub-object) keeps its defaults and nothing else")
    func missingObject() throws {
        let custom = F.tree(F.custom()), defaults = F.tree(SlapperSettings())
        let paths = F.objectPaths(custom)
        #expect(paths.contains(["general"]) && paths.contains(["lidEffects", "custom"]) && paths.contains(["packs", "overrides"]))
        for path in paths {
            let stored = F.setting(nil, at: path, in: custom)
            var expected = try F.exact(F.setting(F.value(at: path, in: defaults), at: path, in: custom))
            if path == ["usb", "followSlapPack"] {
                // Phase C rule (FollowSlapPackTests): a document without the key keeps an explicitly chosen USB pack.
                expected.usb.followSlapPack = F.custom().usb.packID == USBModeSettings().packID
            }
            #expect(SettingsCodecV2.decode(F.data(stored)) == expected, "missing \(path.joined(separator: "."))")
        }
    }

    @Test("one missing key per section, all at once (a partial document from an older build)")
    func onePerSection() {
        let removed: [[String]] = [["general", "menuBarDisplay"], ["slap", "cooldown"], ["packs", "hiddenPackIDs"],
                                   ["usb", "volume"], ["lid", "closeSound"], ["lidEffects", "style"],
                                   ["power", "chargerRules"], ["antiTheft", "selfieCount"], ["motionCues", "look"],
                                   ["advanced", "arbiterWindow"], ["schemaVersion"]]
        var tree = F.tree(F.custom())
        for path in removed { tree = F.setting(nil, at: path, in: tree) }
        var expected = F.custom()
        let d = SlapperSettings()
        expected.general.menuBarDisplay = d.general.menuBarDisplay
        expected.slap.cooldown = d.slap.cooldown
        expected.packs.hiddenPackIDs = d.packs.hiddenPackIDs
        expected.usb.volume = d.usb.volume
        expected.lid.closeSound = d.lid.closeSound
        expected.lidEffects.style = d.lidEffects.style
        expected.power.chargerRules = d.power.chargerRules
        expected.antiTheft.selfieCount = d.antiTheft.selfieCount
        expected.motionCues.look = d.motionCues.look
        expected.advanced.arbiterWindow = d.advanced.arbiterWindow
        #expect(SettingsCodecV2.decode(F.data(tree)) == expected)
    }

    // MARK: Wrong types

    @Test("\"cooldown\": \"fast\" only resets the cooldown")
    func cooldownFast() {
        let tree = F.setting("fast", at: ["slap", "cooldown"], in: F.tree(F.custom()))
        var expected = F.custom()
        expected.slap.cooldown = 1.0
        #expect(SettingsCodecV2.decode(F.data(tree)) == expected)
    }

    @Test("a wrong-typed leaf (any leaf) keeps that field's default and nothing else")
    func wrongTypedLeaf() throws {
        let custom = F.tree(F.custom()), defaults = F.tree(SlapperSettings())
        for path in F.leafPaths(custom) {
            let bad = F.wrongType(for: F.value(at: path, in: custom)!)
            let stored = F.setting(bad, at: path, in: custom)
            let expected = try F.exact(F.setting(F.value(at: path, in: defaults), at: path, in: custom))
            #expect(SettingsCodecV2.decode(F.data(stored)) == expected, "wrong type at \(path.joined(separator: "."))")
        }
    }

    @Test("a wrong-typed object (section or sub-object replaced by a scalar, array or null) keeps its defaults")
    func wrongTypedObject() throws {
        let custom = F.tree(F.custom()), defaults = F.tree(SlapperSettings())
        for path in F.objectPaths(custom) {
            for bad in [7, "x", [1, 2], NSNull()] as [Any] {
                let stored = F.setting(bad, at: path, in: custom)
                let expected = try F.exact(F.setting(F.value(at: path, in: defaults), at: path, in: custom))
                #expect(SettingsCodecV2.decode(F.data(stored)) == expected, "\(bad) at \(path.joined(separator: "."))")
            }
        }
    }

    @Test("one broken leaf in every section at once: each falls back on its own")
    func brokenEverywhere() {
        let broken: [([String], Any)] = [(["general", "masterVolume"], "loud"), (["slap", "cooldown"], "fast"),
                                         (["packs", "hiddenPackIDs"], 3), (["usb", "enabled"], "yes"),
                                         (["lid", "openSound"], ["pack": ["id": 5]]), (["lidEffects", "custom", "tilt"], [1]),
                                         (["power", "volume"], NSNull()), (["antiTheft", "selfieCount"], 2.5),
                                         (["motionCues", "dotsPerSide"], "many"), (["advanced", "reportIntervalUS"], 1e300)]
        var tree = F.tree(F.custom())
        for (path, value) in broken { tree = F.setting(value, at: path, in: tree) }
        var expected = F.custom()
        let d = SlapperSettings()
        expected.general.masterVolume = d.general.masterVolume
        expected.slap.cooldown = d.slap.cooldown
        expected.packs.hiddenPackIDs = d.packs.hiddenPackIDs
        expected.usb.enabled = d.usb.enabled
        expected.lid.openSound = d.lid.openSound
        expected.lidEffects.custom.tilt = d.lidEffects.custom.tilt
        expected.power.volume = d.power.volume
        expected.antiTheft.selfieCount = d.antiTheft.selfieCount
        expected.motionCues.dotsPerSide = d.motionCues.dotsPerSide
        expected.advanced.reportIntervalUS = d.advanced.reportIntervalUS
        #expect(SettingsCodecV2.decode(F.data(tree)) == expected)
    }

    @Test("null for a nil-able field means nil; null for a required field keeps the default")
    func nulls() {
        var tree = F.tree(F.custom())
        tree = F.setting(NSNull(), at: ["general", "onboardingIntent"], in: tree)
        tree = F.setting(NSNull(), at: ["slap", "playModeOverride"], in: tree)
        tree = F.setting(NSNull(), at: ["slap", "comboFlash"], in: tree)
        var expected = F.custom()
        expected.general.onboardingIntent = nil
        expected.slap.playModeOverride = nil
        expected.slap.comboFlash = false
        #expect(SettingsCodecV2.decode(F.data(tree)) == expected)
    }

    // MARK: Unknown enum values and unknown keys

    @Test("unknown enum values fall back to the default; siblings are kept")
    func unknownEnums() {
        let unknown: [[String]] = [["motionCues", "look"], ["general", "menuBarDisplay"], ["general", "onboardingIntent"],
                                   ["slap", "playModeOverride"], ["lidEffects", "style"], ["lidEffects", "customization"],
                                   ["antiTheft", "siren"], ["motionCues", "sensitivity"], ["advanced", "detectorEngine"]]
        var tree = F.tree(F.custom())
        for path in unknown { tree = F.setting("rainbow", at: path, in: tree) }
        tree = F.setting("rainbow", at: ["packs", "overrides", "whiny", "playMode"], in: tree)
        var expected = F.custom()
        let d = SlapperSettings()
        expected.motionCues.look = d.motionCues.look
        expected.general.menuBarDisplay = d.general.menuBarDisplay
        expected.general.onboardingIntent = nil
        expected.slap.playModeOverride = nil
        expected.lidEffects.style = d.lidEffects.style
        expected.lidEffects.customization = d.lidEffects.customization
        expected.antiTheft.siren = d.antiTheft.siren
        expected.motionCues.sensitivity = d.motionCues.sensitivity
        expected.advanced.detectorEngine = d.advanced.detectorEngine
        expected.packs.overrides["whiny"]?.playMode = nil
        #expect(SettingsCodecV2.decode(F.data(tree)) == expected)
    }

    @Test("\"look\": \"rainbow\" alone resets only the look")
    func rainbow() {
        let json = #"{"motionCues":{"look":"rainbow","size":20,"enabled":true}}"#
        let s = SettingsCodecV2.decode(F.data(json))
        var expected = SlapperSettings()
        expected.motionCues.size = 20
        expected.motionCues.enabled = true
        #expect(s == expected)
    }

    @Test("unknown keys at every level are dropped")
    func unknownKeys() throws {
        var tree = F.tree(F.custom())
        tree["futureSection"] = ["flag": true]
        tree = F.setting(42, at: ["general", "futureFlag"], in: tree)
        tree = F.setting(["x": 1], at: ["lidEffects", "custom", "futureMultiplier"], in: tree)
        var rules = try #require(F.value(at: ["usb", "rules"], in: tree) as? [F.Object])
        rules[0]["futureField"] = "x"
        tree = F.setting(rules, at: ["usb", "rules"], in: tree)
        // A broken leaf as well, so the leaf-by-leaf path sees the unknown keys too.
        let slow = F.setting("fast", at: ["slap", "cooldown"], in: tree)
        #expect(SettingsCodecV2.decode(F.data(tree)) == F.custom())
        var expected = F.custom()
        expected.slap.cooldown = 1.0
        let decoded = SettingsCodecV2.decode(F.data(slow))
        #expect(decoded == expected)
        let text = String(decoding: try #require(SettingsCodecV2.encode(decoded)), as: UTF8.self)
        #expect(!text.contains("future"))
    }

    @Test("schemaVersion: a newer or broken value decodes into this build's schema")
    func schemaVersion() {
        for value in [99, -1, "two", NSNull()] as [Any] {
            let tree = F.setting(value, at: ["schemaVersion"], in: F.tree(F.custom()))
            #expect(SettingsCodecV2.decode(F.data(tree)) == F.custom())
        }
    }

    // MARK: SoundRef leaves

    @Test("SoundRef values replace the default whole (never merged key by key), on every decode path")
    func soundRefsAreLeaves() {
        let lid: [String: Any] = ["openSound": ["pack": ["id": "custom-x"]],                 // key nil, not lid.open
                                  "closeSound": ["none": [String: Any]()]]
        let power: [String: Any] = ["connectSound": ["file": ["packID": "custom-x", "file": "p.caf"]],
                                    "disconnectSound": ["packDefault": [String: Any]()]]
        let stored: [String: Any] = ["lid": lid, "power": power]
        for extra in [nil, "fast"] as [String?] {                               // merge path, then leaf path
            var tree = stored
            if let extra { tree = F.setting(extra, at: ["slap", "cooldown"], in: tree) }
            let s = SettingsCodecV2.decode(F.data(tree))
            #expect(s.lid.openSound == .pack(id: "custom-x", key: nil))
            #expect(s.lid.closeSound == SoundRef.none)
            #expect(s.power.connectSound == .file(packID: "custom-x", file: "p.caf"))
            #expect(s.power.disconnectSound == .packDefault)
        }
    }

    @Test("a malformed SoundRef keeps the slot default", arguments: [
        #"{"pack":{"id":5}}"#, #"{"pack":{}}"#, #"{"bogus":{}}"#, #"{"none":{},"packDefault":{}}"#, #"{}"#, #""none""#,
    ])
    func malformedSoundRef(_ ref: String) {
        let json = #"{"lid":{"creakEnabled":true,"openSound":"# + ref + "}}"
        let s = SettingsCodecV2.decode(F.data(json))
        #expect(s.lid.openSound == SlapperSettings().lid.openSound)
        #expect(s.lid.creakEnabled)
    }

    // MARK: Arrays

    @Test("bad rule elements are dropped one by one; good and partial ones are kept in order")
    func badRuleElements() throws {
        var tree = F.tree(F.custom())
        var rules = try #require(F.value(at: ["usb", "rules"], in: tree) as? [Any])
        let good1 = rules[0], good2 = rules[1]
        rules = [good1,
                 ["name": "壞音量", "volume": "loud"],                       // wrong type → dropped
                 5,                                                           // not an object → dropped
                 ["id": "not-a-uuid", "name": "壞 ID"],                      // invalid UUID → dropped
                 ["name": "部分", "match": ["productName": "Hub"]] as [String: Any],   // partial → kept with defaults
                 ["name": "壞聲音", "attach": ["bogus": [String: Any]()]] as [String: Any], // bad SoundRef → .packDefault
                 NSNull(),
                 good2]
        tree = F.setting(rules, at: ["usb", "rules"], in: tree)
        var chargers = try #require(F.value(at: ["power", "chargerRules"], in: tree) as? [Any])
        chargers.insert(["volume": [0.5]], at: 0)
        tree = F.setting(chargers, at: ["power", "chargerRules"], in: tree)

        let s = SettingsCodecV2.decode(F.data(tree))
        #expect(s.usb.rules.map(\.name) == ["隨身碟", "部分", "壞聲音", "滑鼠"])
        try #require(s.usb.rules.count == 4)
        #expect(s.usb.rules[0] == F.custom().usb.rules[0] && s.usb.rules[3] == F.custom().usb.rules[1])
        #expect(s.usb.rules[1].match.productName == "Hub" && s.usb.rules[1].volume == 1 && s.usb.rules[1].enabled)
        #expect(s.usb.rules[2].attach == .packDefault)
        #expect(s.power.chargerRules == F.custom().power.chargerRules)
        // Everything outside the arrays is untouched.
        var rest = s
        rest.usb.rules = F.custom().usb.rules
        #expect(rest == F.custom())
    }

    @Test("bad elements of string lists are dropped individually")
    func badStringElements() {
        let json = #"{"packs":{"hiddenPackIDs":["a",5,"b",null,{"x":1},"c"]},"general":{"acknowledgedPackWarnings":[true,"scream"]}}"#
        let s = SettingsCodecV2.decode(F.data(json))
        #expect(s.packs.hiddenPackIDs == ["a", "b", "c"])
        #expect(s.general.acknowledgedPackWarnings == ["scream"])
    }

    @Test("many rules with every third one broken: the rest survive in order")
    func manyRules() {
        let rules: [Any] = (0..<300).map { i -> Any in
            i % 3 == 1 ? ["name": "r\(i)", "enabled": "maybe"] : ["name": "r\(i)"]
        }
        let usb: [String: Any] = ["enabled": true, "rules": rules]
        let s = SettingsCodecV2.decode(F.data(["usb": usb] as [String: Any]))
        #expect(s.usb.enabled)
        #expect(s.usb.rules.map(\.name) == (0..<300).filter { $0 % 3 != 1 }.map { "r\($0)" })
    }

    // MARK: Maps

    @Test("pack overrides: a bad field drops only that field; a bad entry drops only that entry")
    func overrides() {
        let json = #"""
        {"packs":{"overrides":{"whiny":{"gain":"x","playMode":"combo"},"man":{"gain":1.5},"fart":5,
                               "../bad":{"gain":1},"goat":{"playMode":"rainbow","gain":0.5}}}}
        """#
        let s = SettingsCodecV2.decode(F.data(json))
        #expect(s.packs.overrides.keys.sorted() == ["goat", "man", "whiny"])
        #expect(s.packs.overrides["whiny"]?.gain == nil && s.packs.overrides["whiny"]?.playMode == .combo)
        #expect(s.packs.overrides["man"]?.gain == 1.5)
        #expect(s.packs.overrides["goat"]?.gain == 0.5 && s.packs.overrides["goat"]?.playMode == nil)
    }

    @Test("decode sanitises: out-of-range stored values are clamped, unrepresentable ones keep the default")
    func decodeClamps() {
        let json = #"""
        {"slap":{"cooldown":10,"sensitivity":-1,"packID":".hidden"},"advanced":{"reportIntervalUS":99999999},
         "antiTheft":{"selfieCount":1e300,"maxAlarmSeconds":1},"lid":{"openTriggerAngle":60,"closeTriggerAngle":30}}
        """#
        let s = SettingsCodecV2.decode(F.data(json))
        #expect(s.slap.cooldown == 3 && s.slap.sensitivity == 0 && s.slap.packID == "whiny")
        #expect(s.advanced.reportIntervalUS == 20000)
        #expect(s.antiTheft.selfieCount == 3 && s.antiTheft.maxAlarmSeconds == 10)
        #expect(s.lid.closeTriggerAngle == 30 && s.lid.openTriggerAngle == 20)
    }

    @Test("an M1 v1 document stored under the v2 key is read leniently (no matching fields → defaults)")
    func v1DocumentUnderV2Key() {
        let v1 = #"{"cooldown":0.75,"enabled":false,"masterVolume":0.3,"packID":"default","reportIntervalUS":1250,"sensitivity":"high"}"#
        #expect(SettingsCodecV2.decode(F.data(v1)) == SlapperSettings())
    }
}
