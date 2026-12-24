// SettingsSanitizeTests.swift — SlapperSettings.sanitized() ranges, pack IDs, rules, idempotence, and resetAll().
// The ranges are spelled out here (not read from SettingsLimits) so the documented numbers are what is tested.
import Foundation
import Testing
@testable import SlapCore

private typealias F = SettingsV2Fixture

private struct DoubleField {
    var name: String
    var path: WritableKeyPath<SlapperSettings, Double>
    var range: ClosedRange<Double>
}

private struct IntField {
    var name: String
    var path: WritableKeyPath<SlapperSettings, Int>
    var range: ClosedRange<Int>
}

private struct PackIDField {
    var name: String
    var path: WritableKeyPath<SlapperSettings, String>
}

private struct SoundRefField {
    var name: String
    var path: WritableKeyPath<SlapperSettings, SoundRef>
}

private var doubleFields: [DoubleField] {
    [DoubleField(name: "general.masterVolume", path: \.general.masterVolume, range: 0...1),
     DoubleField(name: "slap.sensitivity", path: \.slap.sensitivity, range: 0...1),
     DoubleField(name: "slap.cooldown", path: \.slap.cooldown, range: 0.1...3),
     DoubleField(name: "slap.comboFlashStrength", path: \.slap.comboFlashStrength, range: 0...1),
     DoubleField(name: "usb.volume", path: \.usb.volume, range: 0...1),
     DoubleField(name: "lid.creakVolume", path: \.lid.creakVolume, range: 0...1),
     DoubleField(name: "lid.openCloseVolume", path: \.lid.openCloseVolume, range: 0...1),
     DoubleField(name: "lidEffects.custom.tilt", path: \.lidEffects.custom.tilt, range: 0...2),
     DoubleField(name: "lidEffects.custom.blur", path: \.lidEffects.custom.blur, range: 0...2),
     DoubleField(name: "lidEffects.custom.shade", path: \.lidEffects.custom.shade, range: 0...2),
     DoubleField(name: "lidEffects.engageAngle", path: \.lidEffects.engageAngle, range: 30...130),
     DoubleField(name: "power.volume", path: \.power.volume, range: 0...1),
     DoubleField(name: "antiTheft.armingDelay", path: \.antiTheft.armingDelay, range: 0...300),
     DoubleField(name: "antiTheft.sensitivity", path: \.antiTheft.sensitivity, range: 0...1),
     DoubleField(name: "antiTheft.maxAlarmSeconds", path: \.antiTheft.maxAlarmSeconds, range: 10...600),
     DoubleField(name: "antiTheft.selfieInterval", path: \.antiTheft.selfieInterval, range: 0.5...10),
     DoubleField(name: "motionCues.size", path: \.motionCues.size, range: 6...64),
     DoubleField(name: "motionCues.spread", path: \.motionCues.spread, range: 0...1),
     DoubleField(name: "motionCues.visibility", path: \.motionCues.visibility, range: 0...1),
     DoubleField(name: "advanced.plugImpactSuppression", path: \.advanced.plugImpactSuppression, range: 0...5),
     DoubleField(name: "advanced.impactLookahead", path: \.advanced.impactLookahead, range: 0...0.3),
     DoubleField(name: "advanced.arbiterWindow", path: \.advanced.arbiterWindow, range: 0.25...5),
     DoubleField(name: "advanced.audioIdleSuspendOnBattery", path: \.advanced.audioIdleSuspendOnBattery, range: 5...3600),
     DoubleField(name: "advanced.audioIdleSuspendOnAC", path: \.advanced.audioIdleSuspendOnAC, range: 5...3600)]
}

private var intFields: [IntField] {
    [IntField(name: "antiTheft.selfieCount", path: \.antiTheft.selfieCount, range: 1...10),
     IntField(name: "motionCues.dotsPerSide", path: \.motionCues.dotsPerSide, range: 2...16),
     IntField(name: "advanced.reportIntervalUS", path: \.advanced.reportIntervalUS, range: 1250...20000)]
}

