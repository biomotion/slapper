// LidSettingsTab.swift — 蓋子: 蓋子吱嘎聲 (switch; volume and preview while on), 開蓋／闔蓋音效 (switch; the two
// SoundRefPickers and volume while on), the live angle (gauge with the trigger angles), and 進階 (collapsed, while
// either feature is on): the creak pack, both trigger angles with "用目前角度", creak ducking. Without a lid angle
// sensor only an explanation is shown.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct LidSettingsTab: View {
    @Bindable var model: SlapperModel

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            if LidUILogic.sensorAvailable(model.live.lid) {
                creakSection
                openCloseSection
                liveSection
                if model.settings.lid.creakEnabled || model.settings.lid.openCloseEnabled {
                    advancedSection
                }
            } else {
                Section {
                    SettingsCaption(LidUILogic.sensorNote(.unavailable, anyLidFeature: false) ?? "")
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }

    // MARK: 蓋子吱嘎聲

    private var creakSection: some View {
        let lid = model.settings.lid
        return Section {
            Toggle("蓋子吱嘎聲", isOn: model.binding(\.lid.creakEnabled))
            SettingsCaption("慢慢開闔蓋子時像老木門一樣吱嘎響：越慢越大聲，停下來就安靜。")
            if lid.creakEnabled {
                VolumeRow(title: "音量", value: model.binding(\.lid.creakVolume))
                LabeledContent("試聽") {
                    Button {
                        let slot = SoundSlot.creak(packID: lid.creakPackID)
                        model.preview(.pack(id: lid.creakPackID, key: EventKey.lidCreak), defaultKey: slot.defaultKey,
                                      modePackID: slot.modePackID)
                    } label: {
                        Label("吱嘎聲", systemImage: "play.circle")
                    }
                    .controlSize(.small)
                    .help(model.muted ? "靜音中，不會發出聲音" : "播放一段吱嘎聲")
                }
            }
        }
    }

    private var creakPackHasLoop: Bool {
        model.packs.first(where: { $0.id == model.settings.lid.creakPackID })?.keys.contains(EventKey.lidCreak) ?? false
    }

    // MARK: 開蓋／闔蓋音效

    private var openCloseSection: some View {
        Section {
            Toggle("開蓋／闔蓋音效", isOn: model.binding(\.lid.openCloseEnabled))
            SettingsCaption("打開、闔上蓋子時各響一聲。")
            if model.settings.lid.openCloseEnabled {
                SoundRefPicker(title: "開蓋時", ref: model.binding(\.lid.openSound), slot: .lid(.opened), packs: model.packs,
                               hiddenPackIDs: model.settings.packs.hiddenPackIDs, defaultHint: Self.openCloseDefaultHint,
                               muted: model.muted, onPreview: { preview($0, .lid(.opened)) })
                SoundRefPicker(title: "闔蓋時", ref: model.binding(\.lid.closeSound), slot: .lid(.closed), packs: model.packs,
                               hiddenPackIDs: model.settings.packs.hiddenPackIDs, defaultHint: Self.openCloseDefaultHint,
                               muted: model.muted, onPreview: { preview($0, .lid(.closed)) })
                VolumeRow(title: "音量", value: model.binding(\.lid.openCloseVolume))
            }
        }
    }

    static let openCloseDefaultHint = "預設是內建的開蓋、闔蓋音效"

    // MARK: 目前角度

    private var liveSection: some View {
        let lid = model.settings.lid
        return Section("目前角度") {
            HStack(alignment: .center, spacing: 18) {
                VStack(spacing: 4) {
                    LidAngleGauge(angle: model.live.lidAngle, closeTrigger: lid.closeTriggerAngle,
                                  openTrigger: lid.openTriggerAngle, showTriggers: lid.openCloseEnabled)
                    if lid.openCloseEnabled {
                        LidTriggerLegend(closeTrigger: lid.closeTriggerAngle, openTrigger: lid.openTriggerAngle)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: model.live.lidAngle.map { L10n.degrees($0) } ?? "—°")
                        .font(.system(size: 34, weight: .semibold))
                        .monospacedDigit()
                        .accessibilityLabel(Text(verbatim: "目前角度 " + (model.live.lidAngle.map { L10n.degrees($0) } ?? "未知")))
                    if let phase = model.live.lidPhase {
                        Text(verbatim: L10n.lidPhase(phase)).foregroundStyle(.secondary)
                    }
                    LidServiceStatusLine(state: model.live.lid)
                        .font(.caption)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            if let note = LidUILogic.sensorNote(model.live.lid, anyLidFeature: LidUILogic.anyLidFeature(model.settings)) {
                SettingsCaption(note)
            }
        }
    }

    // MARK: 進階

    private var advancedSection: some View {
        let lid = model.settings.lid
        return Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                if lid.creakEnabled {
                    ModePackPicker(title: "吱嘎聲的音效包", packID: model.binding(\.lid.creakPackID),
                                   candidates: LidUILogic.creakPacks(model.packs, current: lid.creakPackID))
                    if !creakPackHasLoop {
                        SettingsCaption("這個音效包沒有吱嘎聲，會改用內建的吱嘎聲。")
                    }
                }
                if lid.openCloseEnabled {
                    TriggerAngleRow(title: "闔蓋觸發角度", value: lid.closeTriggerAngle, range: LidUILogic.closeTriggerRange,
                                    current: model.live.lidAngle, tint: LidAngleGauge.closeColor,
                                    onChange: { v in model.update { LidUILogic.setCloseTrigger(v, in: &$0.lid) } })
                    SettingsCaption("蓋子往下闔過這個角度時播闔蓋音效。角度太小，可能來不及在螢幕關掉前播完。")
                    TriggerAngleRow(title: "開蓋觸發角度", value: lid.openTriggerAngle, range: LidUILogic.openTriggerRange,
                                    current: model.live.lidAngle, tint: LidAngleGauge.openColor,
                                    onChange: { v in model.update { LidUILogic.setOpenTrigger(v, in: &$0.lid) } })
                    SettingsCaption("闔上之後，往上打開超過這個角度時播開蓋音效；一定比闔蓋角度小。")
                }
                if lid.creakEnabled && lid.openCloseEnabled {
                    Toggle("開蓋、闔蓋音效播放時降低吱嘎聲", isOn: model.binding(\.lid.duckCreakDuringOpenClose))
                    SettingsCaption("吱嘎聲暫時降到 30%，讓開蓋、闔蓋音效聽得清楚，播完再慢慢回來。")
                }
                if lid.openCloseEnabled {
                    SettingsCaption("讀不到角度時改用系統的闔蓋訊號（比較晚，可能來不及播完）。")
                }
            }
        }
    }

    private func preview(_ ref: SoundRef, _ slot: SoundSlot) {
        model.preview(ref, defaultKey: slot.defaultKey, modePackID: slot.modePackID)
    }
}

/// "闔蓋觸發角度 ──●── 30° [用目前角度]".
struct TriggerAngleRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    /// Live hinge angle for "用目前角度" (disabled when unknown).
    let current: Double?
    var tint: Color = .accentColor
    let onChange: @MainActor (Double) -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value }, set: onChange), in: range)
                    .labelsHidden()
                    .tint(tint)
                    .frame(width: 140)
                    .accessibilityLabel(title)
                    .accessibilityValue(L10n.degrees(value))
                Text(verbatim: L10n.degrees(value))
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
                Button("用目前角度") { if let current { onChange(current) } }
                    .controlSize(.small)
                    .disabled(current == nil)
                    .help(current.map { "設成現在的 \(L10n.degrees($0))" } ?? "目前讀不到角度")
            }
        } label: {
            Text(title)
        }
    }
}

/// "● 感測器：運作中" with a state-colored dot.
struct LidServiceStatusLine: View {
    let state: LidServiceState

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(verbatim: "感測器：" + L10n.lidService(state))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var color: Color {
        switch state {
        case .polling: .green
        case .failed: .orange
        case .unavailable: .red
        case .stopped: .gray
        }
    }
}
