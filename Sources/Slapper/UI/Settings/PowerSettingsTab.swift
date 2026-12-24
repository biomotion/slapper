// PowerSettingsTab.swift — 充電器: the 充電器音效 switch and the current power state; while on, the connect /
// disconnect sounds (two SoundRefPickers, volume), charger rules (first enabled match wins: list order matters, so
// rows can move) and 進階 (collapsed): what never makes a sound.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

/// A charger rule open in the editor.
struct ChargerRuleEditing: Identifiable, Equatable {
    var rule: ChargerRule
    var isNew: Bool
    var id: UUID { rule.id }
}

struct PowerSettingsTab: View {
    @Bindable var model: SlapperModel

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let editing = State<ChargerRuleEditing?>(initialValue: nil)
    private let pendingRemoval = State<ChargerRule?>(initialValue: nil)
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            mainSection
            if model.settings.power.enabled {
                soundSection
                rulesSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
        .sheet(item: editing.projectedValue) { item in
            ChargerRuleEditor(editing: item, packs: model.packs, settings: model.settings,
                              adapter: currentAdapter, muted: model.muted,
                              onPreview: { ref, slot in model.preview(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID) },
                              onSave: { rule in
                                  model.update { RuleListLogic.upsert(rule, in: &$0.power.chargerRules) }
                                  editing.wrappedValue = nil
                              },
                              onCancel: { editing.wrappedValue = nil })
        }
        .confirmationDialog(removalTitle, isPresented: isPresented(pendingRemoval), presenting: pendingRemoval.wrappedValue) { rule in
            Button("刪除規則", role: .destructive) {
                model.update { s in s.power.chargerRules.removeAll { $0.id == rule.id } }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("刪除後，這個充電器會改用上面「聲音」的設定。")
        }
    }

    /// The adapter plugged in now (nil on battery or when the power monitor is not running).
    private var currentAdapter: PowerAdapterInfo? {
        guard let p = model.live.power, p.onExternalPower else { return nil }
        return p.adapter
    }

    // MARK: Sections

    private var mainSection: some View {
        Section {
            Toggle("充電器音效", isOn: model.binding(\.power.enabled))
            SettingsCaption("接上或拔掉充電器時出聲。")
            if model.settings.power.enabled {
                LabeledContent("目前狀態") {
                    Text(verbatim: L10n.powerStatusTitle(model.live.power))
                        .multilineTextAlignment(.trailing)
                }
                if let detail = L10n.powerStatusDetail(model.live.power) {
                    SettingsCaption(detail)
                }
            }
        }
    }

    private var soundSection: some View {
        Section("聲音") {
            SoundRefPicker(title: "接上時", ref: model.binding(\.power.connectSound), slot: .power(.connected),
                           packs: model.packs, hiddenPackIDs: model.settings.packs.hiddenPackIDs,
                           defaultHint: Self.defaultHint, muted: model.muted,
                           onPreview: { preview($0, .power(.connected)) })
            SoundRefPicker(title: "拔掉時", ref: model.binding(\.power.disconnectSound), slot: .power(.disconnected),
                           packs: model.packs, hiddenPackIDs: model.settings.packs.hiddenPackIDs,
                           defaultHint: Self.defaultHint, muted: model.muted,
                           onPreview: { preview($0, .power(.disconnected)) })
            VolumeRow(title: "音量", value: model.binding(\.power.volume))
        }
    }

    private var rulesSection: some View {
        let rules = model.settings.power.chargerRules
        return Section {
            if rules.isEmpty {
                Text("還沒有規則。不同的充電器（例如 MagSafe 和 USB-C）可以各用不同的音效。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                ChargerRuleRow(rule: rule, packs: model.packs,
                               matchesCurrent: currentAdapter.map { ChargerRuleEngine.matches(rule.match, $0) } ?? false,
                               canMoveUp: RuleListLogic.canMove(rule.id, by: -1, in: rules),
                               canMoveDown: RuleListLogic.canMove(rule.id, by: 1, in: rules),
                               onToggle: { on in
                                   model.update { s in
                                       if let i = s.power.chargerRules.firstIndex(where: { $0.id == rule.id }) {
                                           s.power.chargerRules[i].enabled = on
                                       }
                                   }
                               },
                               onEdit: { editing.wrappedValue = ChargerRuleEditing(rule: rule, isNew: false) },
                               onMove: { offset in model.update { RuleListLogic.move(rule.id, by: offset, in: &$0.power.chargerRules) } },
                               onRemove: { pendingRemoval.wrappedValue = rule })
            }
            HStack {
                Button("新增規則…") { editing.wrappedValue = ChargerRuleEditing(rule: ChargerRule(), isNew: true) }
                Spacer()
                Button("用目前的充電器建立…") {
                    if let a = currentAdapter { editing.wrappedValue = ChargerRuleEditing(rule: ChargerLogic.draft(for: a), isNew: true) }
                }
                .disabled(currentAdapter == nil)
                .help(currentAdapter == nil ? "接上充電器之後才能用" : "用現在接著的充電器（\(L10n.adapter(currentAdapter))）預先填好條件")
            }
        } header: {
            Text("依充電器自訂音效")
        } footer: {
            SettingsCaption("由上往下比對，用第一條符合的規則；都不符合時用上面的聲音。")
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                SettingsCaption("電量變化不會出聲；0.3 秒內插上又拔掉（接觸不良）不算。透過擴充塢充電時，1.5 秒內只響比較重要的一聲。")
                SettingsCaption("規則的瓦數和充電器代碼，可以用「用目前的充電器建立…」自動填好。")
            }
        }
    }

