// LidEffectsSettingsTab.swift — 畫面效果: the switch (turning it on with the old style "none" picks 流動) and why it
// is paused; while on: 樣式 (流動 / 暮色 / 薄霧 cards and the preview card), Screen Recording while not granted, a
// link to 蓋子 for the creak, and 進階 (collapsed): 微調外觀 (tilt / blur / shade), where the fold starts and
// 低耗電模式時照常運作. Needs the lid angle sensor; without one only an explanation is shown.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct LidEffectsSettingsTab: View {
    @Bindable var model: SlapperModel
    @Environment(\.slapperActions) private var injected

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    private var actions: SlapperActions { injected ?? .live(model) }
    private var fx: LidEffectsSettings { model.settings.lidEffects }

    var body: some View {
        Form {
            if LidUILogic.sensorAvailable(model.live.lid) {
                mainSection
                if fx.enabled {
                    styleSection
                    permissionSection
                    soundSection
                    advancedSection
                }
            } else {
                Section {
                    SettingsCaption("這台 Mac 沒有蓋子角度感測器（需要較新的 MacBook），無法使用畫面效果。")
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }

    // MARK: Sections

    private var mainSection: some View {
        Section {
            Toggle("畫面效果", isOn: enabledBinding)
            SettingsCaption("闔上蓋子時，桌面跟著往後倒、變模糊、變暗。需要螢幕錄製權限。")
            if let note = Self.pausedNote(settings: model.settings, lowPowerMode: model.live.power?.lowPowerMode ?? false) {
                PausedNoteLabel(text: note)
            }
        }
    }

    private var styleSection: some View {
        Section("樣式") {
            HStack(alignment: .top, spacing: 8) {
                ForEach(LidEffectsUILogic.cardStyles, id: \.self) { style in
                    LidEffectStyleCard(style: style, settings: fx, selected: fx.style == style) {
                        model.update { $0.lidEffects.style = style }
                    }
                }
            }
            .padding(.vertical, 2)
            LidEffectPreviewCard(settings: fx, liveAngle: model.live.lidAngle,
                                 sensorAvailable: LidUILogic.sensorAvailable(model.live.lid),
                                 onPlay: { actions.playLidEffectPreview() })
            if model.live.lidAngle == nil {
                SettingsCaption("現在讀不到蓋子角度，預覽暫時不能跟著蓋子。")
            }
        }
    }

    @ViewBuilder
    private var permissionSection: some View {
        let state = PermissionUILogic.screenRecording(needed: fx.enabled && fx.style != .none,
                                                      status: model.permissions.screenRecording)
        if state == .ask || state == .denied {
            Section("權限") {
                ScreenRecordingRows(state: state,
                                    onRequest: { actions.requestScreenRecording() },
                                    onOpenSettings: { actions.openPrivacySettings(.screenRecording) })
            }
        }
    }

    private var soundSection: some View {
        Section("聲音") {
            HStack(alignment: .firstTextBaseline) {
                SettingsCaption("想要吱嘎聲？到「蓋子」分頁打開「蓋子吱嘎聲」。")
                Spacer()
                Button("前往蓋子設定") { SettingsNavigation.shared.tab = .lid }
                    .controlSize(.small)
            }
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                Toggle("微調外觀", isOn: customBinding)
                if fx.customization == .custom {
                    multiplierRow("傾斜", value: fx.custom.tilt) { v in model.update { $0.lidEffects.custom.tilt = v } }
                    multiplierRow("模糊", value: fx.custom.blur) { v in model.update { $0.lidEffects.custom.blur = v } }
                    multiplierRow("陰影", value: fx.custom.shade) { v in model.update { $0.lidEffects.custom.shade = v } }
                    HStack {
                        SettingsCaption("100% 是樣式原本的樣子，0% 是完全不要，200% 是加倍。")
                        Spacer()
                        Button("全部改回 100%") { model.update { $0.lidEffects.custom = LidEffectParams() } }
                            .controlSize(.small)
                            .disabled(fx.custom == LidEffectParams())
                    }
                } else {
                    SettingsCaption("打開後可以分別調整傾斜、模糊和陰影的程度。")
                }
                LabeledContent("從幾度開始摺疊") {
                    HStack(spacing: 8) {
                        Slider(value: Binding(get: { fx.engageAngle }, set: { v in
                            let q = SliderMath.quantize(v, step: LidEffectsUILogic.engageStep, in: LidEffectsUILogic.engageRange)
                            model.update { $0.lidEffects.engageAngle = q }
                        }), in: LidEffectsUILogic.engageRange)
                        .labelsHidden()
                        .frame(width: 180)
                        .accessibilityLabel("從幾度開始摺疊")
                        .accessibilityValue(L10n.degrees(fx.engageAngle))
                        Text(verbatim: L10n.degrees(fx.engageAngle))
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                SettingsCaption("蓋子低於這個角度才開始摺疊，越接近闔上摺得越深。平常打開在 100–120° 時不會有效果。")
                Toggle("低耗電模式時照常運作", isOn: model.binding(\.lidEffects.runInLowPowerMode))
                    .disabled(!fx.enabled)
                SettingsCaption("關著時，打開低耗電模式會暫停畫面效果以省電（闔蓋時要擷取畫面，比較耗電）。")
                SettingsCaption("畫面只在記憶體裡處理，不會存檔；只在內建螢幕顯示。蓋子停住 1.5 秒後效果會淡出。")
            }
        }
    }

    // MARK: Logic

    /// The main switch. Turning it on with the old style "none" (no longer offered) picks 流動, so the switch alone
    /// decides whether there is an effect.
    private var enabledBinding: Binding<Bool> {
        Binding(get: { model.settings.lidEffects.enabled },
                set: { on in model.update { Self.setEnabled(on, in: &$0.lidEffects) } })
    }

    static func setEnabled(_ on: Bool, in fx: inout LidEffectsSettings) {
        fx.enabled = on
        if on && fx.style == .none { fx.style = .drift }
    }

    /// 微調外觀: customization .custom (on) / .defaults (off); the multipliers are kept either way.
    private var customBinding: Binding<Bool> {
        Binding(get: { model.settings.lidEffects.customization == .custom },
                set: { on in model.update { $0.lidEffects.customization = on ? .custom : .defaults } })
    }

    /// LidEffectsUILogic.pausedNote, plus the stored style "none" (an effect switched on without a style).
    static func pausedNote(settings: SlapperSettings, lowPowerMode: Bool) -> String? {
        if let note = LidEffectsUILogic.pausedNote(settings: settings, lowPowerMode: lowPowerMode) { return note }
        if settings.lidEffects.enabled && settings.lidEffects.style == .none { return "暫停中：還沒有選樣式。" }
        return nil
    }

    private func multiplierRow(_ title: String, value: Double, set: @escaping @MainActor (Double) -> Void) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value }, set: { v in
                    set(SliderMath.quantize(v, step: LidEffectsUILogic.multiplierStep, in: LidEffectsUILogic.multiplierRange))
                }), in: LidEffectsUILogic.multiplierRange)
                .labelsHidden()
                .frame(width: 200)
                .accessibilityLabel(title)
                .accessibilityValue(L10n.multiplier(value))
                Text(verbatim: L10n.multiplier(value))
                    .monospacedDigit()
                    .frame(width: 48, alignment: .trailing)
            }
        }
    }
}

/// "⏸ 暫停中：…" in orange under the main switch.
private struct PausedNoteLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "pause.circle")
            .font(.caption)
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
    }
}
