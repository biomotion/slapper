// LiveVolumeReadTests.swift — opt-in READ-ONLY check of the real CoreAudio path (SLAPAUDIO_LIVE=1). It only reads
// the default output device's UID / volume / mute; it never calls apply, restore or overrideForAlarm.
import Foundation
import Testing
@testable import SlapAudio

@Suite("SystemOutputVolume live read (opt-in, read-only)",
       .enabled(if: ProcessInfo.processInfo.environment["SLAPAUDIO_LIVE"] == "1", "set SLAPAUDIO_LIVE=1"))
struct LiveVolumeReadTests {
    @Test("the default output device is readable")
    func readCurrent() throws {
        let hal = CoreAudioHAL()
        let state = try #require(SystemOutputVolume.current(hal: hal))
        #expect(!state.deviceUID.isEmpty && (0...1).contains(state.volume))
        #expect(hal.devices().contains { hal.uid(of: $0) == state.deviceUID })   // restore can find it by UID
        print("live output: uid=\(state.deviceUID) volumeSettable=\(state.volumeSettable) muted=\(state.muted)")
    }
}
