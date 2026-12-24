// USBSettingsTab.swift — USB 插拔音效. Fixed layout (as every mode tab):
//   1. the USB 插拔音效 switch and one line (off: nothing else);
//   2. 聲音: 插拔時播 (拍打音效包的聲音 / 內建 USB 提示音 / 指定音效包…, over followSlapPack, packID and
//      useVoiceClips), one caption that says what will really play, 插入時出聲 / 拔除時出聲, volume and previews;
//   3. 依裝置自訂音效: the per-device rules (list, editor, enable, reorder, delete) and 學習下一個裝置;
//   4. 進階, collapsed: unlisted devices, the voice-clip stand-in, the recent devices (one-click rules), the full
//      matching order and the always-on protections. (Plug-jolt suppression lives in 拍打 › 進階.)
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

/// A rule open in the editor and where it came from (decides add vs update and the learn-mode cleanup).
struct USBRuleEditing: Identifiable, Equatable {
    enum Origin: Equatable { case new, edit, recent, learned }
    var rule: USBDeviceRule
    var origin: Origin
    var id: UUID { rule.id }
}

struct USBSettingsTab: View {
    @Bindable var model: SlapperModel

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let editing = State<USBRuleEditing?>(initialValue: nil)
    private let pendingRemoval = State<USBDeviceRule?>(initialValue: nil)
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            mainSection
            if model.settings.usb.enabled {
                soundSection
                rulesSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
        .sheet(item: sheetItem) { item in
            USBRuleEditor(editing: item, packs: model.packs, settings: model.settings,
                          recent: model.recentUSBDevices, muted: model.muted,
                          onPreview: { ref, slot in model.preview(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID) },
                          onSave: { rule in save(rule, origin: item.origin) },
                          onCancel: { cancel(item.origin) })
        }
        .confirmationDialog(removalTitle, isPresented: isPresented(pendingRemoval), presenting: pendingRemoval.wrappedValue) { rule in
            Button("刪除規則", role: .destructive) { model.removeRule(id: rule.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("刪除後，這個裝置改用「插拔時播」選的聲音；關掉「未列出的裝置也出聲」時就不出聲。")
        }
    }

    // MARK: Texts

    static let mainCaption = "插入或拔除 USB 裝置時出聲。只能充電的線、Slapper 打開前就插著的裝置不會響。"
    static let rulesFooter = "符合規則的裝置用規則裡的聲音；條件越精確越優先。"
    static let matchingOrder = "比對順序：序號 > 廠商＋產品 ID > 廠商 ID > 產品名稱或類別 > 「插拔時播」選的聲音；條件一樣明確時用排在前面的規則。一次插入好幾個裝置（例如擴充塢）時，只響最符合的那一條。"
    static let protections = "一律開著的保護：擴充塢一次接上好幾個裝置只響一聲。插線的震動會不會被當成拍打，在「拍打 › 進階」調整。"

    // MARK: 1. Main switch

    private var mainSection: some View {
        Section {
            Toggle("USB 插拔音效", isOn: model.binding(\.usb.enabled))
            SettingsCaption(Self.mainCaption)
        }
    }

    private var attachSlot: SoundSlot { .usb(.attached, settings: model.settings) }
    private var detachSlot: SoundSlot { .usb(.detached, settings: model.settings) }

    // MARK: 2. 聲音

    private var soundSection: some View {
        let s = model.settings.usb
        let source = USBUILogic.source(model.settings)
        return Section("聲音") {
            Picker("插拔時播", selection: sourceBinding) {
                ForEach(USBUILogic.Source.allCases, id: \.self) { option in
                    Text(verbatim: USBUILogic.label(option, settings: model.settings, packs: model.packs)).tag(option)
                }
            }
            if source == .chosenPack {
                ModePackPicker(title: "音效包", packID: model.binding(\.usb.packID),
                               candidates: USBUILogic.chosenPackCandidates(model.packs, slot: attachSlot,
                                                                           hidden: model.settings.packs.hiddenPackIDs,
                                                                           current: s.packID))
            }
            SettingsCaption(USBUILogic.playsCaption(model.settings, packs: model.packs,
                                                    groups: PackManifestIndex.shared.lookup(model.packs)))
            Toggle("插入時出聲", isOn: model.binding(\.usb.playOnAttach))
            Toggle("拔除時出聲", isOn: model.binding(\.usb.playOnDetach))
            if !s.playOnAttach && !s.playOnDetach {
                Label("插入和拔除都不出聲。要聽到聲音，請至少打開一個。", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            VolumeRow(title: "音量", value: model.binding(\.usb.volume))
            LabeledContent("試聽") {
                HStack(spacing: 8) {
                    Button { preview(.packDefault, attachSlot) } label: { Label("插入", systemImage: "play.circle") }
                        .disabled(!s.playOnAttach)
                    Button { preview(.packDefault, detachSlot) } label: { Label("拔除", systemImage: "play.circle") }
                        .disabled(!s.playOnDetach)
                }
                .controlSize(.small)
            }
        }
    }

    private var sourceBinding: Binding<USBUILogic.Source> {
        Binding(get: { USBUILogic.source(model.settings) },
                set: { option in
                    let candidates = USBUILogic.chosenPackCandidates(model.packs, slot: attachSlot,
                                                                     hidden: model.settings.packs.hiddenPackIDs,
                                                                     current: model.settings.usb.packID).map(\.id)
                    model.update { USBUILogic.apply(option, to: &$0, chosenCandidates: candidates) }
                })
    }

    // MARK: 3. 依裝置自訂音效

    private var rulesSection: some View {
        let rules = model.settings.usb.rules
        return Section {
            if rules.isEmpty {
                Text("還沒有規則。按「學習下一個裝置」再插入裝置，或從「進階 › 最近插入的裝置」建立。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                USBRuleRow(rule: rule, packs: model.packs,
                           canMoveUp: RuleListLogic.canMove(rule.id, by: -1, in: rules),
                           canMoveDown: RuleListLogic.canMove(rule.id, by: 1, in: rules),
                           onToggle: { on in
                               var r = rule
                               r.enabled = on
                               model.updateRule(r)
                           },
                           onEdit: { editing.wrappedValue = USBRuleEditing(rule: rule, origin: .edit) },
                           onMove: { offset in model.update { RuleListLogic.move(rule.id, by: offset, in: &$0.usb.rules) } },
                           onRemove: { pendingRemoval.wrappedValue = rule })
            }
            HStack {
                Button("新增規則…") { editing.wrappedValue = USBRuleEditing(rule: USBDeviceRule(), origin: .new) }
                Spacer()
                learnControl
            }
        } header: {
            Text("依裝置自訂音效")
        } footer: {
            SettingsCaption(Self.rulesFooter)
        }
    }

    @ViewBuilder
    private var learnControl: some View {
        if model.learnNextUSBDevice {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("請插入要設定的 USB 裝置…")
                    .font(.callout)
                Button("取消") { model.learnNextUSBDevice = false }
                    .controlSize(.small)
            }
        } else {
            Button("學習下一個裝置") { model.learnNextUSBDevice = true }
                .disabled(!model.settings.usb.enabled)
                .help("按下後插入一個裝置，Slapper 會幫它建立一條預先填好的規則")
        }
    }

    // MARK: 4. 進階

    /// The collapsed 進階 row; expanded, its rows follow in the same section (laid out like every other row).
    private var advancedSection: some View {
        let s = model.settings.usb
        let rows = USBDeviceLogic.recentRows(model.recentUSBDevices)
        return Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                Toggle("未列出的裝置也出聲", isOn: model.binding(\.usb.playForUnlistedDevices))
                SettingsCaption(s.playForUnlistedDevices
                                ? "沒有符合規則的裝置，播放「插拔時播」選的聲音。"
                                : "只有符合規則的裝置會出聲。")
                Toggle("音效包沒有插拔聲時，用它的拍打聲代替", isOn: model.binding(\.usb.useVoiceClips))
                if !s.useVoiceClips {
                    SettingsCaption("改用內建 USB 提示音。")
                }
                LabeledContent("最近插入的裝置") {
                    if rows.isEmpty {
                        Text("這次啟動之後還沒有插拔過 USB 裝置。")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(rows) { r in
                    let rule = USBDeviceLogic.matchedRule(r, rules: model.settings.usb.rules)
                    RecentUSBDeviceRow(recent: r, rule: rule, onCreate: {
                        editing.wrappedValue = USBRuleEditing(rule: model.ruleDraft(for: r), origin: .recent)
                    }, onEdit: {
                        if let rule { editing.wrappedValue = USBRuleEditing(rule: rule, origin: .edit) }
                    })
                }
                SettingsCaption("只列出這次啟動之後插拔過的裝置，不會存到磁碟。按「建立規則」會用裝置的廠商＋產品 ID 和序號（或產品名稱）預先填好條件。")
                SettingsCaption(Self.matchingOrder)
                SettingsCaption(Self.protections)
            }
        }
    }

    // MARK: Actions

    private func preview(_ ref: SoundRef, _ slot: SoundSlot) {
        model.preview(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID)
    }

    /// One sheet for both: a rule the user opened, else a learn-mode draft from the coordinator.
    private var sheetItem: Binding<USBRuleEditing?> {
        Binding(get: { editing.wrappedValue ?? model.learnedRuleDraft.map { USBRuleEditing(rule: $0, origin: .learned) } },
                set: { item in
                    guard item == nil else { return }
                    if editing.wrappedValue != nil { editing.wrappedValue = nil } else { model.learnedRuleDraft = nil }
                })
    }

    private func save(_ rule: USBDeviceRule, origin: USBRuleEditing.Origin) {
        switch origin {
        case .edit:
            model.updateRule(rule)
        case .new, .recent:
            model.addRule(rule)
        case .learned:
            model.addRule(rule)
            model.learnedRuleDraft = nil
            model.learnNextUSBDevice = false
        }
        if origin != .learned { editing.wrappedValue = nil }
    }

    private func cancel(_ origin: USBRuleEditing.Origin) {
        if origin == .learned {
            model.learnedRuleDraft = nil
        } else {
            editing.wrappedValue = nil
        }
    }

    private var removalTitle: String {
        pendingRemoval.wrappedValue.map { "刪除規則「\(USBRuleLogic.displayName($0))」？" } ?? "刪除規則？"
    }

    private func isPresented<T>(_ state: State<T?>) -> Binding<Bool> {
        Binding(get: { state.wrappedValue != nil },
                set: { if !$0 { state.wrappedValue = nil } })
    }
}

/// One rule of the list: switch, name, conditions, sounds; edit button and a menu (move, delete).
struct USBRuleRow: View {
    let rule: USBDeviceRule
    let packs: [PackSummary]
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onToggle: @MainActor (Bool) -> Void
    let onEdit: () -> Void
    let onMove: (Int) -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle(USBRuleLogic.displayName(rule), isOn: Binding(get: { rule.enabled }, set: onToggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: USBRuleLogic.displayName(rule))
                    .fontWeight(.medium)
                    .foregroundStyle(rule.enabled ? .primary : .secondary)
                Text(verbatim: USBRuleLogic.matchSummary(rule.match))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "插入：\(SoundRefLogic.shortLabel(rule.attach, packs: packs)) · 拔除：\(SoundRefLogic.shortLabel(rule.detach, packs: packs)) · 音量 \(L10n.percent(rule.volume))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("編輯", action: onEdit)
                .controlSize(.small)
                .help("編輯規則")
                .accessibilityLabel("編輯 \(USBRuleLogic.displayName(rule))")
            Menu {
                Button("編輯…", action: onEdit)
                Button("上移") { onMove(-1) }.disabled(!canMoveUp)
                Button("下移") { onMove(1) }.disabled(!canMoveDown)
                Divider()
                Button("刪除…", role: .destructive, action: onRemove)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多動作")
        }
    }
}

/// One device of the "最近插入的裝置" list with its last event and the rule that played (or a create button).
struct RecentUSBDeviceRow: View {
    let recent: RecentUSBDevice
    let rule: USBDeviceRule?
    let onCreate: () -> Void
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: Symbols.resolved(Self.symbol(recent.device.category), fallback: "questionmark.circle"))
                .foregroundStyle(.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: USBDeviceLogic.title(recent.device))
                Text(verbatim: USBDeviceLogic.detail(recent.device))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "\(L10n.usbEdge(recent.edge)) \(L10n.shortTime(recent.date)) · "
                     + (rule.map { "規則「\(USBRuleLogic.displayName($0))」" } ?? "沒有規則"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            if rule != nil {
                Button("編輯規則", action: onEdit).controlSize(.small)
            } else {
                Button("建立規則", action: onCreate).controlSize(.small)
            }
        }
    }

    static func symbol(_ c: USBDeviceCategory?) -> String {
        switch c {
        case .storage: "externaldrive.fill"
        case .keyboard: "keyboard"
        case .mouse: "computermouse"
        case .gamepad: "gamecontroller"
        case .audio: "headphones"
        case .camera: "web.camera"
        case .iPhone: "iphone"
        case .android: "smartphone"
        case .hub: "point.3.connected.trianglepath.dotted"
        case .dock: "dock.rectangle"
        case .printer: "printer"
        case .network: "network"
        case .serial: "cable.connector"
        case .other, nil: "cable.connector"
        }
    }
}

/// USB tab decisions that the views and tests share.
enum USBUILogic {
    /// 「插拔時播」: one picker over usb.followSlapPack, usb.packID and usb.useVoiceClips.
    enum Source: String, CaseIterable, Hashable {
        /// followSlapPack (SlapMac: "same voice packs, no slapping required"); choosing it also turns
        /// useVoiceClips on, so a slap pack without usb.* sounds plays its slap clips.
        case slapPack
        /// followSlapPack off, packID "usb": the built-in USB chime.
        case builtIn
        /// followSlapPack off, any other pack (picked below the picker).
        case chosenPack
    }

