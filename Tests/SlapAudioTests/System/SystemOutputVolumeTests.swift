// SystemOutputVolumeTests.swift — SystemOutputVolume against a fake HAL only. Nothing here reads or writes a real
// audio device: every call goes through the internal entry points that take `hal:` and `environment:`; the public
// static API (real CoreAudio) is never called from tests.
import CoreAudio
import Foundation
import Testing
@testable import SlapAudio

/// In-memory HAL: devices with per-element volume/mute values, settable flags and a write log.
final class FakeAudioHAL: AudioHAL {
    struct Device {
        var uid: String
        var volume: [UInt32: Float] = [:]
        var mute: [UInt32: UInt32] = [:]
        var volumeSettable: Set<UInt32> = []
        var muteSettable: Set<UInt32> = []
    }

    struct Write: Equatable {
        var device: AudioObjectID
        var selector: AudioObjectPropertySelector
        var element: UInt32
        var value: Double
    }

    var devicesByID: [AudioObjectID: Device] = [:]
    var defaultDevice: AudioObjectID?
    var writes: [Write] = []
    var failVolumeWrites: OSStatus = noErr
    var reads = 0

    func defaultOutputDevice() -> AudioObjectID? { reads += 1; return defaultDevice }
    func devices() -> [AudioObjectID] { reads += 1; return devicesByID.keys.sorted() }
    func uid(of device: AudioObjectID) -> String? { devicesByID[device]?.uid }

