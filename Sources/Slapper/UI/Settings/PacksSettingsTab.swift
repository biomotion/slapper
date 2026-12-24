// PacksSettingsTab.swift — 音效包: slap-pack list (select, preview, hide, reveal, remove imported), the selected
// pack's 播放方式 and volume, content-warning confirmation, 連擊 announcer / screen flash (only while the pack really
// plays 連擊; the flash asks the photosensitivity question first), custom-sound import (button + drop zone);
// 進階 (collapsed): rescan, the global play-mode override, the other packs (USB, lid, alarm …) and folders that
// failed to load. The 播放方式 picker offers only the modes the pack can play (PlayMode.resolved), plus a stored
// override that falls back, with a note saying what plays instead.
import AppKit
import SlapCore
import SwiftUI
import UniformTypeIdentifiers

struct PacksSettingsTab: View {
    @Bindable var model: SlapperModel

    enum PendingAction: Equatable {
        case select(String)
        case preview(String)

        var packID: String {
            switch self {
            case .select(let id), .preview(let id): id
            }
        }
    }

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let pendingWarning = State<PendingAction?>(initialValue: nil)
    private let pendingRemoval = State<PackSummary?>(initialValue: nil)
    private let confirmingFlash = State(initialValue: false)
    private let dropTargeted = State(initialValue: false)
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            slapPackList
            selectedPackSection
            if selectedPackIsCombo {
                comboSection
            }
            importSection
            advancedSection
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
        .alert("內容提醒", isPresented: isPresented(pendingWarning), presenting: pendingWarning.wrappedValue) { action in
            Button(action.isSelect ? "我了解，選用" : "我了解，試聽") { confirmWarning(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(warningText(for: action.packID))
        }
        .alert("光敏性警告", isPresented: confirmingFlash.projectedValue) {
            Button("我了解，開啟螢幕閃光") { model.update { $0.slap.comboFlash = true } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(Self.flashWarning)
        }
        .confirmationDialog(removalTitle, isPresented: isPresented(pendingRemoval), presenting: pendingRemoval.wrappedValue) { pack in
            Button("移到垃圾桶", role: .destructive) { model.removePack(id: pack.id) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("匯入的音效包會移到垃圾桶，需要時可以從垃圾桶放回。")
        }
    }

    // MARK: Slap packs

    private var slapPacks: [PackSummary] { PackListLogic.slapPacks(model.packs, settings: model.settings) }

    private var slapPackList: some View {
        Section {
            if slapPacks.isEmpty {
                Text("沒有可用的拍打音效包。")
                    .foregroundStyle(.secondary)
            }
            ForEach(slapPacks) { pack in
                PackRow(pack: pack,
                        selected: pack.id == model.settings.slap.packID,
                        hidden: model.settings.packs.hiddenPackIDs.contains(pack.id),
                        effectiveMode: PackListLogic.effectivePlayMode(for: pack, settings: model.settings),
                        showModeTag: Self.showsModeTag(pack, settings: model.settings),
                        needsWarning: PackListLogic.needsWarning(pack, settings: model.settings),
                        onSelect: { request(.select(pack.id)) },
                        onPreview: { request(.preview(pack.id)) },
                        onReveal: { model.revealPack(id: pack.id) },
                        onToggleHidden: { hide in model.update { PackListLogic.setHidden(hide, packID: pack.id, in: &$0) } },
                        onRemove: PackListLogic.canRemove(pack) ? { pendingRemoval.wrappedValue = pack } : nil)
            }
            let hidden = PackListLogic.hiddenSlapPacks(model.packs, settings: model.settings)
            if !hidden.isEmpty {
                HStack {
                    Text(verbatim: "已隱藏 \(hidden.count) 個音效包")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全部顯示") {
                        model.update { s in hidden.forEach { PackListLogic.setHidden(false, packID: $0.id, in: &s) } }
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("拍打用的音效包")
        } footer: {
            SettingsCaption("點一下選用，▶ 試聽。")
        }
    }

    // MARK: Selected pack overrides

    @ViewBuilder
    private var selectedPackSection: some View {
        let id = model.settings.slap.packID
        if let pack = model.packs.first(where: { $0.id == id }) {
            Section("「\(PackNames.display(pack))」的設定") {
                Picker("播放方式", selection: playModeBinding(packID: pack.id)) {
                    Text(verbatim: "音效包預設（\(L10n.playMode(pack.playMode.resolved(forKeys: pack.keys)))）").tag(PlayMode?.none)
                    ForEach(playModeChoices(pack), id: \.self) { m in
                        Text(L10n.playMode(m)).tag(Optional(m))
                    }
                }
                SettingsCaption(L10n.playModeDescription(PackListLogic.effectivePlayMode(for: pack, settings: model.settings)))
                if let note = PackListLogic.playModeFallbackNote(for: pack, settings: model.settings) {
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let global = model.settings.slap.playModeOverride {
                    Label("所有音效包目前都固定用「\(L10n.playMode(global))」播放，這裡的選擇暫時沒有作用；到「進階」可以清除。",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("音效包音量") {
                    HStack(spacing: 8) {
                        Slider(value: gainBinding(packID: pack.id), in: SliderSpec.packGain)
                            .labelsHidden()
                            .frame(width: 180)
                            .accessibilityLabel("音效包音量")
                        Text(verbatim: L10n.percent(PackListLogic.gain(packID: pack.id, settings: model.settings)))
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                        Button("重設") { model.update { PackListLogic.setGain(nil, packID: pack.id, in: &$0) } }
                            .controlSize(.small)
                            .disabled(model.settings.packs.overrides[pack.id]?.gain == nil)
                    }
                }
                SettingsCaption("100% 是原本的音量，再乘上主音量。")
                if let warning = pack.contentWarning, !warning.isEmpty {
                    Label(warning, systemImage: "exclamationmark.bubble.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if PackListLogic.effectivePlayMode(for: pack, settings: model.settings) != .combo {
                    SettingsCaption("播報員和螢幕閃光只在「連擊」播放方式使用。")
                }
            }
        } else {
            Section {
                Label("找不到選用的音效包「\(id)」，播放時會改用其他可用的音效包。", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Combo

    private var comboSection: some View {
        Section {
            Toggle("播報員", isOn: model.binding(\.slap.comboAnnouncer))
            SettingsCaption("連擊升級時喊出階級，連擊中斷時喊 K.O.。一次只喊一句：上一句還沒喊完時，只接著喊最新的階級。")
            Toggle("螢幕閃光", isOn: flashBinding)
            if model.settings.slap.comboFlash {
                LabeledContent("閃光強度") {
                    HStack(spacing: 8) {
                        Slider(value: flashStrengthBinding, in: SliderSpec.flashStrength)
                            .labelsHidden()
                            .frame(width: 180)
                            .accessibilityLabel("閃光強度")
                        Text(verbatim: L10n.percent(model.settings.slap.comboFlashStrength))
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
            SettingsCaption("每一下讓螢幕閃白，連擊越高越亮。每秒最多 3 次、亮度上限 60%；開著「減少動態效果」時只輕微淡入。")
            if PackListLogic.cooldownBlocksCombo(model.settings) {
                CooldownComboWarning(model: model)
            }
        } header: {
            Text("連擊")
        }
    }

    private var selectedPackIsCombo: Bool {
        guard let pack = model.packs.first(where: { $0.id == model.settings.slap.packID }) else { return false }
        return PackListLogic.effectivePlayMode(for: pack, settings: model.settings) == .combo
    }

    // MARK: Import

    private var importSection: some View {
        Section {
            dropZone
            HStack {
                Button("匯入…") { chooseImport() }
                Spacer()
            }
            if let status = model.importStatus, !status.isEmpty {
                Text(verbatim: status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } header: {
            Text("匯入自訂音效")
        } footer: {
            SettingsCaption(Self.importHelp)
        }
    }

    private var dropZone: some View {
        let targeted = dropTargeted.wrappedValue
        return VStack(spacing: 6) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.title2)
            Text("把資料夾或音檔拖到這裡")
            Text("支援 wav、aiff、caf、m4a、mp3、flac、ogg")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 92)
        .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(targeted ? Color.accentColor.opacity(0.10) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.6)))
        .contentShape(Rectangle())
        .onDrop(of: FileDrop.acceptedTypes, isTargeted: dropTargeted.projectedValue) { providers in
            let model = self.model
            FileDrop.loadURLs(from: providers) { urls in
                guard !urls.isEmpty else { return }
                model.importPacks(urls, suggestedName: PackListLogic.suggestedImportName(for: urls))
            }
            return true
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("匯入區：把資料夾或音檔拖到這裡")
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.title = "匯入自訂音效"
        panel.message = "選擇一個資料夾，或幾個音檔"
        panel.prompt = "匯入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        model.importPacks(urls, suggestedName: PackListLogic.suggestedImportName(for: urls))
    }

    // MARK: 進階

    private var advancedSection: some View {
        Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                HStack {
                    Button("重新掃描") { model.rescanPacks() }
                    Spacer()
                }
                SettingsCaption("在 Finder 裡改了音效包資料夾之後，按一下重新讀取。")
                if let global = model.settings.slap.playModeOverride {
                    HStack(alignment: .firstTextBaseline) {
                        Label("所有音效包目前都固定用「\(L10n.playMode(global))」播放，會優先於每個音效包自己的選擇。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("清除") { model.update { $0.slap.playModeOverride = nil } }
                            .controlSize(.small)
                    }
                }
                otherPackRows
                issueRows
            }
        }
    }

    @ViewBuilder
    private var otherPackRows: some View {
        let others = PackListLogic.otherPacks(model.packs, settings: model.settings)
        if !others.isEmpty {
            AdvancedSubheading("其他音效包（USB、蓋子、警報等）")
            ForEach(others) { pack in
                HStack(spacing: 8) {
                    PackSymbolView(summary: pack, size: 15)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(verbatim: PackNames.display(pack))
                            TagLabel(text: L10n.packCategory(pack.category))
                            if pack.source != .builtIn { TagLabel(text: L10n.packSource(pack.source), tint: .blue) }
                        }
                        Text(verbatim: "\(L10n.clipCount(pack.fileCount)) · \(Self.uses(pack))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                    Button { model.revealPack(id: pack.id) } label: { Image(systemName: "folder") }
                        .buttonStyle(.borderless)
                        .help("在 Finder 中顯示")
                        .accessibilityLabel("在 Finder 中顯示 \(PackNames.display(pack))")
                    if PackListLogic.canRemove(pack) {
                        Button { pendingRemoval.wrappedValue = pack } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("移到垃圾桶")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var issueRows: some View {
        if !model.packIssues.isEmpty {
            AdvancedSubheading("無法載入的資料夾")
            ForEach(Array(model.packIssues.enumerated()), id: \.offset) { _, issue in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: issue.directory.lastPathComponent)
                        Text(verbatim: issue.message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([issue.directory]) } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("在 Finder 中顯示")
                }
            }
        }
    }

    // MARK: Actions

    private func request(_ action: PendingAction) {
        if let pack = model.packs.first(where: { $0.id == action.packID }),
           PackListLogic.needsWarning(pack, settings: model.settings) {
            pendingWarning.wrappedValue = action
            return
        }
        perform(action)
    }

    private func confirmWarning(_ action: PendingAction) {
        model.acknowledgeWarning(packID: action.packID)
        perform(action)
    }

    private func perform(_ action: PendingAction) {
        switch action {
        case .select(let id): model.update { $0.slap.packID = id }
        case .preview(let id): model.previewSlapPack(id: id)
        }
    }

    private func warningText(for packID: String) -> String {
        let warning = model.packs.first(where: { $0.id == packID })?.contentWarning ?? ""
        return warning + "\n\n確認一次之後，這個音效包就不會再提醒。"
    }

    private var removalTitle: String {
        pendingRemoval.wrappedValue.map { "把「\(PackNames.display($0))」移到垃圾桶？" } ?? "移到垃圾桶？"
    }

    // MARK: Bindings

    /// Modes the pack can play, plus a stored override that it cannot (so the picker keeps a matching tag).
    private func playModeChoices(_ pack: PackSummary) -> [PlayMode] {
        var modes = PackListLogic.supportedPlayModes(for: pack)
        if let stored = model.settings.packs.overrides[pack.id]?.playMode, !modes.contains(stored) { modes.append(stored) }
        return PlayMode.allCases.filter(modes.contains)
    }

    private func playModeBinding(packID: String) -> Binding<PlayMode?> {
        Binding(get: { model.settings.packs.overrides[packID]?.playMode },
                set: { m in model.update { PackListLogic.setPlayMode(m, packID: packID, in: &$0) } })
    }

    private func gainBinding(packID: String) -> Binding<Double> {
        Binding(get: { PackListLogic.gain(packID: packID, settings: model.settings) },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.packGainStep, in: SliderSpec.packGain)
                    model.update { PackListLogic.setGain(q, packID: packID, in: &$0) }
                })
    }

    /// Turning the flash on goes through the photosensitivity alert; turning it off is immediate.
    private var flashBinding: Binding<Bool> {
        Binding(get: { model.settings.slap.comboFlash },
                set: { on in
                    if on {
                        if !model.settings.slap.comboFlash { confirmingFlash.wrappedValue = true }
                    } else {
                        model.update { $0.slap.comboFlash = false }
                    }
                })
    }

    private var flashStrengthBinding: Binding<Double> {
        Binding(get: { model.settings.slap.comboFlashStrength },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.flashStrengthStep, in: SliderSpec.flashStrength)
                    model.update { $0.slap.comboFlashStrength = q }
                })
    }

    private func isPresented<T>(_ state: State<T?>) -> Binding<Bool> {
        Binding(get: { state.wrappedValue != nil },
                set: { if !$0 { state.wrappedValue = nil } })
    }

    // MARK: Text

    /// The slap-list tag shows the play mode only where it tells something: 連擊, 連拍升級, or a mode the user chose.
    static func showsModeTag(_ pack: PackSummary, settings: SlapperSettings) -> Bool {
        let mode = PackListLogic.effectivePlayMode(for: pack, settings: settings)
        return mode == .combo || mode == .escalation
            || settings.packs.overrides[pack.id]?.playMode != nil || settings.slap.playModeOverride != nil
    }

    /// What an event / alarm pack is for, in words ("USB 插入、USB 拔除"), each use once.
    static func uses(_ pack: PackSummary) -> String {
        var seen = Set<String>()
        let words = pack.keys.map(L10n.eventKey).filter { seen.insert($0).inserted }
        return words.isEmpty ? "—" : words.joined(separator: "、")
    }

    static let flashWarning = """
        螢幕閃光會讓整個螢幕快速閃白。有光敏性癲癇病史、或對閃光敏感的人請不要開啟。

        Slapper 會限制閃光每秒最多 3 次、亮度上限 60%；開啟系統的「減少動態效果」時只會輕微淡入。若感到頭暈或不適，請立刻關閉。
        """

    static let importHelp = "把音檔或資料夾拖進來就好，會自動整理音量，存在這台 Mac。檔名決定用途（例如 usb-attach、open、close、charger-in），細節見 README。"
}

private extension PacksSettingsTab.PendingAction {
    var isSelect: Bool {
        if case .select = self { return true }
        return false
    }
}

/// One row of the slap-pack list.
struct PackRow: View {
    let pack: PackSummary
    let selected: Bool
    let hidden: Bool
    let effectiveMode: PlayMode
    /// Show the play-mode tag (PacksSettingsTab.showsModeTag).
    var showModeTag = true
    let needsWarning: Bool
    let onSelect: () -> Void
    let onPreview: () -> Void
    let onReveal: () -> Void
    let onToggleHidden: (Bool) -> Void
    let onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(selected ? "已選用" : "選用")
            PackSymbolView(summary: pack)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(verbatim: pack.name)
                        .fontWeight(selected ? .semibold : .regular)
                    if showModeTag { TagLabel(text: L10n.playMode(effectiveMode)) }
                    if pack.source != .builtIn { TagLabel(text: L10n.packSource(pack.source), tint: .blue) }
                    if needsWarning { TagLabel(text: "內容提醒", tint: .orange) }
                }
                if let description = pack.description {
                    Text(verbatim: description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(verbatim: L10n.clipCount(pack.fileCount))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            Button(action: onPreview) {
                Image(systemName: "play.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .help("試聽")
            .accessibilityLabel("試聽 \(pack.name)")
            Menu {
                Button("選用", action: onSelect).disabled(selected)
                Button("試聽", action: onPreview)
                Button("在 Finder 中顯示", action: onReveal)
                Button(hidden ? "取消隱藏" : "從清單隱藏") { onToggleHidden(!hidden) }
                    .disabled(selected && !hidden)
                if let onRemove {
                    Divider()
                    Button("移到垃圾桶…", role: .destructive, action: onRemove)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多動作")
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

/// Combo section / 拍打 tab: the cooldown is longer than the combo chain window, so every hit starts a new chain.
struct CooldownComboWarning: View {
    @Bindable var model: SlapperModel

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(Self.text(cooldown: model.settings.slap.cooldown), systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            Spacer()
            Button("改成 \(L10n.cooldown(SlapModeSettings().cooldown))") {
                model.update { $0.slap.cooldown = SlapModeSettings().cooldown }
            }
            .controlSize(.small)
        }
    }

    static func text(cooldown: Double) -> String {
        "冷卻時間（\(L10n.cooldown(cooldown))）超過連擊間隔 \(L10n.cooldown(PackListLogic.comboChainWindow))，連擊不會累積，也不會有播報員、重拳和 K.O.。"
    }
}

/// A small heading inside the 進階 group.
private struct AdvancedSubheading: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 4)
    }
}
