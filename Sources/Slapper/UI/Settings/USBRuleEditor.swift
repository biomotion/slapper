// USBRuleEditor.swift — the per-device rule sheet: name, conditions (serial, vendor / product ID, name, category)
// with validation, how specific the rule is, duplicates and which recent devices it matches; attach / detach
// sounds (SoundRefPicker), volume, enabled; a note when 插入時出聲 / 拔除時出聲 is off (they apply to rules too).
// Saving is the caller's job (addRule / updateRule).
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct USBRuleEditor: View {
    let editing: USBRuleEditing
    let packs: [PackSummary]
    let settings: SlapperSettings
    let recent: [RecentUSBDevice]
    var muted = false
    let onPreview: (SoundRef, SoundSlot) -> Void
    let onSave: (USBDeviceRule) -> Void
    let onCancel: () -> Void

    // CLT: no @State macro; the form is a State value stored in a `let`, seeded once per presented rule.
    private let form: State<USBRuleForm>

    init(editing: USBRuleEditing, packs: [PackSummary], settings: SlapperSettings, recent: [RecentUSBDevice],
         muted: Bool = false, onPreview: @escaping (SoundRef, SoundSlot) -> Void,
         onSave: @escaping (USBDeviceRule) -> Void, onCancel: @escaping () -> Void) {
        self.editing = editing
        self.packs = packs
        self.settings = settings
        self.recent = recent
        self.muted = muted
        self.onPreview = onPreview
        self.onSave = onSave
        self.onCancel = onCancel
        form = State(initialValue: USBRuleForm(rule: editing.rule))
    }

    private var f: Binding<USBRuleForm> { form.projectedValue }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("名稱", text: f.name, prompt: Text(verbatim: USBRuleLogic.derivedName(form.wrappedValue.match)))
                    Toggle("啟用這條規則", isOn: f.enabled)
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: Self.title(editing.origin)).font(.headline)
                        if let note = Self.note(editing.origin) {
                            Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .textCase(nil)
                }
                conditionsSection
                Section("音效") {
                    SoundRefPicker(title: "插入時", ref: f.attach, slot: attachSlot, packs: packs,
                                   hiddenPackIDs: settings.packs.hiddenPackIDs,
                                   defaultHint: "預設是 USB 插拔音效的設定", muted: muted,
                                   onPreview: { onPreview($0, attachSlot) })
                    SoundRefPicker(title: "拔除時", ref: f.detach, slot: detachSlot, packs: packs,
                                   hiddenPackIDs: settings.packs.hiddenPackIDs,
                                   defaultHint: "預設是 USB 插拔音效的設定", muted: muted,
                                   onPreview: { onPreview($0, detachSlot) })
                    VolumeRow(title: "音量", value: f.volume)
                    SettingsCaption("在主音量與 USB 音量之上，再調整這個裝置的大小聲。")
                    if let note = Self.directionNote(settings.usb) {
                        SettingsCaption(note)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let first = form.wrappedValue.problems.first {
                    Label(USBRuleForm.message(first), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(editing.origin == .edit ? "儲存" : "建立規則") {
                    if let rule = form.wrappedValue.rule() { onSave(rule) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!form.wrappedValue.isValid)
            }
            .padding(12)
        }
        .frame(width: 540, height: 640)
    }

    private var attachSlot: SoundSlot { .usb(.attached, settings: settings) }
    private var detachSlot: SoundSlot { .usb(.detached, settings: settings) }

    private var conditionsSection: some View {
        Section {
            TextField("序號", text: f.serial, prompt: Text("不限"))
            TextField("廠商 ID", text: f.vendorID, prompt: Text("不限，例如 0781"))
            TextField("產品 ID", text: f.productID, prompt: Text("不限，例如 5581"))
            TextField("產品名稱包含", text: f.productName, prompt: Text("不限"))
            Picker("類別", selection: f.category) {
                Text("不限").tag(USBDeviceCategory?.none)
                ForEach(USBDeviceCategory.allCases, id: \.self) { c in
                    Text(L10n.usbCategory(c)).tag(Optional(c))
                }
            }
        } header: {
            Text("比對條件")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(conditionNotes, id: \.self) { note in SettingsCaption(note) }
            }
        }
    }

    /// Specificity, junk serial, duplicates, and the recent devices the conditions select.
    private var conditionNotes: [String] {
        let current = form.wrappedValue
        let match = current.match
        var notes = ["ID 用十六進位（例如 0781）。每個填了的條件都要符合；留空就是不限。"]
        guard current.isValid else { return notes }
        notes.append("明確程度：" + L10n.ruleStrength(USBRuleLogic.strength(match)))
        if let serial = match.serial, !USBIdentity.isPlausibleSerial(serial) {
            notes.append("這個序號看起來不是真正的序號（例如全是 0），比對不到任何裝置；建議改用廠商＋產品 ID。")
        }
        if let dup = USBRuleLogic.duplicate(of: match, in: settings.usb.rules, excluding: current.id) {
            notes.append("已經有規則「\(USBRuleLogic.displayName(dup))」用了一樣的條件。")
        }
        if !recent.isEmpty {
            let devices = USBRuleLogic.matchingDevices(match, in: recent)
            notes.append(devices.isEmpty
                         ? "最近插拔過的裝置都不符合這些條件。"
                         : "符合最近的裝置：" + devices.prefix(4).map(USBDeviceLogic.title).joined(separator: "、"))
        }
        return notes
    }

    /// 「插入時出聲」／「拔除時出聲」 apply to rules too: say so when one is off (nil when both are on).
    static func directionNote(_ usb: USBModeSettings) -> String? {
        switch (usb.playOnAttach, usb.playOnDetach) {
        case (true, true): nil
        case (false, true): "「插入時出聲」已關閉，所以插入時不會出聲。"
        case (true, false): "「拔除時出聲」已關閉，所以拔除時不會出聲。"
        case (false, false): "「插入時出聲」和「拔除時出聲」都已關閉，所以這條規則不會出聲。"
        }
    }

    static func title(_ origin: USBRuleEditing.Origin) -> String {
        switch origin {
        case .new: "新增 USB 裝置規則"
        case .edit: "編輯 USB 裝置規則"
        case .recent: "為這個裝置建立規則"
        case .learned: "學到新裝置了"
        }
    }

    static func note(_ origin: USBRuleEditing.Origin) -> String? {
        switch origin {
        case .new: "填入要比對的條件，再選插入與拔除時的音效。"
        case .edit: nil
        case .recent, .learned: "條件已經用這個裝置的廠商＋產品 ID 和序號（沒有可靠序號時改用產品名稱）填好，選好音效後建立。"
        }
    }
}
