// SettingsLaunchTests.swift — SettingsCodecV2.launch: which stored documents mean fresh install, M1 install or
// v2 install, and when the app writes "settings.v2" at launch (SlapperModel.init simulates it the same way).
import Foundation
import Testing
@testable import SlapCore

/// A UserDefaults stand-in with the three keys the model reads at launch.
private struct Stored {
    var v2: Data?
    var v1: Data?
    var slapCount: Int?

    /// What SlapperModel.init does: launch decision, then write settings.v2 when asked to.
    mutating func launchApp() -> SettingsCodecV2.LaunchState {
        let v1Settings = v1.flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        let state = SettingsCodecV2.launch(v2Data: v2, v1: v1Settings, hasLegacyCounter: slapCount != nil)
        if state.persist { v2 = SettingsCodecV2.encode(state.settings) }
        return state
    }

    /// An accepted slap (SlapperModel.apply) or 歸零 writes the counter, never the settings.
    mutating func slap() { slapCount = (slapCount ?? 0) + 1 }
}

@Suite("SettingsCodecV2.launch")
struct SettingsLaunchTests {
    @Test("fresh install: defaults, written at once, welcome flow pending")
    func freshInstall() {
        var store = Stored()
        let state = store.launchApp()
        #expect(state == SettingsCodecV2.LaunchState(settings: SlapperSettings(), migrated: false,
                                                     fromM1Defaults: false, persist: true))
        #expect(store.v2 != nil)
        #expect(state.settings.general.onboardingCompletedVersion == 0)
    }

    @Test("a fresh v2 install that slapped once is still a v2 install on the next launch (not M1)")
    func freshInstallThenSlap() {
        var store = Stored()
        _ = store.launchApp()
        store.slap()                                   // e.g. a slap during the welcome flow, then quit
        let second = store.launchApp()
        #expect(!second.migrated && !second.fromM1Defaults && !second.persist)
        #expect(second.settings == SlapperSettings())
        #expect(second.settings.slap.cooldown == 1.0)  // not M1's 0.75 s
        #expect(second.settings.general.onboardingCompletedVersion == 0)   // the welcome flow shows again
    }

    @Test("M1 install with only the counter: M1 defaults migrated once and written")
    func m1CounterOnly() {
        var store = Stored(slapCount: 12)
        let first = store.launchApp()
        #expect(first.migrated && first.fromM1Defaults && first.persist)
        #expect(first.settings == SettingsMigration.migrate(AppSettings()))
        #expect(first.settings.slap.cooldown == 0.75 && first.settings.general.onboardingCompletedVersion == 1)
        let second = store.launchApp()
        #expect(!second.migrated && !second.persist && second.settings == first.settings)
    }

    @Test("M1 install with settings.v1: migrated and written; v1 left alone")
    func m1Document() throws {
        var v1 = AppSettings()
        v1.cooldown = 2
        v1.packID = "default"
        let v1Data = try JSONEncoder().encode(v1)
        var store = Stored(v1: v1Data, slapCount: 3)
        let first = store.launchApp()
        #expect(first.migrated && !first.fromM1Defaults && first.persist)
        #expect(first.settings.slap.cooldown == 2 && first.settings.slap.packID == "whiny")
        #expect(store.v1 == v1Data)
        let second = store.launchApp()
        #expect(!second.migrated && !second.persist && second.settings == first.settings)
    }

    @Test("an existing v2 document wins over v1 and the counter, and is not rewritten")
    func v2Present() throws {
        var s = SlapperSettings()
        s.slap.cooldown = 0.4
        s.general.onboardingCompletedVersion = 1
        let data = try #require(SettingsCodecV2.encode(s))
        var store = Stored(v2: data, v1: try JSONEncoder().encode(AppSettings()), slapCount: 99)
        let state = store.launchApp()
        #expect(state == SettingsCodecV2.LaunchState(settings: s, migrated: false, fromM1Defaults: false, persist: false))
        #expect(store.v2 == data)
    }
}