private var packIDFields: [PackIDField] {
    [PackIDField(name: "slap.packID", path: \.slap.packID),
     PackIDField(name: "usb.packID", path: \.usb.packID),
     PackIDField(name: "lid.creakPackID", path: \.lid.creakPackID),
     PackIDField(name: "antiTheft.sirenPackID", path: \.antiTheft.sirenPackID),
     PackIDField(name: "antiTheft.sirenVoicePackID", path: \.antiTheft.sirenVoicePackID)]
}

private var soundRefFields: [SoundRefField] {
    [SoundRefField(name: "lid.openSound", path: \.lid.openSound),
     SoundRefField(name: "lid.closeSound", path: \.lid.closeSound),
     SoundRefField(name: "power.connectSound", path: \.power.connectSound),
     SoundRefField(name: "power.disconnectSound", path: \.power.disconnectSound)]
}

private let invalidPackIDs = ["", ".hidden", "..", "a/b", "/abs", "a:b", String(repeating: "x", count: 65)]
private let validPackIDs = ["whiny", "custom-我的包", "with space", "x.y", "UPPER_case-2", String(repeating: "x", count: 64),
                            String(repeating: "包", count: 64)]

private let invalidRefs: [SoundRef] = [.pack(id: "", key: nil), .pack(id: "../x", key: "lid.open"), .pack(id: ".h", key: nil),
                                       .file(packID: "custom-x", file: "../../etc/passwd"), .file(packID: "custom-x", file: "/abs.caf"),
                                       .file(packID: "custom-x", file: ""), .file(packID: "custom-x", file: "a/../b.caf"),
                                       .file(packID: "custom-x", file: "./a.caf"), .file(packID: "custom-x", file: "a//b.caf"),
                                       .file(packID: "a:b", file: "a.caf")]
private let validRefs: [SoundRef] = [.none, .packDefault, .pack(id: "custom-x", key: nil), .pack(id: "lid", key: "lid.close"),
                                     .file(packID: "custom-x", file: "a.caf"), .file(packID: "custom-x", file: "sub/a b.caf"),
                                     .file(packID: "custom-x", file: "a..b.caf")]

/// Every documented invariant of a sanitised document.
private func checkInvariants(_ s: SlapperSettings, _ comment: String = "") {
    for f in doubleFields {
        #expect(f.range.contains(s[keyPath: f.path]), "\(f.name) = \(s[keyPath: f.path]) \(comment)")
    }
    for f in intFields {
        #expect(f.range.contains(s[keyPath: f.path]), "\(f.name) = \(s[keyPath: f.path]) \(comment)")
    }
    for f in packIDFields {
        #expect(SettingsLimits.isValidPackID(s[keyPath: f.path]), "\(f.name) \(comment)")
    }
    #expect((5...90).contains(s.lid.openTriggerAngle) && (5...90).contains(s.lid.closeTriggerAngle), "\(comment)")
    #expect(s.lid.openTriggerAngle < s.lid.closeTriggerAngle, "\(comment)")
    #expect(s.general.onboardingCompletedVersion >= 0 && s.schemaVersion == SlapperSettings.currentSchemaVersion)
    #expect(F.doubles(in: s).allSatisfy { $0.isFinite }, "\(comment)")
    #expect(Set(s.usb.rules.map(\.id)).count == s.usb.rules.count)
    #expect(Set(s.power.chargerRules.map(\.id)).count == s.power.chargerRules.count)
    #expect(s.usb.rules.allSatisfy { (0...1).contains($0.volume) })
    #expect(s.power.chargerRules.allSatisfy { (0...1).contains($0.volume) })
    #expect(s.packs.overrides.allSatisfy { SettingsLimits.isValidPackID($0.key) && ($0.value.gain.map { (0...2).contains($0) } ?? true) })
    #expect(Set(s.packs.hiddenPackIDs).count == s.packs.hiddenPackIDs.count)
    #expect(Set(s.general.acknowledgedPackWarnings).count == s.general.acknowledgedPackWarnings.count)
}

@Suite("SlapperSettings.sanitized")
struct SettingsSanitizeTests {
    @Test("defaults and the fixture are fixed points")
    func fixedPoints() {
        #expect(SlapperSettings().sanitized() == SlapperSettings())
        #expect(F.custom().sanitized() == F.custom())
        checkInvariants(SlapperSettings())
    }

