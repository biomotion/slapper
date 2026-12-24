// SoundRefLogic.swift — the decisions behind SoundRefPicker, as pure functions on SoundRef / PackSummary values:
// what each event slot means (SoundSlot), which packs, keys and files a picker offers, how switching between
// 預設／音效包／單一檔案／不出聲 rewrites the ref, and what will actually play (a mirror of SoundResolver's order on
// pack summaries, so the caption under a picker says the truth without decoding audio).
import Foundation
import SlapCore

// MARK: - Slots

/// One user-selectable sound slot: the event key it plays, the pack `.packDefault` (and `.pack(id, nil)`'s key)
/// refers to, and whether a voice pack's slap clips may stand in for a missing event key.
///
/// The app resolves (and previews) a slot with the same three values: USB → the USB sound pack (usbModePackID)
/// and `usb.useVoiceClips`; open/close → the built-in `lid` pack; charger (mode sounds and charger rules) → the
/// built-in `usb` pack, whose `power.*` groups hold the charger sounds (docs/ARCHITECTURE.md §9). An explicit
/// voice pack chosen for a lid or charger slot plays its slap clips (voice clips allowed).
struct SoundSlot: Equatable, Sendable {
    var defaultKey: String
    var modePackID: String
    var allowVoiceClips: Bool

    /// Mode pack of the open/close sounds (§9: 開／闔蓋 → lid).
    static let lidPackID = "lid"
    /// Mode pack of the charger sounds (§9: 充電器 → usb, power.* groups).
    static let powerPackID = "usb"

    /// USB 插拔音效: the mode pack is SlapperSettings.usbModePackID (the slap pack while it follows the slap pack).
    static func usb(_ edge: USBEdge, settings: SlapperSettings) -> SoundSlot {
        SoundSlot(defaultKey: edge == .attached ? EventKey.usbAttach : EventKey.usbDetach,
                  modePackID: settings.usbModePackID, allowVoiceClips: settings.usb.useVoiceClips)
    }

    static func lid(_ transition: LidTransition) -> SoundSlot {
        SoundSlot(defaultKey: transition == .opened ? EventKey.lidOpen : EventKey.lidClose,
                  modePackID: lidPackID, allowVoiceClips: true)
    }

    static func power(_ edge: PowerEdge) -> SoundSlot {
        SoundSlot(defaultKey: edge == .connected ? EventKey.powerConnect : EventKey.powerDisconnect,
                  modePackID: powerPackID, allowVoiceClips: true)
    }

    /// The creak loop of the 蓋子吱嘎聲 pack (`lid.creak`, falls back to the built-in creak pack).
    static func creak(packID: String) -> SoundSlot {
        SoundSlot(defaultKey: EventKey.lidCreak, modePackID: packID, allowVoiceClips: false)
    }
}

// MARK: - Resolution

/// What a slot will play, worked out on pack summaries (keys) and, for single files, the manifests' file lists.
enum SoundRefResolution: Equatable, Sendable {
    enum Fallback: Equatable, Sendable {
        /// The requested key itself.
        case exact
        /// A shorter key on the prefix chain ("usb.attach.dock" → "usb.attach").
        case prefix
        /// A voice pack's slap clips stand in (SoundResolver.fallbackKeys with voice clips allowed).
        case voice
        /// The pack lacks the key; a built-in event pack (PackFormat.eventPackFallback) serves it.
        case eventPack(requested: String)
    }

    enum Silence: Equatable, Sendable {
        /// `.none`: the user chose silence.
        case chosen
        /// The pack is not installed (e.g. an imported pack that was removed) and no event pack has the key.
        case missingPack(String)
        /// Neither the pack nor any built-in event pack has the key.
        case missingKey(String)
        /// `.file`: the pack does not list this file.
        case missingFile(packID: String, file: String)
    }

    case group(packID: String, key: String, fallback: Fallback)
    /// One file of a pack; `key` is the group listing it (nil when the pack's file list is unknown).
    case file(packID: String, file: String, key: String?)
    case silent(Silence)

    var isSilent: Bool {
        if case .silent = self { return true }
        return false
    }
}

/// The file list of a pack (group key → files in manifest order) or nil when unknown.
typealias PackGroupsLookup = (String) -> [String: [String]]?

