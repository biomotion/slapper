// SystemOutputVolume.swift — default output device volume/mute.
// CoreAudio kAudioDevicePropertyVolumeScalar / kAudioDevicePropertyMute on the output scope, main element or
// channels 1+2 when the device has no main-element control.
//
// Used ONLY by the Anti-Theft alarm, and only after the original state has been written to the RestoreJournal.
// SLAPPER_MUTE=1 or SLAPPER_SAFE_MODE=1 turn `apply` (and every write) into a no-op that throws
// `.disabledBySafeMode`, so the caller can log it. `restore` of a device that is not connected (unplugged USB
// speakers, a display with speakers) throws `.deviceNotFound` in every mode: the caller keeps the original journaled
// and restores it when the device comes back (OutputDeviceObserver) or at the next launch.
// Devices without a main-element volume keep each channel's own value (left / right balance), restored per channel.
// Never touches input devices. All HAL access goes through `AudioHAL`, so tests run against a fake.
import CoreAudio
import Foundation

/// A device's output state, enough to restore it exactly.
public struct OutputVolumeState: Codable, Sendable, Equatable {
    /// kAudioDevicePropertyDeviceUID of the device the state belongs to.
    public var deviceUID: String
    public var volume: Float
    public var muted: Bool
    /// False for devices without a settable volume (HDMI, some USB DACs): apply/restore skip the volume.
    public var volumeSettable: Bool
    /// Per-channel volumes ("1", "2") of a device without a main-element volume control, so restore puts the
    /// left / right balance back exactly; nil for main-element devices (and in older journals: `volume` everywhere).
    public var channelVolumes: [String: Float]? = nil

    public init(deviceUID: String, volume: Float, muted: Bool, volumeSettable: Bool) {
        self.deviceUID = deviceUID; self.volume = volume; self.muted = muted; self.volumeSettable = volumeSettable
    }

    public init(deviceUID: String, volume: Float, muted: Bool, volumeSettable: Bool, channelVolumes: [String: Float]?) {
        self.init(deviceUID: deviceUID, volume: volume, muted: muted, volumeSettable: volumeSettable)
        self.channelVolumes = channelVolumes
    }
}

public enum SystemOutputVolumeError: Error, Equatable {
    case noDefaultDevice
    case osStatus(Int32)
    case disabledBySafeMode
    /// restore(): no connected device has this UID (the original stays journaled for later).
    case deviceNotFound
}

public enum SystemOutputVolume {
    /// The alarm never sets the output below this (docs/ARCHITECTURE.md §11.5: at least 0.75, at most 1).
    public static let alarmMinimumVolume: Float = 0.75

    /// The default output device's current state, nil without an output device.
    public static func current() -> OutputVolumeState? {
        current(hal: CoreAudioHAL())
    }

    /// Sets volume (0...1) and mute on the default output device.
    public static func apply(volume: Float, muted: Bool) throws {
        try apply(volume: volume, muted: muted, hal: CoreAudioHAL(), environment: ProcessInfo.processInfo.environment)
    }

    /// Restores `state` on the device with `state.deviceUID` (a different default device is left alone); throws
    /// `.deviceNotFound` when that device is not connected.
    public static func restore(_ state: OutputVolumeState) throws {
        try restore(state, hal: CoreAudioHAL(), environment: ProcessInfo.processInfo.environment)
    }

    /// Alarm override: raises the default output to max(current, `minimumVolume`) (≤ 1) and unmutes it. The caller
    /// journals `current()` first. Returns the state that was applied.
    @discardableResult
    public static func overrideForAlarm(minimumVolume: Float = alarmMinimumVolume) throws -> OutputVolumeState {
        try overrideForAlarm(minimumVolume: minimumVolume, hal: CoreAudioHAL(),
                             environment: ProcessInfo.processInfo.environment)
    }

    /// True when SLAPPER_SAFE_MODE or SLAPPER_MUTE is set (any value but empty / 0 / false / no / off): every
    /// write is then refused.
    public static var isDisabledByEnvironment: Bool {
        systemChangesDisabled(ProcessInfo.processInfo.environment)
    }

    /// Volume the alarm uses for a device currently at `current`.
    public static func alarmTarget(current: Float, minimum: Float = alarmMinimumVolume) -> Float {
        let floor = clamp(minimum)
        return min(1, max(clamp(current), floor))
    }

    // MARK: - Implementation (internal for tests: every entry point takes the HAL and the environment)

    static func systemChangesDisabled(_ env: [String: String]) -> Bool {
        flagSet(env["SLAPPER_SAFE_MODE"]) || flagSet(env["SLAPPER_MUTE"])
    }

