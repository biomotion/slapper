// SlapSettingsTab.swift — 拍打: the 拍打模式 switch (and the sensor state); 調整: 觸發力道 (word readout, end labels),
// 冷卻時間, 依力道調整音量; 試拍看看 (the slap test, stopped when the tab goes away); 進階 (collapsed): 偵測方式, the
// threshold in g, the typing / lid / plug guards, the optional slap delay and the always-on protections.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct SlapSettingsTab: View {
    @Bindable var model: SlapperModel

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let advancedOpen: State<Bool>
    /// This tab started the running slap test (so leaving the tab stops it).
    private let startedTest = State(initialValue: false)

    /// What the guard switches store when turned on (and 0 = off).
    static let plugSuppressionOn = 1.5
    static let lookaheadOn = 0.10

    init(model: SlapperModel, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            Section {
                Toggle("拍打模式", isOn: model.binding(\.slap.enabled))
                SettingsCaption("拍一下 MacBook 就出聲。關掉時不讀取感測器，比較省電。")
                if model.settings.slap.enabled {
                    LabeledContent("感測器") {
                        SensorStatusLine(state: model.live.accel, enabled: true, showPrefix: false)
                    }
                }
            }
            if model.settings.slap.enabled {
                tuningSection
                testSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 460)
        .onDisappear { stopTestIfStartedHere() }
        .onChange(of: model.settings.slap.enabled) { _, on in
            if !on { stopTestIfStartedHere() }
        }
    }

    // MARK: Sections

    private var tuningSection: some View {
        Section("調整") {
            EndLabeledSlider(title: "觸發力道",
                             readout: Self.forceWord(slider: model.settings.slap.sensitivity),
                             value: sensitivityBinding,
                             range: SliderSpec.sensitivity,
                             leading: "輕輕碰就響",
                             trailing: "用力拍才響")
            SettingsCaption("拍了沒反應就往左；打字也會響就往右。")
            EndLabeledSlider(title: "冷卻時間",
                             readout: L10n.cooldown(model.settings.slap.cooldown),
                             value: cooldownBinding,
                             range: SliderSpec.cooldown,
                             leading: "連續響",
                             trailing: "隔久一點")
            SettingsCaption("響過之後，這段時間內再拍不會響，也不計數。")
            if selectedPackIsCombo, PackListLogic.cooldownBlocksCombo(model.settings) {
                CooldownComboWarning(model: model)
            }
            Toggle("依力道調整音量", isOn: model.binding(\.general.dynamicVolume))
            SettingsCaption(model.settings.general.dynamicVolume
                            ? "輕拍小聲、重擊大聲（只影響拍打）。"
                            : "每一下拍打都用同樣的音量。")
        }
    }

    private var testSection: some View {
        let test = model.slapTest
        let fullScale = OnboardingFlow.meterFullScale(threshold: threshold)
        return Section("試拍看看") {
            if test.running {
                LevelMeter(fraction: OnboardingFlow.meterFraction(test.liveG, fullScale: fullScale),
                           marker: OnboardingFlow.meterFraction(threshold, fullScale: fullScale))
                    .padding(.vertical, 4)
                HStack {
                    Text(verbatim: "偵測到 \(test.detectedHits) 下")
                        .monospacedDigit()
                    Spacer()
                    Button("停止") { stopTest() }
                }
            } else {
                HStack {
                    Text(verbatim: "最近一次：" + L10n.impact(model.live.lastImpact))
                        .monospacedDigit()
                    Spacer()
                    Button("開始試拍") { startTest() }
                }
            }
            if let reject = model.live.lastReject {
                Text(verbatim: L10n.reject(reject))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsCaption("沒響的拍打會顯示原因，可以用來調整觸發力道。")
        }
    }

    private var advancedSection: some View {
        let lidSensor = LidUILogic.sensorAvailable(model.live.lid)
        return Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
            if advancedOpen.wrappedValue {
                Picker("偵測方式", selection: model.binding(\.advanced.detectorEngine)) {
                    ForEach(DetectorEngine.allCases, id: \.self) { e in
                        Text(L10n.detectorEngine(e)).tag(e)
                    }
                }
                SettingsCaption(L10n.detectorEngineDescription(model.settings.advanced.detectorEngine))
                LabeledContent("目前門檻") {
                    Text(verbatim: L10n.thresholdG(threshold)).monospacedDigit()
                }
                Toggle("打字時不算拍打", isOn: model.binding(\.advanced.typingGuard))
                SettingsCaption(model.settings.advanced.typingGuard
                                ? "按鍵盤或觸控板後的 80 毫秒內只算重擊，打字不會響。"
                                : "關掉後，打字或敲觸控板也可能被當成拍打。")
                if lidSensor {
                    Toggle("開闔蓋子時不算拍打", isOn: model.binding(\.advanced.lidMotionGuard))
                    SettingsCaption(model.settings.advanced.lidMotionGuard
                                    ? "蓋子正在開闔時只算重擊，開闔的震動不會響。"
                                    : "關掉後，開闔蓋子的震動也可能被當成拍打。")
                }
                Toggle("插線、拔線後不算拍打", isOn: plugGuardBinding)
                if model.settings.advanced.plugImpactSuppression > 0 {
                    sliderRow("時間", readout: PlugJoltLogic.suppressionText(model.settings.advanced.plugImpactSuppression),
                              value: model.settings.advanced.plugImpactSuppression,
                              range: Self.plugSuppressionOnRange, step: PlugJoltLogic.suppressionStep) { v in
                        model.update { $0.advanced.plugImpactSuppression = v }
                    }
                }
                SettingsCaption("接上 USB 或充電器的震動常被當成拍打；之後這段時間內的拍打不會響。")
                Toggle("稍微延後拍打聲", isOn: lookaheadBinding)
                if model.settings.advanced.impactLookahead > 0 {
                    sliderRow("延後", readout: PlugJoltLogic.lookaheadText(model.settings.advanced.impactLookahead),
                              value: model.settings.advanced.impactLookahead,
                              range: Self.lookaheadOnRange, step: PlugJoltLogic.lookaheadStep) { v in
                        model.update { $0.advanced.impactLookahead = v }
                    }
                }
                SettingsCaption("拍打聲晚一點點才播，讓插線的震動先被認出來。插線時常常先響一聲拍打，才需要打開。")
                SettingsCaption(Self.alwaysOnNote)
            }
        }
    }

    // MARK: Slap test

    private func startTest() {
        model.startSlapTest()
        startedTest.wrappedValue = model.slapTest.running
    }

    private func stopTest() {
        model.stopSlapTest()
        startedTest.wrappedValue = false
    }

    private func stopTestIfStartedHere() {
        guard startedTest.wrappedValue else { return }
        stopTest()
    }

    // MARK: Logic

    /// The 觸發力道 readout: the word of the preset nearest to the slider ("很輕／輕／中等／用力／很用力").
    static func forceWord(slider: Double) -> String {
        L10n.sensitivity(nearestPreset(slider: slider))
    }

    static func nearestPreset(slider: Double) -> SensitivityPreset {
        let s = slider.isFinite ? slider : SlapModeSettings().sensitivity
        return SensitivityPreset.allCases.min { abs($0.sliderPosition - s) < abs($1.sliderPosition - s) } ?? .medium
    }

    /// The seconds / milliseconds sliders shown while their switch is on (0 is the switch's "off").
    static let plugSuppressionOnRange: ClosedRange<Double> = PlugJoltLogic.suppressionStep...SliderSpec.plugSuppression.upperBound
    static let lookaheadOnRange: ClosedRange<Double> = PlugJoltLogic.lookaheadStep...SliderSpec.impactLookahead.upperBound

    static let alwaysOnNote = "一律開著的保護：Slapper 自己正在播的聲音不會被當成拍打；好幾個聲音同時發生時，1.5 秒內只播比較重要的那一個；防盜警報期間只播警報。"

    private var selectedPackIsCombo: Bool {
        guard let pack = model.packs.first(where: { $0.id == model.settings.slap.packID }) else { return false }
        return PackListLogic.effectivePlayMode(for: pack, settings: model.settings) == .combo
    }

    private var threshold: Double {
        SensitivityScale.thresholdG(slider: model.settings.slap.sensitivity, engine: model.settings.advanced.detectorEngine)
    }

    // MARK: Bindings

    private var sensitivityBinding: Binding<Double> {
        Binding(get: { model.settings.slap.sensitivity },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.sensitivityStep, in: SliderSpec.sensitivity)
                    model.update { $0.slap.sensitivity = q }
                })
    }

    private var cooldownBinding: Binding<Double> {
        Binding(get: { model.settings.slap.cooldown },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.cooldownStep, in: SliderSpec.cooldown)
                    model.update { $0.slap.cooldown = q }
                })
    }

    /// 插線、拔線後不算拍打: on = 1.5 s, off = 0 (advanced.plugImpactSuppression).
    private var plugGuardBinding: Binding<Bool> {
        Binding(get: { model.settings.advanced.plugImpactSuppression > 0 },
                set: { on in model.update { $0.advanced.plugImpactSuppression = on ? Self.plugSuppressionOn : 0 } })
    }

    /// 稍微延後拍打聲: on = 0.10 s, off = 0 (advanced.impactLookahead).
    private var lookaheadBinding: Binding<Bool> {
        Binding(get: { model.settings.advanced.impactLookahead > 0 },
                set: { on in model.update { $0.advanced.impactLookahead = on ? Self.lookaheadOn : 0 } })
    }

    private func sliderRow(_ title: String, readout: String, value: Double, range: ClosedRange<Double>, step: Double,
                           set: @escaping @MainActor (Double) -> Void) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: Binding(get: { value }, set: { v in set(SliderMath.quantize(v, step: step, in: range)) }), in: range)
                    .labelsHidden()
                    .frame(width: 180)
                    .accessibilityLabel(title)
                    .accessibilityValue(readout)
                Text(verbatim: readout)
                    .monospacedDigit()
                    .frame(width: 64, alignment: .trailing)
            }
        }
    }
}