    static let defaultHint = "預設是內建的充電器提示音"

    private func preview(_ ref: SoundRef, _ slot: SoundSlot) {
        model.preview(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID)
    }

    private var removalTitle: String {
        pendingRemoval.wrappedValue.map { "刪除規則「\(ChargerLogic.displayName($0))」？" } ?? "刪除規則？"
    }

    private func isPresented<T>(_ state: State<T?>) -> Binding<Bool> {
        Binding(get: { state.wrappedValue != nil },
                set: { if !$0 { state.wrappedValue = nil } })
    }
}

/// One charger rule: switch, name, conditions, sounds, "目前的充電器" tag; edit and a menu (move, delete).
struct ChargerRuleRow: View {
    let rule: ChargerRule
    let packs: [PackSummary]
    let matchesCurrent: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onToggle: @MainActor (Bool) -> Void
    let onEdit: () -> Void
    let onMove: (Int) -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Toggle(ChargerLogic.displayName(rule), isOn: Binding(get: { rule.enabled }, set: onToggle))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(verbatim: ChargerLogic.displayName(rule))
                        .fontWeight(.medium)
                        .foregroundStyle(rule.enabled ? .primary : .secondary)
                    if matchesCurrent { TagLabel(text: "目前的充電器", tint: .green) }
                }
                Text(verbatim: ChargerLogic.matchSummary(rule.match))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(verbatim: "接上：\(Self.label(rule.connect, packs)) · 拔掉：\(Self.label(rule.disconnect, packs)) · 音量 \(L10n.percent(rule.volume))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("編輯", action: onEdit)
                .controlSize(.small)
                .help("編輯規則")
                .accessibilityLabel("編輯 \(ChargerLogic.displayName(rule))")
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

    /// A charger rule's 預設 is the mode's own sound.
    static func label(_ ref: SoundRef, _ packs: [PackSummary]) -> String {
        ref == .packDefault ? "同上方設定" : SoundRefLogic.shortLabel(ref, packs: packs)
    }
}

/// The charger rule sheet: name, wattage range, name, family code; connect / disconnect sounds; volume.
struct ChargerRuleEditor: View {
    let editing: ChargerRuleEditing
    let packs: [PackSummary]
    let settings: SlapperSettings
    /// The adapter plugged in now, for the "符合目前的充電器" note.
    let adapter: PowerAdapterInfo?
    var muted = false
    let onPreview: (SoundRef, SoundSlot) -> Void
    let onSave: (ChargerRule) -> Void
    let onCancel: () -> Void