    @Test("every Double field: below → lower bound, above → upper bound, in range kept, non-finite → default")
    func doubleRanges() {
        let d = SlapperSettings()
        for f in doubleFields {
            let span = f.range.upperBound - f.range.lowerBound
            let cases: [(Double, Double)] = [
                (f.range.lowerBound - span, f.range.lowerBound), (f.range.lowerBound - 1e-9, f.range.lowerBound),
                (f.range.upperBound + 1e-9, f.range.upperBound), (f.range.upperBound * 1000 + 1, f.range.upperBound),
                (-Double.greatestFiniteMagnitude, f.range.lowerBound), (Double.greatestFiniteMagnitude, f.range.upperBound),
                (f.range.lowerBound, f.range.lowerBound), (f.range.upperBound, f.range.upperBound),
                (f.range.lowerBound + span / 3, f.range.lowerBound + span / 3),
                (.nan, d[keyPath: f.path]), (.infinity, d[keyPath: f.path]), (-.infinity, d[keyPath: f.path]),
                (.signalingNaN, d[keyPath: f.path]),
            ]
            for (input, expected) in cases {
                var s = SlapperSettings()
                s[keyPath: f.path] = input
                let out = s.sanitized()
                #expect(out[keyPath: f.path] == expected, "\(f.name): \(input) → \(out[keyPath: f.path]), want \(expected)")
                var rest = out
                rest[keyPath: f.path] = d[keyPath: f.path]
                #expect(rest == d, "\(f.name): sanitising \(input) touched another field")
            }
        }
    }

    @Test("cooldown clamps to 0.1...3 (SlapMac range)", arguments: [(0.0, 0.1), (0.1, 0.1), (0.75, 0.75), (1.0, 1.0),
                                                                    (3.0, 3.0), (3.5, 3.0), (-2.0, 0.1)])
    func cooldown(_ input: Double, _ expected: Double) {
        var s = SlapperSettings()
        s.slap.cooldown = input
        #expect(s.sanitized().slap.cooldown == expected)
    }

    @Test("every Int field clamps to its range")
    func intRanges() {
        let d = SlapperSettings()
        for f in intFields {
            for (input, expected) in [(Int.min, f.range.lowerBound), (f.range.lowerBound - 1, f.range.lowerBound),
                                      (f.range.lowerBound, f.range.lowerBound), (f.range.upperBound, f.range.upperBound),
                                      (f.range.upperBound + 1, f.range.upperBound), (Int.max, f.range.upperBound)] {
                var s = SlapperSettings()
                s[keyPath: f.path] = input
                let out = s.sanitized()
                #expect(out[keyPath: f.path] == expected, "\(f.name): \(input)")
                var rest = out
                rest[keyPath: f.path] = d[keyPath: f.path]
                #expect(rest == d)
            }
        }
    }

    @Test("onboarding version is never negative; schemaVersion is always current")
    func onboardingAndSchema() {
        var s = SlapperSettings()
        s.general.onboardingCompletedVersion = -3
        s.schemaVersion = 7
        let out = s.sanitized()
        #expect(out.general.onboardingCompletedVersion == 0 && out.schemaVersion == 2)
        s.general.onboardingCompletedVersion = 4
        #expect(s.sanitized().general.onboardingCompletedVersion == 4)
    }