enum SoundRefLogic {
    /// SoundResolver's order (docs/ARCHITECTURE.md §9) on summaries: the pack along
    /// SoundResolver.fallbackKeys, then each built-in event pack along the plain prefix chain, else silence.
    /// `.file` resolves only if the pack lists the file (unknown file lists are trusted).
    static func resolve(_ ref: SoundRef, slot: SoundSlot, packs: [PackSummary],
                        groups: PackGroupsLookup = { _ in nil }) -> SoundRefResolution {
        switch ref {
        case .none:
            return .silent(.chosen)
        case .packDefault:
            return resolve(packID: slot.modePackID, key: slot.defaultKey, slot: slot, packs: packs)
        case .pack(let id, let key):
            return resolve(packID: id, key: key ?? slot.defaultKey, slot: slot, packs: packs)
        case .file(let packID, let file):
            guard packs.contains(where: { $0.id == packID }) else { return .silent(.missingPack(packID)) }
            guard let listing = groups(packID) else { return .file(packID: packID, file: file, key: nil) }
            let listed = listing.filter { $0.value.contains(file) }
            guard !listed.isEmpty else { return .silent(.missingFile(packID: packID, file: file)) }
            let key = SoundPack.fallbackChain(slot.defaultKey).first(where: { listed[$0] != nil }) ?? listed.keys.min()!
            return .file(packID: packID, file: file, key: key)
        }
    }