    // CLT: no @State macro; the form is a State value stored in a `let`, seeded once per presented rule.
    private let form: State<ChargerRuleForm>

    init(editing: ChargerRuleEditing, packs: [PackSummary], settings: SlapperSettings, adapter: PowerAdapterInfo?,
         muted: Bool = false, onPreview: @escaping (SoundRef, SoundSlot) -> Void,
         onSave: @escaping (ChargerRule) -> Void, onCancel: @escaping () -> Void) {
        self.editing = editing
        self.packs = packs
        self.settings = settings
        self.adapter = adapter
        self.muted = muted
        self.onPreview = onPreview
        self.onSave = onSave
        self.onCancel = onCancel
        form = State(initialValue: ChargerRuleForm(rule: editing.rule))
    }

    private var f: Binding<ChargerRuleForm> { form.projectedValue }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名稱", text: f.name, prompt: Text(verbatim: ChargerLogic.derivedName(form.wrappedValue.match)))
                    Toggle("啟用這條規則", isOn: f.enabled)
                } header: {
                    Text(verbatim: editing.isNew ? "新增充電器規則" : "編輯充電器規則")
                        .font(.headline)
                        .textCase(nil)
                }
                Section {
                    TextField("最低瓦數", text: f.minWatts, prompt: Text("不限，例如 60"))
                    TextField("最高瓦數", text: f.maxWatts, prompt: Text("不限，例如 100"))
                    TextField("名稱包含", text: f.nameContains, prompt: Text("不限，例如 MagSafe"))
                    TextField("充電器代碼", text: f.familyCode, prompt: Text("不限，例如 0xE000400A"))
                } header: {
                    Text("比對條件")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(notes, id: \.self) { SettingsCaption($0) }
                    }
                }
                Section("聲音") {
                    SoundRefPicker(title: "接上時", ref: f.connect, slot: .power(.connected), packs: packs,
                                   hiddenPackIDs: settings.packs.hiddenPackIDs,
                                   defaultHint: "預設是「充電器」分頁上方的「接上時」", defaultRef: settings.power.connectSound,
                                   muted: muted, onPreview: { onPreview($0, .power(.connected)) })
                    SoundRefPicker(title: "拔掉時", ref: f.disconnect, slot: .power(.disconnected), packs: packs,
                                   hiddenPackIDs: settings.packs.hiddenPackIDs,
                                   defaultHint: "預設是「充電器」分頁上方的「拔掉時」", defaultRef: settings.power.disconnectSound,
                                   muted: muted, onPreview: { onPreview($0, .power(.disconnected)) })
                    VolumeRow(title: "音量", value: f.volume)
                    SettingsCaption("在主音量和充電器音量之上，再調整這個充電器的大小聲。")
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let first = form.wrappedValue.problems.first {
                    Label(ChargerRuleForm.message(first), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(editing.isNew ? "建立規則" : "儲存") {
                    if let rule = form.wrappedValue.rule() { onSave(rule) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!form.wrappedValue.isValid)
            }
            .padding(12)
        }
        .frame(width: 540, height: 600)
    }

    private var notes: [String] {
        var notes = ["每個填了的條件都要符合；留空就是不限。"]
        if let adapter {
            let ok = form.wrappedValue.isValid && ChargerRuleEngine.matches(form.wrappedValue.match, adapter)
            notes.append("目前接著的充電器（\(L10n.adapter(adapter))\(adapter.familyCode.map { "，代碼 \(L10n.familyCode($0))" } ?? "")）"
                         + (ok ? "符合這條規則。" : "不符合這條規則。"))
        } else {
            notes.append("接上充電器時，這裡會顯示它的瓦數與代碼，方便填寫。")
        }
        return notes
    }
}
