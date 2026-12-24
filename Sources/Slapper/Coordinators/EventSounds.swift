// EventSounds.swift — sound slots of the event modes (USB attach/detach sounds, open/close sounds, the lid creak,
// charger, the Anti-Theft siren and cues) turned
// into SoundRequests: SoundResolver (docs/ARCHITECTURE.md §9) → a shuffle bag per resolved group (no immediate
// repeats, like M1's SoundSelector) → volume = slot volume × group gain × master volume, rate ± the group's jitter.
// Also which files the enabled modes may play (EventSoundDemand), so PackService can keep them decoded.
import Foundation
import os
import SlapCore

/// The resolver for every valid pack (manifests only), shared by the events queue and the lid queue.
final class ResolverBox: Sendable {
    private let state = OSAllocatedUnfairLock<SoundResolver?>(initialState: nil)
    var current: SoundResolver? { state.withLock { $0 } }
    func set(_ resolver: SoundResolver?) { state.withLock { $0 = resolver } }
}

/// One sound slot as the modes and the UI's SoundSlot describe it.
struct EventSlot: Sendable, Equatable, Hashable {
    var ref: SoundRef
    var defaultKey: String
    var modePackID: String
    var allowVoiceClips: Bool

    /// USB Moaner: mode pack = SlapperSettings.usbModePackID (Slap Mode's pack while usb.followSlapPack is on).
    static func usb(_ ref: SoundRef, edge: USBEdge, settings: SlapperSettings, dock: Bool = false) -> EventSlot {
        let key = edge == .attached ? EventKey.usbAttach : EventKey.usbDetach
        return EventSlot(ref: ref, defaultKey: dock ? key + ".dock" : key, modePackID: settings.usbModePackID,
                         allowVoiceClips: settings.usb.useVoiceClips)
    }

    /// The Anti-Theft siren loop: alarm.siren1…3 of the siren pack, or (AlarmSiren.voicePack) the voice pack's
    /// clips standing in for alarm.siren1 (SoundResolver: alarm.* → slap.punch, slap).
    static func siren(_ settings: AntiTheftSettings) -> EventSlot {
        switch settings.siren {
        case .voicePack:
            return EventSlot(ref: .pack(id: settings.sirenVoicePackID, key: EventKey.alarmSiren(1)),
                             defaultKey: EventKey.alarmSiren(1), modePackID: settings.sirenVoicePackID, allowVoiceClips: true)
        case .siren1, .siren2, .siren3:
            let n = settings.siren == .siren1 ? 1 : (settings.siren == .siren2 ? 2 : 3)
            return EventSlot(ref: .pack(id: settings.sirenPackID, key: EventKey.alarmSiren(n)),
                             defaultKey: EventKey.alarmSiren(n), modePackID: settings.sirenPackID, allowVoiceClips: false)
        }
    }

    /// Anti-Theft cue (alarm.armed / alarm.disarmed) of the siren pack (the built-in alarm pack as fallback).
    static func alarmCue(_ key: String, settings: AntiTheftSettings) -> EventSlot {
        EventSlot(ref: .pack(id: settings.sirenPackID, key: key), defaultKey: key, modePackID: settings.sirenPackID,
                  allowVoiceClips: false)
    }

    /// Open/close sounds: mode pack "lid", voice clips allowed (§9).
    static func lid(_ transition: LidTransition, settings: LidModeSettings) -> EventSlot {
        transition == .opened
            ? EventSlot(ref: settings.openSound, defaultKey: EventKey.lidOpen, modePackID: lidPackID, allowVoiceClips: true)
            : EventSlot(ref: settings.closeSound, defaultKey: EventKey.lidClose, modePackID: lidPackID, allowVoiceClips: true)
    }

    /// Charger sounds: mode pack "usb" (power.* groups), voice clips allowed (§9).
    static func power(_ ref: SoundRef, edge: PowerEdge) -> EventSlot {
        EventSlot(ref: ref, defaultKey: edge == .connected ? EventKey.powerConnect : EventKey.powerDisconnect,
                  modePackID: powerPackID, allowVoiceClips: true)
    }