    private static func resolve(packID: String, key: String, slot: SoundSlot, packs: [PackSummary]) -> SoundRefResolution {
        let byID = Dictionary(packs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let chain = SoundPack.fallbackChain(key)
        if let pack = byID[packID] {
            for k in SoundResolver.fallbackKeys(for: key, allowVoiceClips: slot.allowVoiceClips) where pack.keys.contains(k) {
                let fallback: SoundRefResolution.Fallback = k == key ? .exact : chain.contains(k) ? .prefix : .voice
                return .group(packID: packID, key: k, fallback: fallback)
            }
        }
        for fallbackID in PackFormat.eventPackFallback where fallbackID != packID {
            guard let pack = byID[fallbackID] else { continue }
            if let k = chain.first(where: { pack.keys.contains($0) }) {
                return .group(packID: fallbackID, key: k, fallback: .eventPack(requested: packID))
            }
        }
        return .silent(byID[packID] == nil ? .missingPack(packID) : .missingKey(key))
    }

    // MARK: Picker choices

    /// The first level of the picker.
    enum Choice: String, CaseIterable, Hashable, Sendable {
        case packDefault, pack, file, none
    }

    /// The ref that actually plays: `.packDefault` stands for `defaultRef` where the slot defines one (a charger
    /// rule's 預設 is the 電源 tab's own connect / disconnect sound, ChargerRuleEngine.sound).
    static func effective(_ ref: SoundRef, defaultRef: SoundRef?) -> SoundRef {
        guard ref == .packDefault, let defaultRef else { return ref }
        return defaultRef
    }

    static func choice(of ref: SoundRef) -> Choice {
        switch ref {
        case .packDefault: .packDefault
        case .pack: .pack
        case .file: .file
        case .none: .none
        }
    }

    /// Group keys a one-shot slot may name: everything but loops (lid.creak, alarm.siren*).
    static func oneShotKeys(_ pack: PackSummary) -> [String] {
        pack.keys.filter { !PackFormat.isLoopKey($0) }
    }

    /// How well `pack` serves the slot by itself: 0 = has the key (or a prefix), 1 = through voice clips,
    /// 2 = only with an explicitly chosen key, nil = nothing usable.
    static func fitness(_ pack: PackSummary, slot: SoundSlot) -> Int? {
        let chain = SoundPack.fallbackChain(slot.defaultKey)
        if chain.contains(where: pack.keys.contains) { return 0 }
        let voice = SoundResolver.fallbackKeys(for: slot.defaultKey, allowVoiceClips: slot.allowVoiceClips)
        if voice.contains(where: pack.keys.contains) { return 1 }
        return oneShotKeys(pack).isEmpty ? nil : 2
    }

    /// Packs a `.pack` choice lists: usable ones (fitness), hidden ones only if currently chosen. Order: packs
    /// that have the event key, then voice packs, then the rest; inside each group the slap picker's order.
    static func candidatePacks(_ packs: [PackSummary], slot: SoundSlot, hidden: [String] = [],
                               including current: String? = nil) -> [PackSummary] {
        packs.compactMap { p -> (PackSummary, Int)? in
            guard let f = fitness(p, slot: slot) else { return p.id == current ? (p, 3) : nil }
            guard !hidden.contains(p.id) || p.id == current else { return nil }
            return (p, f)
        }
        .sorted { a, b in a.1 != b.1 ? a.1 < b.1 : PackListLogic.pickerOrder(a.0, b.0) }
        .map(\.0)
    }

    /// Keys a `.pack(id, key)` may name for this slot: the slot's own chain first, then its voice keys, then the
    /// remaining one-shot keys alphabetically.
    static func keyChoices(_ pack: PackSummary, slot: SoundSlot) -> [String] {
        let keys = oneShotKeys(pack)
        let preferred = SoundResolver.fallbackKeys(for: slot.defaultKey, allowVoiceClips: true).filter(keys.contains)
        return preferred + keys.filter { !preferred.contains($0) }.sorted()
    }

    /// Files a `.file` choice lists, grouped by key: the slot's keys first (as keyChoices), loops left out.
    static func fileChoices(_ groups: [String: [String]], slot: SoundSlot) -> [(key: String, files: [String])] {
        let keys = groups.keys.filter { !PackFormat.isLoopKey($0) && !(groups[$0]?.isEmpty ?? true) }
        let preferred = SoundResolver.fallbackKeys(for: slot.defaultKey, allowVoiceClips: true).filter(keys.contains)
        let ordered = preferred + keys.filter { !preferred.contains($0) }.sorted()
        return ordered.map { ($0, groups[$0] ?? []) }
    }

    /// The ref after the user picks another first-level choice. Switching to 音效包 keeps the pack of a single-file
    /// ref, else starts at the slot's own pack (or the best candidate); 單一檔案 starts with the best file of the
    /// current pack, else of the first imported pack with files, else of the slot's pack. Nothing usable → unchanged.
    static func switching(_ ref: SoundRef, to choice: Choice, slot: SoundSlot, packs: [PackSummary],
                          groups: PackGroupsLookup) -> SoundRef {
        switch choice {
        case .packDefault: return .packDefault
        case .none: return .none
        case .pack:
            if case .pack = ref { return ref }
            if case .file(let packID, _) = ref, packs.contains(where: { $0.id == packID }) { return .pack(id: packID, key: nil) }
            let candidates = candidatePacks(packs, slot: slot)
            if let own = candidates.first(where: { $0.id == slot.modePackID }) { return .pack(id: own.id, key: nil) }
            return candidates.first.map { .pack(id: $0.id, key: nil) } ?? ref
        case .file:
            if case .file = ref { return ref }
            var order: [String] = []
            if case .pack(let id, _) = ref { order.append(id) }
            order += packs.filter { $0.source == .user }.sorted(by: PackListLogic.pickerOrder).map(\.id)
            order.append(slot.modePackID)
            order += candidatePacks(packs, slot: slot).map(\.id)
            for id in order where packs.contains(where: { $0.id == id }) {
                if let file = firstFile(packID: id, preferredKey: preferredKey(of: ref, slot: slot), slot: slot, groups: groups) {
                    return .file(packID: id, file: file)
                }
            }
            return ref
        }
    }

    /// `.pack` with another pack: keeps the explicit key if the new pack has it, else the slot's key (nil).
    /// `.file` with another pack: its best file for the slot (unchanged if that pack has none).
    static func settingPack(_ id: String, in ref: SoundRef, slot: SoundSlot, packs: [PackSummary],
                            groups: PackGroupsLookup) -> SoundRef {
        switch ref {
        case .pack(_, let key):
            let keep = key.flatMap { k in packs.first(where: { $0.id == id })?.keys.contains(k) == true ? k : nil }
            return .pack(id: id, key: keep)
        case .file:
            guard let file = firstFile(packID: id, preferredKey: slot.defaultKey, slot: slot, groups: groups) else { return ref }
            return .file(packID: id, file: file)
        case .none, .packDefault:
            return .pack(id: id, key: nil)
        }
    }

    private static func preferredKey(of ref: SoundRef, slot: SoundSlot) -> String {
        if case .pack(_, let key?) = ref { return key }
        return slot.defaultKey
    }

    private static func firstFile(packID: String, preferredKey: String, slot: SoundSlot, groups: PackGroupsLookup) -> String? {
        guard let listing = groups(packID) else { return nil }
        if let files = SoundPack.fallbackChain(preferredKey).lazy.compactMap({ listing[$0] }).first(where: { !$0.isEmpty }) {
            return files.first
        }
        return fileChoices(listing, slot: slot).first?.files.first
    }

    // MARK: Text

    /// Caption under a picker: what will play (and why, when it falls back).
    static func describe(_ resolution: SoundRefResolution, slot: SoundSlot, packs: [PackSummary],
                         groups: PackGroupsLookup = { _ in nil }) -> String {
        func name(_ id: String) -> String { PackNames.display(id: id, packs: packs) }
        func count(_ id: String, _ key: String) -> String {
            guard let n = groups(id)?[key]?.count, n > 0 else { return "" }
            return n == 1 ? "（1 個音效）" : "（\(n) 個音效隨機）"
        }
        let wanted = L10n.inline(L10n.eventKey(slot.defaultKey))
        switch resolution {
        case .group(let id, let key, .exact), .group(let id, let key, .prefix):
            return "會播放「\(name(id))」的「\(L10n.eventKey(key))」\(count(id, key))。"
        case .group(let id, let key, .voice):
            return "「\(name(id))」沒有\(wanted)音效，改用它的「\(L10n.eventKey(key))」\(count(id, key))。"
        case .group(let id, let key, .eventPack(let requested)):
            let reason = packs.contains(where: { $0.id == requested }) ? "沒有\(wanted)音效" : "已經不存在"
            return "「\(name(requested))」\(reason)，改用內建「\(name(id))」的「\(L10n.eventKey(key))」\(count(id, key))。"
        case .file(let id, let file, _):
            return "只播放「\(name(id))」裡的 \(file)。"
        case .silent(.chosen):
            return "不出聲。"
        case .silent(.missingPack(let id)):
            return "找不到音效包「\(id)」，不會出聲。"
        case .silent(.missingKey):
            return "找不到可用的\(wanted)音效，不會出聲。"
        case .silent(.missingFile(let id, let file)):
            return "「\(name(id))」裡沒有 \(file)，不會出聲。"
        }
    }

    /// Short form for rule rows ("預設", "不出聲", "USB 插拔・USB 拔除", "meow.caf").
    static func shortLabel(_ ref: SoundRef, packs: [PackSummary]) -> String {
        switch ref {
        case .none: "不出聲"
        case .packDefault: "預設"
        case .pack(let id, let key):
            PackNames.display(id: id, packs: packs) + (key.map { "・" + L10n.eventKey($0) } ?? "")
        case .file(_, let file): (file as NSString).lastPathComponent
        }
    }
}

// MARK: - Pack names

/// The name a pack is shown with. Two built-in manifests still carry the old wording ("開合蓋", "開合吱嘎聲");
/// they are shown with the current terms (蓋子). Any other name — and these two once their manifests are
/// renamed — is shown as the manifest has it.
enum PackNames {
    private static let renamed: [String: (old: String, new: String)] = [
        "lid": ("開合蓋", "開蓋／闔蓋"),
        "creak": ("開合吱嘎聲", "蓋子吱嘎聲"),
    ]

