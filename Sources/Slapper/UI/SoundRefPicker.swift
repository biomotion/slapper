// SoundRefPicker.swift — the shared picker for one sound slot (USB rule, open/close, charger …): 預設 / 指定音效包
// (pack + group key) / 單一檔案 (one file of a pack, typically an imported one) / 不出聲, a ▶ preview, and a
// caption saying what will actually play (SoundRefLogic mirrors SoundResolver). Emits Form rows, so place it
// directly inside a Section.
import AppKit
import SlapCore
import SwiftUI

struct SoundRefPicker: View {
    let title: String
    @Binding var ref: SoundRef
    let slot: SoundSlot
    let packs: [PackSummary]
    var hiddenPackIDs: [String] = []
    /// What 預設 means here, shown before the resolution caption ("預設是內建的充電器提示音").
    var defaultHint: String? = nil
    /// The ref 預設 stands for when it is not the slot's pack default (charger rules: the mode's sound); the
    /// caption and the preview use it.
    var defaultRef: SoundRef? = nil
    var muted = false
    /// Receives the ref that would play (預設 already replaced by `defaultRef`).
    let onPreview: (SoundRef) -> Void

    var body: some View {
        let lookup = PackManifestIndex.shared.lookup(packs)
        let playing = SoundRefLogic.effective(ref, defaultRef: defaultRef)
        let resolution = SoundRefLogic.resolve(playing, slot: slot, packs: packs, groups: lookup)
        let choice = SoundRefLogic.choice(of: ref)
        Group {
            LabeledContent {
                HStack(spacing: 6) {
                    Picker(title, selection: choiceBinding(lookup)) {
                        ForEach(SoundRefLogic.Choice.allCases, id: \.self) { c in
                            Text(L10n.soundRefChoice(c)).tag(c)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel(title)
                    Button { onPreview(playing) } label: {
                        Image(systemName: "play.circle").font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .disabled(resolution.isSilent)
                    .help(muted ? "靜音中，不會發出聲音" : "試聽")
                    .accessibilityLabel("試聽\(title)")
                }
            } label: {
                Text(title)
            }
            if case .pack(let id, let key) = ref {
                packRow(selected: id, lookup: lookup)
                keyRow(packID: id, selected: key)
            }
            if case .file(let packID, let file) = ref {
                filePackRow(selected: packID, lookup: lookup)
                fileRow(packID: packID, selected: file, lookup: lookup)
            }
            SettingsCaption(caption(choice: choice, resolution: resolution, lookup: lookup))
        }
    }

    // MARK: Rows

    private func packRow(selected: String, lookup: @escaping PackGroupsLookup) -> some View {
        let candidates = SoundRefLogic.candidatePacks(packs, slot: slot, hidden: hiddenPackIDs, including: selected)
        return Picker(selection: Binding(get: { selected }, set: { id in
            ref = SoundRefLogic.settingPack(id, in: ref, slot: slot, packs: packs, groups: lookup)
        })) {
            ForEach(candidates) { p in Text(verbatim: Self.packLabel(p)).tag(p.id) }
            if !candidates.contains(where: { $0.id == selected }) {
                Text(verbatim: "找不到：\(selected)").tag(selected)
            }
        } label: {
            SubRowLabel("音效包")
        }
    }

    private func keyRow(packID: String, selected: String?) -> some View {
        let keys = packs.first(where: { $0.id == packID }).map { SoundRefLogic.keyChoices($0, slot: slot) } ?? []
        return Picker(selection: Binding(get: { selected }, set: { key in ref = .pack(id: packID, key: key) })) {
            Text(verbatim: "自動（\(L10n.eventKey(slot.defaultKey))）").tag(String?.none)
            ForEach(keys, id: \.self) { k in Text(verbatim: L10n.eventKey(k)).tag(Optional(k)) }
            if let selected, !keys.contains(selected) {
                Text(verbatim: L10n.eventKey(selected)).tag(Optional(selected))
            }
        } label: {
            SubRowLabel("音效")
        }
    }

    private func filePackRow(selected: String, lookup: @escaping PackGroupsLookup) -> some View {
        let withFiles = Self.packsWithFiles(packs, slot: slot, hidden: hiddenPackIDs, current: selected, lookup: lookup)
        return Picker(selection: Binding(get: { selected }, set: { id in
            ref = SoundRefLogic.settingPack(id, in: ref, slot: slot, packs: packs, groups: lookup)
        })) {
            ForEach(withFiles) { p in Text(verbatim: Self.packLabel(p)).tag(p.id) }
            if !withFiles.contains(where: { $0.id == selected }) {
                Text(verbatim: "找不到：\(selected)").tag(selected)
            }
        } label: {
            SubRowLabel("音效包")
        }
    }

    private func fileRow(packID: String, selected: String, lookup: @escaping PackGroupsLookup) -> some View {
        let groups = lookup(packID).map { SoundRefLogic.fileChoices($0, slot: slot) } ?? []
        let listed = groups.contains { $0.files.contains(selected) }
        return Picker(selection: Binding(get: { selected }, set: { f in ref = .file(packID: packID, file: f) })) {
            ForEach(groups, id: \.key) { group in
                Section(L10n.eventKey(group.key)) {
                    ForEach(group.files, id: \.self) { f in Text(verbatim: f).tag(f) }
                }
            }
            if !listed { Text(verbatim: "找不到：\(selected)").tag(selected) }
        } label: {
            SubRowLabel("檔案")
        }
    }

    // MARK: Logic glue

    private func choiceBinding(_ lookup: @escaping PackGroupsLookup) -> Binding<SoundRefLogic.Choice> {
        Binding(get: { SoundRefLogic.choice(of: ref) },
                set: { c in ref = SoundRefLogic.switching(ref, to: c, slot: slot, packs: packs, groups: lookup) })
    }

    private func caption(choice: SoundRefLogic.Choice, resolution: SoundRefResolution,
                         lookup: @escaping PackGroupsLookup) -> String {
        let text = SoundRefLogic.describe(resolution, slot: slot, packs: packs, groups: lookup)
        if choice == .packDefault, let defaultHint { return defaultHint + "：" + text }
        return text
    }

    /// Packs offered for a single file: imported packs first, then the slot's candidates; only packs whose
    /// manifest lists one-shot files.
    static func packsWithFiles(_ packs: [PackSummary], slot: SoundSlot, hidden: [String], current: String,
                               lookup: PackGroupsLookup) -> [PackSummary] {
        let ordered = packs.filter { $0.source == .user }.sorted(by: PackListLogic.pickerOrder)
            + SoundRefLogic.candidatePacks(packs, slot: slot, hidden: hidden, including: current).filter { $0.source != .user }
        var seen = Set<String>()
        return ordered.filter { p in
            guard seen.insert(p.id).inserted else { return false }
            guard !hidden.contains(p.id) || p.id == current else { return false }
            return lookup(p.id).map { !SoundRefLogic.fileChoices($0, slot: slot).isEmpty } ?? false
        }
    }

    /// "🔌 USB 插拔", "貓咪（匯入）".
    static func packLabel(_ p: PackSummary) -> String {
        var label = PackNames.display(p)
        if let s = p.symbol, !s.isEmpty, !PackListLogic.looksLikeSFSymbol(s) { label = s + " " + label }
        if p.source != .builtIn { label += "（\(L10n.packSource(p.source))）" }
        return label
    }
}

/// Indented label of a picker's dependent row (音效包 / 音效 / 檔案 under the slot's main row).
struct SubRowLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .padding(.leading, 14)
    }
}

/// Pack picker rows for a mode's own pack (USB 插拔音效, 蓋子吱嘎聲): name with emoji, imported tag.
struct ModePackPicker: View {
    let title: String
    @Binding var packID: String
    let candidates: [PackSummary]

    var body: some View {
        Picker(title, selection: $packID) {
            ForEach(candidates) { p in Text(verbatim: SoundRefPicker.packLabel(p)).tag(p.id) }
            if !candidates.contains(where: { $0.id == packID }) {
                Text(verbatim: "找不到：\(packID)").tag(packID)
            }
        }
    }
}

/// "音量 ──●── 80%" row used by the mode tabs.
struct VolumeRow: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value }, set: { v in
                    value = SliderMath.quantize(v, step: SliderSpec.volumeStep, in: SliderSpec.volume)
                }), in: SliderSpec.volume)
                .labelsHidden()
                .frame(width: 180)
                .accessibilityLabel(title)
                Text(verbatim: L10n.percent(value))
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }
}