    /// Lenient on purpose (a safety switch): anything but empty, 0, false, no, off counts as set.
    static func flagSet(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else { return false }
        return !["0", "false", "no", "off"].contains(v)
    }

    static func current(hal: AudioHAL) -> OutputVolumeState? {
        guard let device = hal.defaultOutputDevice(), let uid = hal.uid(of: device) else { return nil }
        return state(of: device, uid: uid, hal: hal)
    }

    static func state(of device: AudioObjectID, uid: String, hal: AudioHAL) -> OutputVolumeState {
        let volumeElements = elements(kAudioDevicePropertyVolumeScalar, device: device, hal: hal)
        var perElement: [String: Float] = [:]
        for e in volumeElements {
            if let v = hal.float32(kAudioDevicePropertyVolumeScalar, element: e, device: device) { perElement[String(e)] = clamp(v) }
        }
        let readings = Array(perElement.values)
        let volume = readings.isEmpty ? 1 : readings.reduce(0, +) / Float(readings.count)
        let settable = !volumeElements.isEmpty && !readings.isEmpty
            && volumeElements.allSatisfy { hal.isSettable(kAudioDevicePropertyVolumeScalar, element: $0, device: device) }
        let muteElements = elements(kAudioDevicePropertyMute, device: device, hal: hal)
        let muted = muteElements.first.flatMap { hal.uint32(kAudioDevicePropertyMute, element: $0, device: device) }
            .map { $0 != 0 } ?? false
        let channels = volumeElements.contains(kAudioObjectPropertyElementMain) || perElement.isEmpty ? nil : perElement
        return OutputVolumeState(deviceUID: uid, volume: clamp(volume), muted: muted, volumeSettable: settable,
                                 channelVolumes: channels)
    }

    static func apply(volume: Float, muted: Bool, hal: AudioHAL, environment: [String: String]) throws {
        guard !systemChangesDisabled(environment) else { throw SystemOutputVolumeError.disabledBySafeMode }
        guard let device = hal.defaultOutputDevice() else { throw SystemOutputVolumeError.noDefaultDevice }
        try write(volume: clamp(volume), writeVolume: true, muted: muted, device: device, hal: hal)
    }

    static func restore(_ state: OutputVolumeState, hal: AudioHAL, environment: [String: String]) throws {
        // Lookup is read-only: a device that is not connected cannot be restored now (the caller keeps the record).
        guard let device = hal.devices().first(where: { hal.uid(of: $0) == state.deviceUID }) else {
            throw SystemOutputVolumeError.deviceNotFound
        }
        guard !systemChangesDisabled(environment) else { throw SystemOutputVolumeError.disabledBySafeMode }
        try write(volume: clamp(state.volume), writeVolume: state.volumeSettable, muted: state.muted, device: device, hal: hal,
                  channelVolumes: state.channelVolumes)
    }

    /// The device with this UID is connected (read-only).
    public static func isConnected(_ deviceUID: String) -> Bool {
        isConnected(deviceUID, hal: CoreAudioHAL())
    }

    static func isConnected(_ deviceUID: String, hal: AudioHAL) -> Bool {
        hal.devices().contains { hal.uid(of: $0) == deviceUID }
    }

    static func overrideForAlarm(minimumVolume: Float, hal: AudioHAL, environment: [String: String]) throws -> OutputVolumeState {
        guard !systemChangesDisabled(environment) else { throw SystemOutputVolumeError.disabledBySafeMode }
        guard let device = hal.defaultOutputDevice(), let uid = hal.uid(of: device) else {
            throw SystemOutputVolumeError.noDefaultDevice
        }
        let before = state(of: device, uid: uid, hal: hal)
        let target = alarmTarget(current: before.volume, minimum: minimumVolume)
        try write(volume: target, writeVolume: true, muted: false, device: device, hal: hal)
        return OutputVolumeState(deviceUID: uid, volume: before.volumeSettable ? target : before.volume, muted: false,
                                 volumeSettable: before.volumeSettable)
    }

