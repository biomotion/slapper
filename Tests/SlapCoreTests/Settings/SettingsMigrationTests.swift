// SettingsMigrationTests.swift — v1 (AppSettings) → v2 migration and SettingsCodecV2.load
// (docs/ARCHITECTURE.md §6 mapping table).
import Foundation
import Testing
@testable import SlapCore

private typealias F = SettingsV2Fixture

/// What migrating `AppSettings()` (an M1 user who never changed anything) must produce.
private func migratedDefaults() -> SlapperSettings {
    var e = SlapperSettings()
    e.slap.sensitivity = 0.25                       // .high
    e.slap.cooldown = 0.75                          // M1 default kept
    e.general.onboardingCompletedVersion = 1
    e.general.onboardingIntent = .slap
    return e
}

@Suite("SettingsMigration v1 → v2")
struct SettingsMigrationTests {
    @Test("M1 defaults migrate to v2 defaults + the v1 values + onboarding done")
    func m1Defaults() {
        #expect(SettingsMigration.legacyTTSPackID == "default")
        let s = SettingsMigration.migrate(AppSettings())
        #expect(s == migratedDefaults())
        #expect(s.slap.packID == PackFormat.defaultSlapPackID && s.slap.packID == "whiny")
        #expect(s.general.onboardingCompletedVersion == 1 && s.general.onboardingIntent == .slap)
        // New modes stay off.
        #expect(!s.usb.enabled && !s.lid.creakEnabled && !s.lid.openCloseEnabled && !s.power.enabled)
        #expect(!s.antiTheft.enabled && !s.motionCues.enabled && !s.lidEffects.enabled)
    }

    @Test("each of the 5 presets lands on its slider anchor", arguments: [
        (SensitivityPreset.veryHigh, 0.0), (.high, 0.25), (.medium, 0.5), (.low, 0.75), (.veryLow, 1.0),
    ])
    func presets(_ preset: SensitivityPreset, _ slider: Double) {
        var v1 = AppSettings()
        v1.sensitivity = preset
        let s = SettingsMigration.migrate(v1)
        #expect(s.slap.sensitivity == slider)
        var expected = migratedDefaults()
        expected.slap.sensitivity = slider
        #expect(s == expected)
    }

    @Test("every v1 field maps to its v2 field")
    func fieldMapping() {
        var v1 = AppSettings()
        v1.enabled = false
        v1.sensitivity = .low
        v1.masterVolume = 0.3
        v1.cooldown = 2
        v1.packID = "scream"
        v1.reportIntervalUS = 5000
        let s = SettingsMigration.migrate(v1)
        var expected = migratedDefaults()
        expected.slap.enabled = false
        expected.slap.sensitivity = 0.75
        expected.general.masterVolume = 0.3
        expected.slap.cooldown = 2
        expected.slap.packID = "scream"
        expected.advanced.reportIntervalUS = 5000
        #expect(s == expected)
    }

    @Test("cooldown is clamped to 0.1...3 (0.75 kept); non-finite takes the v2 default", arguments: [
        (0.75, 0.75), (0.3, 0.3), (0.0, 0.1), (0.05, 0.1), (3.0, 3.0), (10.0, 3.0), (-1.0, 0.1),
        (Double.nan, 1.0), (Double.infinity, 1.0), (-Double.infinity, 1.0),
    ])
    func cooldown(_ v1Value: Double, _ expected: Double) {
        var v1 = AppSettings()
        v1.cooldown = v1Value
        #expect(SettingsMigration.migrate(v1).slap.cooldown == expected)
    }

    @Test("pack ID: the TTS 'default' pack becomes whiny, other valid IDs are kept, invalid ones become whiny",
          arguments: [("default", "whiny"), ("whiny", "whiny"), ("man", "man"), ("custom-我的包", "custom-我的包"),
                      ("", "whiny"), ("../x", "whiny"), (".hidden", "whiny"), ("a:b", "whiny"),
                      (String(repeating: "p", count: 65), "whiny"), (String(repeating: "p", count: 64), String(repeating: "p", count: 64))])
    func packID(_ v1Value: String, _ expected: String) {
        var v1 = AppSettings()
        v1.packID = v1Value
        #expect(SettingsMigration.migrate(v1).slap.packID == expected)
    }