    /// The Lid Creak loop (`lid.creak` of the creak pack; never voice clips).
    static func creak(_ settings: LidModeSettings) -> EventSlot {
        EventSlot(ref: .pack(id: settings.creakPackID, key: EventKey.lidCreak), defaultKey: EventKey.lidCreak,
                  modePackID: settings.creakPackID, allowVoiceClips: false)
    }

    /// A preview from the settings UI (SlapperModel.preview): voice clips as the slot's mode allows them
    /// (USB: usb.useVoiceClips; open/close and charger: yes; loops: no).
    static func preview(_ ref: SoundRef, defaultKey: String, modePackID: String, settings: SlapperSettings) -> EventSlot {
        let voice: Bool
        if defaultKey.hasPrefix("usb.") {
            voice = settings.usb.useVoiceClips
        } else {
            voice = !PackFormat.loopKeyPrefixes.contains { defaultKey.hasPrefix($0) }
        }
        return EventSlot(ref: ref, defaultKey: defaultKey, modePackID: modePackID, allowVoiceClips: voice)
    }

    static let lidPackID = "lid"
    static let powerPackID = "usb"

    func resolve(_ resolver: SoundResolver) -> SoundResolution? {
        resolver.resolve(ref, defaultKey: defaultKey, modePackID: modePackID, allowVoiceClips: allowVoiceClips)
    }
}

extension EventSlot {
    /// The slot's mode volume for a preview (rule volumes are not known there).
    static func previewVolume(defaultKey: String, settings: SlapperSettings) -> Double {
        if defaultKey.hasPrefix("usb.") { return settings.usb.volume }
        if defaultKey.hasPrefix(EventKey.lidCreak) { return settings.lid.creakVolume }
        if defaultKey.hasPrefix("lid.") { return settings.lid.openCloseVolume }
        if defaultKey.hasPrefix("power.") { return settings.power.volume }
        return 1
    }
}

/// A resolved, picked sound for one event (or a preview).
struct EventSound: Sendable, Equatable {
    var request: SoundRequest
    var packID: String
    var groupKey: String
    var file: String
    var isLoop: Bool

    /// "usb/usb-attach_03.caf" for the decision log.
    var label: String { "\(packID)/\(file)" }
}

/// Shuffle bags per resolved group: every file once (random order) before a refill, never the same file twice
/// in a row (a group with 2+ files). Confined to one queue.
struct EventClipPicker {
    private var rng: SplitMix64
    private var bags: [String: [URL]] = [:]
    private var last: [String: URL] = [:]

    init(seed: UInt64? = nil) {
        var system = SystemRandomNumberGenerator()
        rng = SplitMix64(seed: seed ?? system.next())
    }

    /// volume = slotVolume × group gain × masterVolume (each clamped, 0…1); rate = 1 ± uniform(rateJitter).
    mutating func sound(for resolution: SoundResolution, slotVolume: Double, masterVolume: Double) -> EventSound? {
        guard !resolution.urls.isEmpty else { return nil }
        let url = draw(resolution)
        let volume = Self.unit(Self.unit(slotVolume) * max(0, resolution.group.gain ?? 1) * Self.unit(masterVolume))
        let jitter = min(max(resolution.group.rateJitter ?? 0, 0), SoundPack.maxRateJitter)
        let rate = jitter > 0 ? 1 + Double.random(in: -jitter...jitter, using: &rng) : 1
        return EventSound(request: SoundRequest(url: url, volume: Float(volume), rate: Float(rate)),
                          packID: resolution.packID, groupKey: resolution.groupKey, file: url.lastPathComponent,
                          isLoop: resolution.isLoop)
    }