    /// Volume on every settable volume element (a channel's own value from `channelVolumes` when given), mute on
    /// every settable mute element. When the result is muted the mute goes first (no audible step at the new volume);
    /// otherwise the volume goes first. Every element is attempted; the first failure is thrown afterwards.
    private static func write(volume: Float, writeVolume: Bool, muted: Bool, device: AudioObjectID, hal: AudioHAL,
                              channelVolumes: [String: Float]? = nil) throws {
        let volumeElements = writeVolume
            ? elements(kAudioDevicePropertyVolumeScalar, device: device, hal: hal)
                .filter { hal.isSettable(kAudioDevicePropertyVolumeScalar, element: $0, device: device) }
            : []
        let muteElements = elements(kAudioDevicePropertyMute, device: device, hal: hal)
            .filter { hal.isSettable(kAudioDevicePropertyMute, element: $0, device: device) }
        var firstError: OSStatus = noErr
        func note(_ status: OSStatus) { if status != noErr && firstError == noErr { firstError = status } }
        func setVolume() {
            for e in volumeElements {
                let v = channelVolumes?[String(e)].map(clamp) ?? volume
                note(hal.setFloat32(v, kAudioDevicePropertyVolumeScalar, element: e, device: device))
            }
        }
        func setMute() {
            for e in muteElements { note(hal.setUInt32(muted ? 1 : 0, kAudioDevicePropertyMute, element: e, device: device)) }
        }
        if muted { setMute(); setVolume() } else { setVolume(); setMute() }
        if firstError != noErr { throw SystemOutputVolumeError.osStatus(firstError) }
    }

    /// The main element if the device has the control there, else whichever of channels 1 and 2 have it.
    static func elements(_ selector: AudioObjectPropertySelector, device: AudioObjectID, hal: AudioHAL) -> [UInt32] {
        if hal.has(selector, element: kAudioObjectPropertyElementMain, device: device) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { hal.has(selector, element: $0, device: device) }
    }

    private static func clamp(_ v: Float) -> Float { v.isNaN ? 0 : min(max(v, 0), 1) }
}

// MARK: - HAL abstraction

/// The few CoreAudio HAL calls SystemOutputVolume needs, output scope only.
protocol AudioHAL {
    func defaultOutputDevice() -> AudioObjectID?
    func devices() -> [AudioObjectID]
    func uid(of device: AudioObjectID) -> String?
    func has(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool
    func isSettable(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool
    func float32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Float?
    func setFloat32(_ value: Float, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus
    func uint32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> UInt32?
    func setUInt32(_ value: UInt32, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus
}

/// The real HAL (kAudioObjectSystemObject + device objects).
struct CoreAudioHAL: AudioHAL {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioDevicePropertyScopeOutput,
                         element: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    func defaultOutputDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(Self.system, &addr, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    func devices() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyDevices, scope: kAudioObjectPropertyScopeGlobal)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(Self.system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(Self.system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    func uid(of device: AudioObjectID) -> String? {
        var addr = address(kAudioDevicePropertyDeviceUID, scope: kAudioObjectPropertyScopeGlobal)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    func has(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool {
        var addr = address(selector, element: element)
        return AudioObjectHasProperty(device, &addr)
    }

    func isSettable(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Bool {
        var addr = address(selector, element: element)
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(device, &addr, &settable) == noErr && settable.boolValue
    }

    func float32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> Float? {
        var addr = address(selector, element: element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    func setFloat32(_ value: Float, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus {
        var addr = address(selector, element: element)
        var v = Float32(value)
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    func uint32(_ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> UInt32? {
        var addr = address(selector, element: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    func setUInt32(_ value: UInt32, _ selector: AudioObjectPropertySelector, element: UInt32, device: AudioObjectID) -> OSStatus {
        var addr = address(selector, element: element)
        var v = value
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }
}

// MARK: - Device changes

/// Calls `onChange` on the main queue when an audio device is connected or disconnected, or the default output
/// changes (CoreAudio property listeners on the system object; read-only). The Anti-Theft alarm uses it to raise a
/// new default output while the siren sounds and to restore a journaled original once its device is back.
/// `invalidate()` (or deinit) removes the listeners.
public final class OutputDeviceObserver: @unchecked Sendable {
    private let block: AudioObjectPropertyListenerBlock
    private let lock = NSLock()
    private var addresses: [AudioObjectPropertyAddress] = []

    public init(onChange: @escaping @Sendable () -> Void) {
        block = { _, _ in onChange() }
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(system, &addr, DispatchQueue.main, block) == noErr {
                addresses.append(addr)
            }
        }
    }

    /// At least one listener is installed.
    public var isObserving: Bool { lock.withLock { !addresses.isEmpty } }

    public func invalidate() {
        let installed = lock.withLock { () -> [AudioObjectPropertyAddress] in
            defer { addresses = [] }
            return addresses
        }
        let system = AudioObjectID(kAudioObjectSystemObject)
        for var addr in installed {
            _ = AudioObjectRemovePropertyListenerBlock(system, &addr, DispatchQueue.main, block)
        }
    }

    deinit { invalidate() }
}