    @Test("volume and report interval are carried and sanitised")
    func volumeAndInterval() {
        var v1 = AppSettings()
        v1.masterVolume = 1.7
        v1.reportIntervalUS = 100
        var s = SettingsMigration.migrate(v1)
        #expect(s.general.masterVolume == 1 && s.advanced.reportIntervalUS == 1250)
        v1.masterVolume = .nan
        v1.reportIntervalUS = 50_000
        s = SettingsMigration.migrate(v1)
        #expect(s.general.masterVolume == 0.8 && s.advanced.reportIntervalUS == 20000)
        v1.masterVolume = 0
        s = SettingsMigration.migrate(v1)
        #expect(s.general.masterVolume == 0)
    }

    @Test("a stored M1 document (as the M1 codec writes it) migrates as documented")
    func storedV1Document() throws {
        let json = #"{"cooldown":0.75,"enabled":true,"masterVolume":0.55,"packID":"default","reportIntervalUS":1250,"sensitivity":"medium"}"#
        let v1 = try JSONDecoder().decode(AppSettings.self, from: F.data(json))
        let s = SettingsMigration.migrate(v1)
        var expected = migratedDefaults()
        expected.general.masterVolume = 0.55
        expected.slap.sensitivity = 0.5
        #expect(s == expected)
        // The migrated document survives a persist/load cycle unchanged.
        let data = try #require(SettingsCodecV2.encode(s))
        #expect(SettingsCodecV2.load(v2Data: data, v1: v1) == (s, false))
    }

    @Test("migration output is already sanitised")
    func migratedIsSanitised() {
        for preset in SensitivityPreset.allCases {
            var v1 = AppSettings()
            v1.sensitivity = preset
            v1.cooldown = 9
            let s = SettingsMigration.migrate(v1)
            #expect(s.sanitized() == s)
        }
    }
}

@Suite("SettingsCodecV2.load")
struct SettingsLoadTests {
    @Test("load(v2Data: nil, v1: nil) is a fresh install (not a migration)")
    func freshInstall() {
        let r = SettingsCodecV2.load(v2Data: nil, v1: nil)
        #expect(r.settings == SlapperSettings() && !r.migrated)
        #expect(r.settings.general.onboardingCompletedVersion == 0)       // the welcome flow shows
    }

    @Test("no v2 document but a v1 one: migrate")
    func migrates() {
        var v1 = AppSettings()
        v1.cooldown = 0.5
        let r = SettingsCodecV2.load(v2Data: nil, v1: v1)
        #expect(r.migrated && r.settings == SettingsMigration.migrate(v1))
        #expect(r.settings.slap.cooldown == 0.5 && r.settings.general.onboardingCompletedVersion == 1)
    }

    @Test("a v2 document wins over the v1 one")
    func v2Wins() throws {
        let data = try #require(SettingsCodecV2.encode(F.custom()))
        var v1 = AppSettings()
        v1.packID = "man"
        let r = SettingsCodecV2.load(v2Data: data, v1: v1)
        #expect(!r.migrated && r.settings == F.custom())
        #expect(SettingsCodecV2.load(v2Data: data, v1: nil) == (F.custom(), false))
    }

    @Test("a partial or partly broken v2 document is still the v2 document (decoded leniently)")
    func partialV2() {
        let data = F.data(#"{"slap":{"cooldown":"fast","packID":"man"}}"#)
        let r = SettingsCodecV2.load(v2Data: data, v1: AppSettings())
        var expected = SlapperSettings()
        expected.slap.packID = "man"
        #expect(!r.migrated && r.settings == expected)
    }

    @Test("a corrupt (non-object) v2 document counts as absent: v1 users are migrated, others start fresh",
          arguments: ["", "garbage", "[1]", "null", "{"])
    func corruptV2(_ json: String) {
        let v1 = AppSettings()
        let withV1 = SettingsCodecV2.load(v2Data: F.data(json), v1: v1)
        #expect(withV1.migrated && withV1.settings == SettingsMigration.migrate(v1))
        let withoutV1 = SettingsCodecV2.load(v2Data: F.data(json), v1: nil)
        #expect(!withoutV1.migrated && withoutV1.settings == SlapperSettings())
    }
}