    func has(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool {
        guard let d = devicesByID[device] else { return false }
        switch selector {
        case kAudioDevicePropertyVolumeScalar: return d.volume[element] != nil
        case kAudioDevicePropertyMute: return d.mute[element] != nil
        default: return false
        }
    }

    func isSettable(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool {
        guard let d = devicesByID[device] else { return false }
        switch selector {
        case kAudioDevicePropertyVolumeScalar: return d.volumeSettable.contains(element)
        case kAudioDevicePropertyMute: return d.muteSettable.contains(element)
        default: return false
        }
    }

    func float32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Float? {
        reads += 1
        return selector == kAudioDevicePropertyVolumeScalar ? devicesByID[device]?.volume[element] : nil
    }

    func setFloat32(_ value: Float, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus {
        writes.append(Write(device: device, selector: selector, element: element, value: Double(value)))
        if failVolumeWrites != noErr { return failVolumeWrites }
        devicesByID[device]?.volume[element] = value
        return noErr
    }

    func uint32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> UInt32? {
        reads += 1
        return selector == kAudioDevicePropertyMute ? devicesByID[device]?.mute[element] : nil
    }

    func setUInt32(_ value: UInt32, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus {
        writes.append(Write(device: device, selector: selector, element: element, value: Double(value)))
        devicesByID[device]?.mute[element] = value
        return noErr
    }

    /// Built-in speakers style: main-element volume and mute, both settable.
    static func speakers(volume: Float = 0.3, muted: Bool = false) -> FakeAudioHAL {
        let hal = FakeAudioHAL()
        hal.devicesByID[40] = Device(uid: "BuiltInSpeakerDevice", volume: [0: volume], mute: [0: muted ? 1 : 0],
                                     volumeSettable: [0], muteSettable: [0])
        hal.defaultDevice = 40
        return hal
    }
}

private let vol = kAudioDevicePropertyVolumeScalar
private let mute = kAudioDevicePropertyMute
private let none: [String: String] = [:]

@Suite("SystemOutputVolume (fake HAL)")
struct SystemOutputVolumeTests {
    @Test("current() reads the default device's main element")
    func currentMainElement() throws {
        let hal = FakeAudioHAL.speakers(volume: 0.31, muted: true)
        let s = try #require(SystemOutputVolume.current(hal: hal))
        #expect(s == OutputVolumeState(deviceUID: "BuiltInSpeakerDevice", volume: 0.31, muted: true, volumeSettable: true))
        #expect(hal.writes.isEmpty)
    }

    @Test("current() falls back to channels 1+2 (average) and reports settability")
    func currentChannels() throws {
        let hal = FakeAudioHAL()
        hal.devicesByID[7] = .init(uid: "USB-DAC", volume: [1: 0.4, 2: 0.6], mute: [1: 0, 2: 0],
                                   volumeSettable: [1, 2], muteSettable: [1, 2])
        hal.defaultDevice = 7
        let s = try #require(SystemOutputVolume.current(hal: hal))
        #expect(abs(s.volume - 0.5) < 1e-6 && !s.muted && s.volumeSettable && s.deviceUID == "USB-DAC")
        hal.devicesByID[7]?.volumeSettable = [1]                 // one channel read-only → not settable as a whole
        #expect(SystemOutputVolume.current(hal: hal)?.volumeSettable == false)
    }

    @Test("no output device → nil; a device without volume control → volume 1, not settable")
    func currentEdgeCases() throws {
        let empty = FakeAudioHAL()
        #expect(SystemOutputVolume.current(hal: empty) == nil)
        let hdmi = FakeAudioHAL()
        hdmi.devicesByID[9] = .init(uid: "HDMI", mute: [0: 1], muteSettable: [0])
        hdmi.defaultDevice = 9
        let s = try #require(SystemOutputVolume.current(hal: hdmi))
        #expect(s.volume == 1 && !s.volumeSettable && s.muted)
    }

    @Test("apply(unmuted) writes the volume first, then the mute; apply(muted) mutes first")
    func applyOrder() throws {
        let hal = FakeAudioHAL.speakers(volume: 0.2, muted: true)
        try SystemOutputVolume.apply(volume: 0.8, muted: false, hal: hal, environment: none)
        #expect(hal.writes.map(\.selector) == [vol, mute])
        #expect(hal.writes.map(\.value) == [Double(Float(0.8)), 0])
        hal.writes = []
        try SystemOutputVolume.apply(volume: 0.1, muted: true, hal: hal, environment: none)
        #expect(hal.writes.map(\.selector) == [mute, vol])
        #expect(hal.devicesByID[40]?.mute[0] == 1 && hal.devicesByID[40]?.volume[0] == 0.1)
    }

    @Test("apply on a channel-only device writes channels 1 and 2; values are clamped, NaN is 0")
    func applyChannelsAndClamp() throws {
        let hal = FakeAudioHAL()
        hal.devicesByID[7] = .init(uid: "USB-DAC", volume: [1: 0.4, 2: 0.6], mute: [:], volumeSettable: [1, 2])
        hal.defaultDevice = 7
        try SystemOutputVolume.apply(volume: 1.7, muted: false, hal: hal, environment: none)
        #expect(hal.writes.map(\.element) == [1, 2] && hal.writes.allSatisfy { $0.value == 1 })
        hal.writes = []
        try SystemOutputVolume.apply(volume: .nan, muted: false, hal: hal, environment: none)
        #expect(hal.writes.allSatisfy { $0.value == 0 })
    }

    @Test("apply without a default output device throws noDefaultDevice")
    func applyNoDevice() {
        #expect(throws: SystemOutputVolumeError.noDefaultDevice) {
            try SystemOutputVolume.apply(volume: 0.5, muted: false, hal: FakeAudioHAL(), environment: none)
        }
    }

    @Test("SLAPPER_SAFE_MODE / SLAPPER_MUTE refuse every write and touch nothing", arguments: [
        ["SLAPPER_SAFE_MODE": "1"], ["SLAPPER_MUTE": "1"], ["SLAPPER_SAFE_MODE": "yes"], ["SLAPPER_MUTE": "TRUE"],
        ["SLAPPER_MUTE": "anything"],
    ])
    func safeModeRefuses(env: [String: String]) {
        let hal = FakeAudioHAL.speakers()
        #expect(throws: SystemOutputVolumeError.disabledBySafeMode) {
            try SystemOutputVolume.apply(volume: 1, muted: false, hal: hal, environment: env)
        }
        #expect(throws: SystemOutputVolumeError.disabledBySafeMode) {
            try SystemOutputVolume.overrideForAlarm(minimumVolume: 0.75, hal: hal, environment: env)
        }
        #expect(throws: SystemOutputVolumeError.disabledBySafeMode) {
            try SystemOutputVolume.restore(.init(deviceUID: "BuiltInSpeakerDevice", volume: 0.1, muted: true,
                                                 volumeSettable: true), hal: hal, environment: env)
        }
        #expect(hal.writes.isEmpty)
        #expect(hal.devicesByID[40]?.volume[0] == 0.3)
    }

