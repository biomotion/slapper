// SoundResolver.swift — turns a SoundRef + event key into concrete files. See docs/ARCHITECTURE.md §9.
import Foundation

/// The files chosen for one sound slot.
public struct SoundResolution: Sendable, Equatable {
    public var packID: String
    /// The group key that matched (after fallback), e.g. "slap" for a usb.attach served by voice clips.
    public var groupKey: String
    public var group: SoundGroup
    /// Absolute URLs (one for .file refs, the group's files otherwise).
    public var urls: [URL]
    /// True when the files are loops (SoundPack.isLoop).
    public var isLoop: Bool

    public init(packID: String, groupKey: String, group: SoundGroup, urls: [URL], isLoop: Bool) {
        self.packID = packID; self.groupKey = groupKey; self.group = group; self.urls = urls; self.isLoop = isLoop
    }
}

/// Resolves sound slots against the loaded packs. Immutable value: rebuild it when packs change.
///
/// Order for `.pack(id, key)` / `.packDefault`:
///   1. the pack, along `fallbackKeys(for: key, allowVoiceClips:)`
///   2. each pack of `eventPackFallback` (default PackFormat.eventPackFallback), exact key chain only
///      (prefix chain, never voice clips)
///   3. nil (the caller logs "no sound for <key>").
/// `.file(packID, file)` resolves only if the pack lists that file in some group (its group's gain applies).
public struct SoundResolver: Sendable {
    public let packs: [String: SoundPack]
    public let eventPackFallback: [String]

    public init(packs: [String: SoundPack], eventPackFallback: [String] = PackFormat.eventPackFallback) {
        self.packs = packs
        self.eventPackFallback = eventPackFallback
    }

    /// `modePackID` is the mode's selected pack, used for `.packDefault`.
    public func resolve(_ ref: SoundRef, defaultKey: String, modePackID: String, allowVoiceClips: Bool) -> SoundResolution? {
        switch ref {
        case .none:
            return nil
        case .packDefault:
            return resolve(packID: modePackID, key: defaultKey, allowVoiceClips: allowVoiceClips)
        case .pack(let id, let key):
            return resolve(packID: id, key: key ?? defaultKey, allowVoiceClips: allowVoiceClips)
        case .file(let packID, let file):
            return resolveFile(packID: packID, file: file, defaultKey: defaultKey)
        }
    }

    /// The key chain tried inside one pack: SoundPack.fallbackChain(key), then — only if `allowVoiceClips` and
    /// the key is not a slap key — the voice fallback: usb.attach/lid.open/power.connect → "slap.slap", "slap";
    /// usb.detach/lid.close/power.disconnect → "slap.tap", "slap"; combo.* → "slap"; alarm.* → "slap.punch", "slap".
    /// Sub-keys follow their parent ("usb.attach.dock" uses the usb.attach voice keys); other keys (lid.creak,
    /// unknown keys) get no voice fallback.
    public static func fallbackKeys(for key: String, allowVoiceClips: Bool) -> [String] {
        var keys = SoundPack.fallbackChain(key)
        guard allowVoiceClips, !isSlapKey(key), let voice = voiceFallback(for: key) else { return keys }
        for k in voice where !keys.contains(k) { keys.append(k) }
        return keys
    }

    // MARK: - Private

    private static let attachLike: Set<String> = [EventKey.usbAttach, EventKey.lidOpen, EventKey.powerConnect]
    private static let detachLike: Set<String> = [EventKey.usbDetach, EventKey.lidClose, EventKey.powerDisconnect]

    private static func isSlapKey(_ key: String) -> Bool {
        key == EventKey.slap || key.hasPrefix(EventKey.slap + ".")
    }

    private static func voiceFallback(for key: String) -> [String]? {
        for k in SoundPack.fallbackChain(key) {
            if attachLike.contains(k) { return [EventKey.slap(.slap), EventKey.slap] }
            if detachLike.contains(k) { return [EventKey.slap(.tap), EventKey.slap] }
        }
        if key.hasPrefix("combo.") { return [EventKey.slap] }
        if key.hasPrefix("alarm.") { return [EventKey.slap(.punch), EventKey.slap] }
        return nil
    }

    private func resolve(packID: String, key: String, allowVoiceClips: Bool) -> SoundResolution? {
        if let pack = packs[packID],
           let hit = firstGroup(in: pack, keys: Self.fallbackKeys(for: key, allowVoiceClips: allowVoiceClips)) {
            return resolution(packID: packID, pack: pack, key: hit.key, group: hit.group)
        }
        let chain = SoundPack.fallbackChain(key)
        for fallbackID in eventPackFallback where fallbackID != packID {
            if let pack = packs[fallbackID], let hit = firstGroup(in: pack, keys: chain) {
                return resolution(packID: fallbackID, pack: pack, key: hit.key, group: hit.group)
            }
        }
        return nil
    }

    private func firstGroup(in pack: SoundPack, keys: [String]) -> (key: String, group: SoundGroup)? {
        for k in keys {
            if let g = pack.manifest.groups[k], !g.files.isEmpty { return (k, g) }
        }
        return nil
    }

    private func resolution(packID: String, pack: SoundPack, key: String, group: SoundGroup) -> SoundResolution {
        SoundResolution(packID: packID, groupKey: key, group: group, urls: pack.urls(of: group), isLoop: pack.isLoop(key))
    }

    /// The group that lists `file`: preferably one on the slot's key chain, else the first in key order.
    private func resolveFile(packID: String, file: String, defaultKey: String) -> SoundResolution? {
        guard let pack = packs[packID] else { return nil }
        let listing = pack.manifest.groups.filter { $0.value.files.contains(file) }
        guard !listing.isEmpty else { return nil }
        let key = SoundPack.fallbackChain(defaultKey).first(where: { listing[$0] != nil }) ?? listing.keys.min()!
        let group = listing[key]!
        return SoundResolution(packID: packID, groupKey: key, group: group,
                               urls: [pack.directory.appendingPathComponent(file)], isLoop: pack.isLoop(key))
    }
}