    @Test("lid trigger angles: 5...90 and open < close", arguments: [
        // (open, close) → (open, close)
        (20.0, 30.0, 20.0, 30.0), (12.0, 40.0, 12.0, 40.0), (5.0, 90.0, 5.0, 90.0),
        (0.0, 100.0, 5.0, 90.0),                       // both clamped
        (40.0, 30.0, 20.0, 30.0), (30.0, 30.0, 20.0, 30.0), (90.0, 90.0, 80.0, 90.0),
        (50.0, 7.0, 5.0, 7.0),                         // open cannot go 10° below: floor 5
        (5.0, 5.0, 5.0, 15.0), (1.0, 2.0, 5.0, 15.0),  // close at the floor moves up
        (Double.nan, 10.0, 5.0, 10.0),                 // open NaN → default 20 → not below 10 → 5
        (25.0, Double.nan, 25.0, 30.0), (Double.nan, Double.infinity, 20.0, 30.0),
    ])
    func lidAngles(_ open: Double, _ close: Double, _ wantOpen: Double, _ wantClose: Double) {
        var s = SlapperSettings()
        s.lid.openTriggerAngle = open
        s.lid.closeTriggerAngle = close
        let out = s.sanitized()
        #expect(out.lid.openTriggerAngle == wantOpen && out.lid.closeTriggerAngle == wantClose,
                "(\(open), \(close)) → (\(out.lid.openTriggerAngle), \(out.lid.closeTriggerAngle))")
        #expect(out.sanitized() == out)
    }

    @Test("invalid pack IDs fall back to each field's default; valid ones are kept")
    func packIDs() {
        let d = SlapperSettings()
        for f in packIDFields {
            for id in invalidPackIDs {
                var s = SlapperSettings()
                s[keyPath: f.path] = id
                #expect(s.sanitized()[keyPath: f.path] == d[keyPath: f.path], "\(f.name) = \(id.debugDescription)")
            }
            for id in validPackIDs {
                var s = SlapperSettings()
                s[keyPath: f.path] = id
                #expect(s.sanitized()[keyPath: f.path] == id, "\(f.name) = \(id)")
            }
        }
    }

    @Test("pack ID rule matches PackLibrary.isValidPackID's documented rule")
    func packIDRule() {
        for id in invalidPackIDs { #expect(!SettingsLimits.isValidPackID(id), "\(id.debugDescription)") }
        for id in validPackIDs { #expect(SettingsLimits.isValidPackID(id), "\(id)") }
    }

    @Test("SoundRef slots: an invalid pack ID or file falls back to the slot default")
    func soundRefs() {
        let d = SlapperSettings()
        for f in soundRefFields {
            for ref in invalidRefs {
                var s = SlapperSettings()
                s[keyPath: f.path] = ref
                #expect(s.sanitized()[keyPath: f.path] == d[keyPath: f.path], "\(f.name) = \(ref)")
            }
            for ref in validRefs {
                var s = SlapperSettings()
                s[keyPath: f.path] = ref
                #expect(s.sanitized()[keyPath: f.path] == ref, "\(f.name) = \(ref)")
            }
        }
    }

    @Test("USB and charger rules: duplicate IDs keep the first, volumes clamp, invalid refs → .packDefault")
    func rules() throws {
        var s = F.custom()
        var dup = s.usb.rules[1]
        dup.name = "重複"
        var loud = USBDeviceRule()
        loud.volume = 7
        loud.attach = .pack(id: "a/b", key: nil)
        loud.detach = .file(packID: "custom-x", file: "../x.caf")
        var quiet = USBDeviceRule()
        quiet.volume = .nan
        s.usb.rules = [s.usb.rules[0], dup, s.usb.rules[1], loud, s.usb.rules[0], quiet]
        var charger = ChargerRule()
        charger.id = SettingsV2Fixture.chargerID1               // duplicate of the fixture's rule
        var bad = ChargerRule()
        bad.volume = -1
        bad.connect = .pack(id: "", key: nil)
        bad.disconnect = .file(packID: ".x", file: "a.caf")
        s.power.chargerRules += [charger, bad]

        let out = s.sanitized()
        #expect(out.usb.rules.map(\.id) == [SettingsV2Fixture.ruleID1, SettingsV2Fixture.ruleID2, loud.id, quiet.id])
        try #require(out.usb.rules.count == 4 && out.power.chargerRules.count == 2)
        #expect(out.usb.rules[1].name == "重複")                  // first occurrence wins
        #expect(out.usb.rules[2].volume == 1 && out.usb.rules[2].attach == .packDefault && out.usb.rules[2].detach == .packDefault)
        #expect(out.usb.rules[3].volume == 1)
        #expect(out.usb.rules[0] == F.custom().usb.rules[0])
        #expect(out.power.chargerRules.map(\.id) == [SettingsV2Fixture.chargerID1, bad.id])
        #expect(out.power.chargerRules[0] == F.custom().power.chargerRules[0])
        #expect(out.power.chargerRules[1].volume == 0 && out.power.chargerRules[1].connect == .packDefault
                && out.power.chargerRules[1].disconnect == .packDefault)
        #expect(out.sanitized() == out)
    }

    @Test("pack preferences: invalid override IDs dropped, gain 0...2, non-finite gain → nil; ID lists deduplicated")
    func packPreferences() {
        var s = SlapperSettings()
        func override(_ gain: Double?, _ mode: PlayMode? = nil) -> PackOverride {
            var o = PackOverride()
            o.gain = gain
            o.playMode = mode
            return o
        }
        s.packs.overrides = ["a": override(3), "b": override(-1, .combo), "c": override(.nan, .random), "d": override(nil),
                             "e": override(0.7), "../x": override(1), "": override(1), ".h": override(1)]
        s.packs.hiddenPackIDs = ["goat", "", "goat", "a/b", "man", "goat"]
        s.general.acknowledgedPackWarnings = ["scream", "scream", ".x", "fart"]
        let out = s.sanitized()
        #expect(out.packs.overrides.keys.sorted() == ["a", "b", "c", "d", "e"])
        #expect(out.packs.overrides["a"] == override(2))
        #expect(out.packs.overrides["b"] == override(0, .combo))
        #expect(out.packs.overrides["c"] == override(nil, .random))
        #expect(out.packs.overrides["d"] == override(nil))
        #expect(out.packs.overrides["e"] == override(0.7))
        #expect(out.packs.hiddenPackIDs == ["goat", "man"])
        #expect(out.general.acknowledgedPackWarnings == ["scream", "fart"])
    }

    @Test("NaN / ±Infinity in every Double field (found generically through the JSON) → finite defaults",
          arguments: ["nan", "+inf", "-inf"])
    func nonFiniteEverywhere(_ token: String) throws {
        // Start from the fixture (every optional Double present), then replace every numeric leaf that a
        // non-conforming-float decoder accepts as a Double — i.e. every Double field, including future ones.
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
        var tree: Any = F.tree(F.custom())
        var replaced = 0
        func numericLeaves(_ node: Any, _ path: [JSONStep]) -> [[JSONStep]] {
            if let o = node as? F.Object { return o.keys.sorted().flatMap { numericLeaves(o[$0]!, path + [.key($0)]) } }
            if let a = node as? [Any] { return a.indices.flatMap { numericLeaves(a[$0], path + [.index($0)]) } }
            return node is NSNumber && !F.isBool(node) ? [path] : []
        }
        for path in numericLeaves(tree, []) {
            let trial = JSONStep.set(token, at: path[...], in: tree)
            if (try? decoder.decode(SlapperSettings.self, from: F.data(trial))) != nil { tree = trial; replaced += 1 }
        }
        let poisoned = try decoder.decode(SlapperSettings.self, from: F.data(tree))
        let doubles = F.doubles(in: poisoned)
        #expect(replaced == doubles.count && replaced >= 30)
        #expect(doubles.allSatisfy { !$0.isFinite })

        let out = poisoned.sanitized()
        checkInvariants(out, token)
        #expect(SettingsCodecV2.encode(poisoned) != nil)
        let d = SlapperSettings()
        for f in doubleFields { #expect(out[keyPath: f.path] == d[keyPath: f.path], "\(f.name)") }
        #expect(out.lid.openTriggerAngle == 20 && out.lid.closeTriggerAngle == 30)
        #expect(out.usb.rules.allSatisfy { $0.volume == 1 } && out.power.chargerRules.allSatisfy { $0.volume == 1 })
        #expect(out.packs.overrides.values.allSatisfy { $0.gain == nil })
        #expect(out.sanitized() == out)
    }

    @Test("sanitize is idempotent and always satisfies every invariant (seeded fuzz)")
    func fuzz() {
        var rng = SplitMix64(seed: 0x5E77_1265)
        let doublePool: [Double] = [.nan, .infinity, -.infinity, -1e12, -1, 0, 1e-12, 0.05, 0.1, 0.25, 0.5, 1, 2, 3, 5,
                                    30, 45, 90, 100, 300, 1e12, .leastNonzeroMagnitude, .greatestFiniteMagnitude]
        let idPool = invalidPackIDs + validPackIDs
        let refPool = invalidRefs + validRefs
        let uuids = (0..<4).map { _ in UUID() }
        func pickDouble() -> Double {
            Bool.random(using: &rng) ? doublePool.randomElement(using: &rng)! : Double.random(in: -1000...5000, using: &rng)
        }
        for round in 0..<400 {
            var s = Bool.random(using: &rng) ? F.custom() : SlapperSettings()
            for f in doubleFields where Bool.random(using: &rng) { s[keyPath: f.path] = pickDouble() }
            for f in intFields where Bool.random(using: &rng) { s[keyPath: f.path] = Int.random(in: -50_000...50_000, using: &rng) }
            for f in packIDFields where Bool.random(using: &rng) { s[keyPath: f.path] = idPool.randomElement(using: &rng)! }
            for f in soundRefFields where Bool.random(using: &rng) { s[keyPath: f.path] = refPool.randomElement(using: &rng)! }
            s.lid.openTriggerAngle = pickDouble()
            s.lid.closeTriggerAngle = pickDouble()
            s.general.onboardingCompletedVersion = Int.random(in: -5...5, using: &rng)
            s.usb.rules = (0..<Int.random(in: 0...5, using: &rng)).map { _ in
                var r = USBDeviceRule()
                r.id = uuids.randomElement(using: &rng)!
                r.volume = pickDouble()
                r.attach = refPool.randomElement(using: &rng)!
                return r
            }
            s.power.chargerRules = (0..<Int.random(in: 0...3, using: &rng)).map { _ in
                var r = ChargerRule()
                r.id = uuids.randomElement(using: &rng)!
                r.volume = pickDouble()
                r.disconnect = refPool.randomElement(using: &rng)!
                return r
            }
            s.packs.hiddenPackIDs = (0..<Int.random(in: 0...4, using: &rng)).map { _ in idPool.randomElement(using: &rng)! }
            var o = PackOverride()
            o.gain = Bool.random(using: &rng) ? pickDouble() : nil
            s.packs.overrides = [idPool.randomElement(using: &rng)!: o]

            let once = s.sanitized()
            #expect(once.sanitized() == once, "round \(round)")
            checkInvariants(once, "round \(round)")
            #expect(SettingsCodecV2.decode(SettingsCodecV2.encode(s)) == once, "round \(round)")
        }
    }

    // MARK: Reset All

    @Test("resetAll keeps the onboarding state and nothing else")
    func resetAll() {
        let custom = F.custom()
        let out = custom.resetAll()
        var expected = SlapperSettings()
        expected.general.onboardingCompletedVersion = custom.general.onboardingCompletedVersion
        expected.general.onboardingIntent = custom.general.onboardingIntent
        #expect(out == expected)
        #expect(out.general.onboardingCompletedVersion == 1 && out.general.onboardingIntent == .both)
        #expect(out.general.acknowledgedPackWarnings.isEmpty && out.slap.packID == "whiny" && out.usb.rules.isEmpty)
    }

    @Test("resetAll of a fresh install is a fresh install; of a migrated user keeps onboarding done")
    func resetAllFreshAndMigrated() {
        #expect(SlapperSettings().resetAll() == SlapperSettings())
        let migrated = SettingsMigration.migrate(AppSettings())
        let out = migrated.resetAll()
        #expect(out.general.onboardingCompletedVersion == 1 && out.general.onboardingIntent == .slap)
        #expect(out.slap.cooldown == 1.0 && out.slap.sensitivity == 0.25)
        #expect(out.resetAll() == out && out.sanitized() == out)
    }
}

/// A JSON path step through objects and arrays (for the generic NaN test).
private enum JSONStep {
    case key(String)
    case index(Int)

    static func set(_ value: Any, at path: ArraySlice<JSONStep>, in node: Any) -> Any {
        guard let step = path.first else { return value }
        switch step {
        case .key(let k):
            var o = node as? [String: Any] ?? [:]
            o[k] = set(value, at: path.dropFirst(), in: o[k] as Any)
            return o
        case .index(let i):
            var a = node as? [Any] ?? []
            a[i] = set(value, at: path.dropFirst(), in: a[i])
            return a
        }
    }
}