    static let builtInPackID = USBModeSettings().packID

    /// The option a stored document shows. followSlapPack with useVoiceClips off (an older document) still reads as
    /// 拍打音效包的聲音; the caption then tells what really plays.
    static func source(_ s: SlapperSettings) -> Source {
        if s.usb.followSlapPack { return .slapPack }
        return s.usb.packID == builtInPackID ? .builtIn : .chosenPack
    }

    /// Writes an option. 指定音效包 keeps a chosen pack, else starts at the slap pack (or the first candidate); with no
    /// other pack at all it falls back to the built-in chime (the picker would otherwise jump back by itself).
    static func apply(_ source: Source, to s: inout SlapperSettings, chosenCandidates: [String]) {
        switch source {
        case .slapPack:
            s.usb.followSlapPack = true
            s.usb.useVoiceClips = true
        case .builtIn:
            s.usb.followSlapPack = false
            s.usb.packID = builtInPackID
        case .chosenPack:
            s.usb.followSlapPack = false
            guard s.usb.packID == builtInPackID else { return }
            let others = chosenCandidates.filter { $0 != builtInPackID }
            s.usb.packID = others.contains(s.slap.packID) ? s.slap.packID : (others.first ?? builtInPackID)
        }
    }

    /// The pack picker under 指定音效包…: every usable pack except the built-in chime (that is its own option).
    static func chosenPackCandidates(_ packs: [PackSummary], slot: SoundSlot, hidden: [String], current: String) -> [PackSummary] {
        SoundRefLogic.candidatePacks(packs, slot: slot, hidden: hidden, including: current).filter { $0.id != builtInPackID }
    }

