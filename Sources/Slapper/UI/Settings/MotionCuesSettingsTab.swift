// MotionCuesSettingsTab.swift — 暈車輔助: the switch (and why it is paused); while on: 外觀 (four looks, the static
// band preview, Screen Recording for 簡約), 調整 (sensitivity, 重新校正), and 進階 (collapsed): size, spread,
// visibility, dots per side, both reverse switches, 低耗電模式時照常運作, 恢復預設. The live overlay is SlapVisual's.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct MotionCuesSettingsTab: View {
    @Bindable var model: SlapperModel
    @Environment(\.slapperActions) private var injected

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    private var actions: SlapperActions { injected ?? .live(model) }
    private var mc: MotionCuesSettings { model.settings.motionCues }

    var body: some View {
        Form {
            mainSection
            if mc.enabled {
                lookSection
                tuningSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }

    // MARK: Sections

    private var mainSection: some View {
        Section {
            Toggle("暈車輔助", isOn: model.binding(\.motionCues.enabled))
            SettingsCaption("坐車時看螢幕容易暈？螢幕兩側的圓點會跟著車子加速、煞車、轉彎移動，讓眼睛和身體的感覺一致。")
            if let note = MotionCuesUILogic.pausedNote(settings: model.settings, lowPowerMode: model.live.power?.lowPowerMode ?? false,
                                                       lidClosed: model.live.lidPhase == .closed) {
                PausedNoteLabel(text: note)
            } else if MotionCuesUILogic.simpleBlocked(mc, screenRecording: model.permissions.screenRecording) {
                PausedNoteLabel(text: "暫停中：「簡約」外觀需要螢幕錄製權限，請在下方「外觀」允許。")
            }
        }
    }

    private var lookSection: some View {
        let state = PermissionUILogic.screenRecording(needed: mc.enabled && MotionCuesUILogic.needsScreenRecording(mc.look),
                                                      status: model.permissions.screenRecording)
        return Section("外觀") {
            HStack(alignment: .top, spacing: 8) {
                ForEach(MotionCueLook.allCases, id: \.self) { look in
                    MotionCueLookCard(look: look, selected: mc.look == look) {
                        model.update { $0.motionCues.look = look }
                    }
                }
            }
            .padding(.vertical, 2)
            MotionCueBandPreview(settings: mc, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                .frame(height: 170)
            SettingsCaption("靜止的示意圖：大小、範圍、明顯程度和點數照實際比例顯示。")
            if MotionCuesUILogic.needsScreenRecording(mc.look) {
                ScreenRecordingRows(state: state,
                                    onRequest: { actions.requestScreenRecording() },
                                    onOpenSettings: { actions.openPrivacySettings(.screenRecording) })
            }
        }
    }

    private var tuningSection: some View {
        Section("調整") {
            Picker("靈敏度", selection: model.binding(\.motionCues.sensitivity)) {
                ForEach(MotionCueSensitivity.allCases, id: \.self) { s in
                    Text(verbatim: L10n.motionCueSensitivity(s)).tag(s)
                }
            }
            .pickerStyle(.segmented)
            SettingsCaption(L10n.motionCueSensitivityDescription(mc.sensitivity))
            HStack {
                Button("重新校正") { actions.recenterMotionCues() }
                    .disabled(!mc.enabled)
                Spacer()
            }
            SettingsCaption("換了擺放角度（例如從桌上移到腿上）後按一下，按的時候讓 Mac 保持靜止約 1 秒。")
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                sliderRow("大小", readout: L10n.points(mc.size), value: mc.size, range: MotionCuesUILogic.sizeRange,
                          step: MotionCuesUILogic.sizeStep) { v in model.update { $0.motionCues.size = v } }
                sliderRow("分布範圍", readout: L10n.percent(mc.spread), value: mc.spread, range: SettingsLimits.unit,
                          step: MotionCuesUILogic.unitStep) { v in model.update { $0.motionCues.spread = v } }
                SettingsCaption("圓點離螢幕邊緣可以多遠：越大，兩側的窄帶越寬。")
                sliderRow("明顯程度", readout: L10n.percent(mc.visibility), value: mc.visibility, range: SettingsLimits.unit,
                          step: MotionCuesUILogic.unitStep) { v in model.update { $0.motionCues.visibility = v } }
                Stepper(value: model.binding(\.motionCues.dotsPerSide), in: MotionCuesUILogic.dotsRange) {
                    LabeledContent("點數") { Text(verbatim: L10n.dotsPerSide(mc.dotsPerSide)).monospacedDigit() }
                }
                Toggle("水平反向", isOn: model.binding(\.motionCues.reverseHorizontal))
                SettingsCaption("轉彎時圓點往相反的一側移動。")
                Toggle("垂直反向", isOn: model.binding(\.motionCues.reverseVertical))
                SettingsCaption("加速時往上、煞車時往下（預設是加速往下、煞車往上）。")
                Toggle("低耗電模式時照常運作", isOn: model.binding(\.motionCues.runInLowPowerMode))
                    .disabled(!mc.enabled)
                SettingsCaption("關著時，打開低耗電模式會暫停暈車輔助以省電。")
                HStack {
                    Button("恢復預設") { actions.resetMotionCues() }
                        .disabled(MotionCuesUILogic.isDefault(mc))
                    Spacer()
                }
                SettingsCaption("外觀、大小、靈敏度等改回預設值，不會關掉暈車輔助。")
                SettingsCaption("圓點只出現在內建螢幕兩側，滑鼠點擊會直接穿過；闔上蓋子只用外接螢幕時不會顯示。")
                SettingsCaption("暈車輔助開著時，畫面效果會暫停。macOS 內建的「車輛動態提示」和這個功能重複，建議只開一個。")
            }
        }
    }

    private func sliderRow(_ title: String, readout: String, value: Double, range: ClosedRange<Double>, step: Double,
                           set: @escaping @MainActor (Double) -> Void) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value }, set: { v in set(SliderMath.quantize(v, step: step, in: range)) }), in: range)
                    .labelsHidden()
                    .frame(width: 200)
                    .accessibilityLabel(title)
                    .accessibilityValue(readout)
                Text(verbatim: readout)
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
        }
    }
}

/// "⏸ 暫停中：…" in orange under a mode's main switch (暈車輔助, 畫面效果).
private struct PausedNoteLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "pause.circle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}
