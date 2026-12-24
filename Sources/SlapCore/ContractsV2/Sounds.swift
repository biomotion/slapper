// Sounds.swift — v2 contract: how settings refer to sounds, and what the modes ask the audio and visual
// layers to do (docs/ARCHITECTURE.md §4, §9). Pure data.
import Foundation

/// A user-selectable sound for one event slot (USB rule, lid open/close, charger, siren …).
///
/// Resolution (SoundResolver): `.packDefault` = the mode's selected pack + the slot's default event key;
/// `.pack(id, key)` = that pack, `key` or (nil) the slot's default key; `.file` = one file of a pack
/// (typically an imported custom pack). Missing keys fall back along `SoundResolver.fallbackKeys`, then
/// through `PackFormat.eventPackFallback`; an unresolvable ref plays nothing (logged, never crashes).
public enum SoundRef: Codable, Sendable, Hashable {
    case none
    case packDefault
    case pack(id: String, key: String?)
    case file(packID: String, file: String)
}

/// Logical output channels. Used for cancellation (stop all announcer lines when an alarm starts),
/// ducking (creak under lid open/close) and logs.
public enum SoundChannel: String, Codable, Sendable, CaseIterable {
    case slap, announcer, event, loop, alarm, preview
}

/// Arbitration priority (higher wins inside an arbiter window). Values are spaced so new sources can slot in.
public enum SoundPriority: Int, Codable, Sendable, Comparable, CaseIterable {
    case portGeneric = 10
    case usbDefault = 20
    case impact = 30
    case power = 40
    case lidDiscrete = 45
    case usbCategory = 50
    case usbRule = 100
    case preview = 500
    case alarm = 1000

    public static func < (a: SoundPriority, b: SoundPriority) -> Bool { a.rawValue < b.rawValue }
}

/// One sound a mode wants played: the fully resolved request plus scheduling metadata.
public struct PlannedSound: Sendable, Equatable {
    public var request: SoundRequest
    /// Seconds after "now" (announcer lines: ComboConfig.announcerDelay). 0 = immediately.
    public var delay: Double
    public var channel: SoundChannel
    public var priority: SoundPriority
    /// The resolved group key (logs and tests), e.g. "combo.tier3".
    public var key: String

    public init(request: SoundRequest, delay: Double = 0, channel: SoundChannel, priority: SoundPriority, key: String) {
        self.request = request; self.delay = delay; self.channel = channel; self.priority = priority; self.key = key
    }
}

/// Combo screen flash request. SlapVisual enforces the photosensitivity limits (≤ 3 flashes/s, opacity cap,
/// Reduce Motion), so a planner may ask for more than will be shown.
public struct FlashIntent: Sendable, Equatable {
    /// 0...1 before the user's strength setting is applied; grows with the combo tier.
    public var strength: Double
    /// Combo tier that produced it (0 = plain hit).
    public var tier: Int

    public init(strength: Double, tier: Int) { self.strength = strength; self.tier = tier }
}