    static func display(_ pack: PackSummary) -> String {
        if pack.source == .builtIn, let r = renamed[pack.id], pack.name == r.old { return r.new }
        return pack.name
    }

    /// By id over `packs`; the id itself when the pack is not installed.
    static func display(id: String, packs: [PackSummary]) -> String {
        packs.first(where: { $0.id == id }).map(display) ?? id
    }
}

// MARK: - Pack file lists

/// Group → file lists read from each pack's manifest.json (read-only, cached by path and modification date),
/// for the single-file picker and the clip counts in captions. Main actor only (views).
@MainActor
final class PackManifestIndex {
    static let shared = PackManifestIndex()

    private struct Entry {
        var modified: Date?
        var groups: [String: [String]]?
    }

    private var cache: [String: Entry] = [:]

    /// Non-empty groups of the pack (nil when the manifest cannot be read).
    func groups(for summary: PackSummary) -> [String: [String]]? {
        let url = summary.directory.appendingPathComponent(SoundPack.manifestFileName)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let hit = cache[url.path], hit.modified == modified { return hit.groups }
        let groups = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SoundPackManifest.self, from: $0) }
            .map { manifest in manifest.groups.filter { !$0.value.files.isEmpty }.mapValues(\.files) }
        cache[url.path] = Entry(modified: modified, groups: groups)
        return groups
    }

    /// Lookup by pack id over `packs` (what SoundRefLogic takes).
    func lookup(_ packs: [PackSummary]) -> PackGroupsLookup {
        let byID = Dictionary(packs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return { [weak self] id in
            MainActor.assumeIsolated { byID[id].flatMap { self?.groups(for: $0) } }
        }
    }
}