    @Test("values that do not enable the switch", arguments: ["", "0", "false", "no", "off", " 0 "])
    func switchOff(value: String) {
        #expect(!SystemOutputVolume.systemChangesDisabled(["SLAPPER_SAFE_MODE": value, "SLAPPER_MUTE": value]))
    }

    @Test("restore targets the device by UID even when it is no longer the default")
    func restoreByUID() throws {
        let hal = FakeAudioHAL.speakers(volume: 0.9, muted: false)
        hal.devicesByID[50] = .init(uid: "Headphones", volume: [0: 0.5], mute: [0: 0], volumeSettable: [0], muteSettable: [0])
        hal.defaultDevice = 50
        try SystemOutputVolume.restore(.init(deviceUID: "BuiltInSpeakerDevice", volume: 0.25, muted: true, volumeSettable: true),
                                       hal: hal, environment: none)
        #expect(hal.writes.allSatisfy { $0.device == 40 })
        #expect(hal.writes.map(\.selector) == [mute, vol])          // restoring to muted: mute first
        #expect(hal.devicesByID[40]?.volume[0] == 0.25 && hal.devicesByID[40]?.mute[0] == 1)
        #expect(hal.devicesByID[50]?.volume[0] == 0.5)               // the new default is left alone
    }

    @Test("restore of a device that is not connected throws deviceNotFound in every mode (the caller keeps the record)")
    func restoreMissingDevice() throws {
        for env in [none, ["SLAPPER_SAFE_MODE": "1"], ["SLAPPER_MUTE": "1"]] {
            let hal = FakeAudioHAL.speakers()
            #expect(throws: SystemOutputVolumeError.deviceNotFound) {
                try SystemOutputVolume.restore(.init(deviceUID: "USB-Speakers", volume: 0.1, muted: true, volumeSettable: true),
                                               hal: hal, environment: env)
            }
            #expect(hal.writes.isEmpty)
            #expect(!SystemOutputVolume.isConnected("USB-Speakers", hal: hal))
            #expect(SystemOutputVolume.isConnected("BuiltInSpeakerDevice", hal: hal))
        }
    }

    @Test("a device that comes back is restored to its original volume and mute (unplugged during the alarm)")
    func restoreWhenBack() throws {
        let hal = FakeAudioHAL.speakers(volume: 0.9, muted: false)
        let original = OutputVolumeState(deviceUID: "USB-Speakers", volume: 0.2, muted: true, volumeSettable: true)
        #expect(throws: SystemOutputVolumeError.deviceNotFound) { try SystemOutputVolume.restore(original, hal: hal, environment: none) }
        hal.devicesByID[61] = .init(uid: "USB-Speakers", volume: [0: 0.75], mute: [0: 0], volumeSettable: [0], muteSettable: [0])
        try SystemOutputVolume.restore(original, hal: hal, environment: none)
        #expect(hal.devicesByID[61]?.volume[0] == 0.2 && hal.devicesByID[61]?.mute[0] == 1)
        #expect(hal.devicesByID[40]?.volume[0] == 0.9)               // the default device is left alone
    }

    @Test("a channel-only device keeps its left / right balance through override and restore")
    func channelBalance() throws {
        let hal = FakeAudioHAL()
        hal.devicesByID[7] = .init(uid: "USB-DAC", volume: [1: 0.2, 2: 0.6], mute: [:], volumeSettable: [1, 2])
        hal.defaultDevice = 7
        let before = try #require(SystemOutputVolume.current(hal: hal))
        #expect(before.channelVolumes == ["1": 0.2, "2": 0.6])
        _ = try SystemOutputVolume.overrideForAlarm(minimumVolume: 0.75, hal: hal, environment: none)
        #expect(hal.devicesByID[7]?.volume[1] == 0.75 && hal.devicesByID[7]?.volume[2] == 0.75)
        try SystemOutputVolume.restore(before, hal: hal, environment: none)
        #expect(hal.devicesByID[7]?.volume[1] == 0.2 && hal.devicesByID[7]?.volume[2] == 0.6)
        // A journal written before channelVolumes existed restores the average on both channels, as before.
        var old = before
        old.channelVolumes = nil
        try SystemOutputVolume.restore(old, hal: hal, environment: none)
        #expect(abs((hal.devicesByID[7]?.volume[1] ?? 0) - 0.4) < 1e-6 && abs((hal.devicesByID[7]?.volume[2] ?? 0) - 0.4) < 1e-6)
        // Main-element devices record no channels.
        #expect(SystemOutputVolume.current(hal: FakeAudioHAL.speakers())?.channelVolumes == nil)
    }

    @Test("restore with volumeSettable false only restores the mute")
    func restoreMuteOnly() throws {
        let hal = FakeAudioHAL.speakers(volume: 0.8, muted: false)
        try SystemOutputVolume.restore(.init(deviceUID: "BuiltInSpeakerDevice", volume: 1, muted: true, volumeSettable: false),
                                       hal: hal, environment: none)
        #expect(hal.writes.map(\.selector) == [mute])
        #expect(hal.devicesByID[40]?.volume[0] == 0.8)
    }

    @Test("alarm override: at least 0.75, never lowers a louder setting, always unmutes")
    func alarmOverride() throws {
        let quiet = FakeAudioHAL.speakers(volume: 0.3, muted: true)
        let applied = try SystemOutputVolume.overrideForAlarm(minimumVolume: 0.75, hal: quiet, environment: none)
        #expect(quiet.devicesByID[40]?.volume[0] == 0.75 && quiet.devicesByID[40]?.mute[0] == 0)
        #expect(applied == OutputVolumeState(deviceUID: "BuiltInSpeakerDevice", volume: 0.75, muted: false, volumeSettable: true))
        let loud = FakeAudioHAL.speakers(volume: 0.9, muted: false)
        _ = try SystemOutputVolume.overrideForAlarm(minimumVolume: 0.75, hal: loud, environment: none)
        #expect(loud.devicesByID[40]?.volume[0] == 0.9)
        #expect(SystemOutputVolume.alarmTarget(current: 0.2) == 0.75)
        #expect(SystemOutputVolume.alarmTarget(current: 1.4) == 1)
        #expect(SystemOutputVolume.alarmTarget(current: .nan) == 0.75)
        #expect(SystemOutputVolume.alarmTarget(current: 0.5, minimum: 3) == 1)
        #expect(throws: SystemOutputVolumeError.noDefaultDevice) {
            try SystemOutputVolume.overrideForAlarm(minimumVolume: 0.75, hal: FakeAudioHAL(), environment: none)
        }
    }

    @Test("a failing write is reported after every element was attempted; read-only mute is skipped")
    func writeFailures() {
        let hal = FakeAudioHAL.speakers(volume: 0.3, muted: true)
        hal.failVolumeWrites = -50
        #expect(throws: SystemOutputVolumeError.osStatus(-50)) {
            try SystemOutputVolume.apply(volume: 0.8, muted: false, hal: hal, environment: none)
        }
        #expect(hal.writes.map(\.selector) == [vol, mute])           // the mute was still attempted
        let ro = FakeAudioHAL.speakers(volume: 0.3, muted: true)
        ro.devicesByID[40]?.muteSettable = []
        #expect(throws: Never.self) { try SystemOutputVolume.apply(volume: 0.8, muted: false, hal: ro, environment: none) }
        #expect(ro.writes.map(\.selector) == [vol])
    }

    @Test("OutputVolumeState round-trips through JSON (with and without channel volumes)")
    func codable() throws {
        let s = OutputVolumeState(deviceUID: "BuiltInSpeakerDevice", volume: 0.42, muted: true, volumeSettable: false)
        #expect(try JSONDecoder().decode(OutputVolumeState.self, from: JSONEncoder().encode(s)) == s)
        let c = OutputVolumeState(deviceUID: "USB-DAC", volume: 0.4, muted: false, volumeSettable: true,
                                  channelVolumes: ["1": 0.2, "2": 0.6])
        #expect(try JSONDecoder().decode(OutputVolumeState.self, from: JSONEncoder().encode(c)) == c)
        let legacy = Data(#"{"deviceUID":"X","volume":0.5,"muted":false,"volumeSettable":true}"#.utf8)
        #expect(try JSONDecoder().decode(OutputVolumeState.self, from: legacy).channelVolumes == nil)
    }
}