    /// Option rows: 「拍打音效包的聲音（哭哭哀怨）」 names the followed pack (this is the only place it is named).
    static func label(_ source: Source, settings: SlapperSettings, packs: [PackSummary]) -> String {
        switch source {
        case .slapPack:
            let name = packs.first(where: { $0.id == settings.slap.packID })?.name ?? settings.slap.packID
            return "拍打音效包的聲音（\(name)）"
        case .builtIn: return "內建 USB 提示音"
        case .chosenPack: return "指定音效包…"
        }
    }

    /// The one caption about the sound source: what attach and detach will really play (SoundRefLogic.describe,
    /// the resolver's order on pack summaries), 不出聲 for a direction that is switched off.
    static func playsCaption(_ s: SlapperSettings, packs: [PackSummary], groups: PackGroupsLookup = { _ in nil }) -> String {
        func line(_ edge: USBEdge, on: Bool) -> String {
            let slot = SoundSlot.usb(edge, settings: s)
            let resolution = on ? SoundRefLogic.resolve(.packDefault, slot: slot, packs: packs, groups: groups) : .silent(.chosen)
            return (edge == .attached ? "插入時：" : "拔除時：") + SoundRefLogic.describe(resolution, slot: slot, packs: packs, groups: groups)
        }
        return line(.attached, on: s.usb.playOnAttach) + "\n" + line(.detached, on: s.usb.playOnDetach)
    }
}