    private mutating func draw(_ r: SoundResolution) -> URL {
        let key = r.packID + "/" + r.groupKey + (r.urls.count == 1 ? "/" + r.urls[0].lastPathComponent : "")
        var bag = bags[key] ?? []
        if bag.isEmpty || !bag.allSatisfy(r.urls.contains) { bag = r.urls.shuffled(using: &rng) }
        if let previous = last[key], bag.count > 1, bag[bag.count - 1] == previous {
            let others = bag.indices.dropLast().filter { bag[$0] != previous }
            if let i = others.randomElement(using: &rng) { bag.swapAt(i, bag.count - 1) }
        }
        let url = bag.removeLast()
        bags[key] = bag
        last[key] = url
        return url
    }

    static func unit(_ v: Double) -> Double { v.isFinite ? min(max(v, 0), 1) : 0 }
}

/// The files the enabled event modes may play, so they stay decoded (PackService.setEventURLs). A USB direction
/// that is switched off (usb.playOnAttach / playOnDetach) and the arm/disarm cues while antiTheft.playArmCues is
/// off are left out: they never play.
enum EventSoundDemand {
    static func slots(_ s: SlapperSettings) -> [EventSlot] {
        var slots: [EventSlot] = []
        if s.usb.enabled {
            for edge in [USBEdge.attached, .detached] where edge == .attached ? s.usb.playOnAttach : s.usb.playOnDetach {
                if s.usb.playForUnlistedDevices { slots.append(.usb(.packDefault, edge: edge, settings: s)) }
                for rule in s.usb.rules where rule.enabled {
                    slots.append(.usb(edge == .attached ? rule.attach : rule.detach, edge: edge, settings: s))
                }
            }
        }
        if s.lid.openCloseEnabled {
            slots.append(.lid(.opened, settings: s.lid))
            slots.append(.lid(.closed, settings: s.lid))
        }
        if s.lid.creakEnabled { slots.append(.creak(s.lid)) }
        if s.power.enabled {
            for edge in [PowerEdge.connected, .disconnected] {
                slots.append(.power(edge == .connected ? s.power.connectSound : s.power.disconnectSound, edge: edge))
                for rule in s.power.chargerRules where rule.enabled {
                    let ref = edge == .connected ? rule.connect : rule.disconnect
                    if ref != .packDefault { slots.append(.power(ref, edge: edge)) }
                }
            }
        }
        if s.antiTheft.enabled {
            slots.append(.siren(s.antiTheft))
            if s.antiTheft.playArmCues {
                slots.append(.alarmCue(EventKey.alarmArmed, settings: s.antiTheft))
                slots.append(.alarmCue(EventKey.alarmDisarmed, settings: s.antiTheft))
            }
        }
        var seen = Set<EventSlot>()
        return slots.filter { $0.ref != .none && seen.insert($0).inserted }
    }

    /// Every file of every resolvable slot, in slot order (de-duplicated).
    static func urls(_ s: SlapperSettings, resolver: SoundResolver) -> [URL] {
        var seen = Set<URL>()
        var out: [URL] = []
        for slot in slots(s) {
            guard let r = slot.resolve(resolver) else { continue }
            for url in r.urls where seen.insert(url).inserted { out.append(url) }
        }
        return out
    }
}

/// Dark-wake filter for the open sound (docs/ARCHITECTURE.md §5.4). Nil = play. Suppressed:
///   - a wake without Graphics|Audio (System Capabilities & 0x06 != 0x06: dark wake, nobody is looking);
///   - a hinge known to be below 8° (the las says the lid is still shut);
///   - a clamshell "open" message while the registry still reports the clamshell closed (phantom message).
/// The clamshell state is not used against an angle-based open: the clamshell sensor may flip later in the
/// opening than openTriggerAngle.
enum LidOpenFilter {
    static let minimumAngle = 8.0

    static func suppression(capabilities: UInt32?, clamshellClosed: Bool?, angle: Double?,
                            via: LidTriggerSource) -> String? {
        if let c = capabilities, c & 0x06 != 0x06 { return String(format: "dark wake (System Capabilities 0x%X)", c) }
        if let a = angle, a.isFinite, a < minimumAngle { return String(format: "dark wake (angle %.1f° < 8°)", a) }
        if via == .clamshell, clamshellClosed == true { return "dark wake (clamshell still closed)" }
        return nil
    }
}
