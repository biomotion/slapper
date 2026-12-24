// GeneralSettingsTab.swift — 一般: 登入時自動打開, 主音量, menu-bar display, the lifetime counter (歸零), the
// welcome flow again; 進階 (collapsed): Reset All Settings (optionally with the counter).
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct GeneralSettingsTab: View {
    @Bindable var model: SlapperModel
    @Bindable var loginItem: LoginItemController
    @Environment(\.openWindow) private var openWindow

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let alsoClearCounter = State(initialValue: false)
    private let confirmingReset = State(initialValue: false)
    private let confirmingCounterReset = State(initialValue: false)
    private let advancedOpen: State<Bool>

    init(model: SlapperModel, loginItem: LoginItemController, advancedExpanded: Bool = false) {
        _model = Bindable(model)
        _loginItem = Bindable(loginItem)
        advancedOpen = State(initialValue: advancedExpanded)
    }

    var body: some View {
        Form {
            Section("啟動") {
                Toggle("登入時自動打開", isOn: $loginItem.isOn)
                    .disabled(!loginItem.switchEnabled)
                SettingsCaption(loginItem.statusText)
                if loginItem.state == .requiresApproval {
                    HStack {
                        Button("打開「登入項目」設定…") { loginItem.openSystemSettings() }
                        Spacer()
                    }
                }
                if let error = loginItem.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Section("主音量") {
                LabeledContent("主音量") {
                    HStack(spacing: 8) {
                        Slider(value: volumeBinding, in: SliderSpec.volume)
                            .labelsHidden()
                            .frame(width: 200)
                            .accessibilityLabel("主音量")
                        Text(verbatim: L10n.percent(model.settings.general.masterVolume))
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                SettingsCaption("所有聲音都跟著主音量，只有防盜警笛例外。")
                if model.muted {
                    Label("靜音中：這次啟動不會發出聲音，設定照常儲存。", systemImage: "speaker.slash.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Section("選單列") {
                Picker("選單列顯示", selection: model.binding(\.general.menuBarDisplay)) {
                    ForEach(MenuBarDisplayChoices.choices(current: model.settings.general.menuBarDisplay,
                                                          lidSensorAvailable: LidUILogic.sensorAvailable(model.live.lid)),
                            id: \.self) { d in
                        Text(L10n.menuBarDisplay(d)).tag(d)
                    }
                }
                SettingsCaption(Self.menuBarCaption(model.settings.general.menuBarDisplay, lid: model.live.lid))
            }
            Section("拍打次數") {
                HStack {
                    Text(verbatim: "總計 \(L10n.count(model.lifetimeSlaps)) 次")
                        .monospacedDigit()
                    Spacer()
                    Button("歸零") { confirmingCounterReset.wrappedValue = true }
                        .disabled(model.lifetimeSlaps == 0 && model.sessionSlaps == 0)
                }
                .alert("把拍打次數歸零？", isPresented: confirmingCounterReset.projectedValue) {
                    Button("歸零", role: .destructive) { model.resetCount() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(verbatim: L10n.counterResetQuestion(lifetime: model.lifetimeSlaps))
                }
            }
            Section("歡迎流程") {
                HStack {
                    Button("重新顯示歡迎流程…") {
                        model.showOnboardingAgain()
                        WindowPresenter.openOnboarding(openWindow)
                    }
                    Spacer()
                }
                SettingsCaption("重看一次介紹和拍打測試。完成時會照你選的用途打開或關閉拍打模式和防盜模式。")
            }
            Section {
                DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
                if advancedOpen.wrappedValue {
                    Toggle("也清除拍打次數", isOn: alsoClearCounter.projectedValue)
                    HStack {
                        Button("重設所有設定…", role: .destructive) { confirmingReset.wrappedValue = true }
                        Spacer()
                    }
                    SettingsCaption("所有設定回到預設值；歡迎流程的完成狀態會保留。遇到奇怪的問題時可以試試。")
                    if model.antiTheftProtecting {
                        Label("防盜警戒中：重設不會改動防盜設定，也不會關掉防盜。要關掉防盜，請先按「解除警戒…」用 Touch ID 或密碼確認。",
                              systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 460)
        .alert("重設所有設定？", isPresented: confirmingReset.projectedValue) {
            Button("重設", role: .destructive) {
                model.resetAllSettings(includingCounter: alsoClearCounter.wrappedValue)
                alsoClearCounter.wrappedValue = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(Self.resetMessage(includingCounter: alsoClearCounter.wrappedValue, lifetime: model.lifetimeSlaps,
                                   usbRules: model.settings.usb.rules.count,
                                   chargerRules: model.settings.power.chargerRules.count))
        }
    }

    private var volumeBinding: Binding<Double> {
        Binding(get: { model.settings.general.masterVolume },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.volumeStep, in: SliderSpec.volume)
                    model.update { $0.general.masterVolume = q }
                })
    }

    static func menuBarCaption(_ display: MenuBarDisplay, lid: LidServiceState) -> String {
        switch display {
        case .slapCount: return "選單列的 ✋ 旁邊顯示總拍打次數。"
        case .iconOnly: return "選單列只顯示 ✋。"
        case .lidAngle:
            if lid == .unavailable { return "這台 Mac 沒有蓋子角度感測器，角度會顯示成「—°」。" }
            return "選單列顯示即時的蓋子角度（會一直讀取角度感測器，耗電很少）。"
        }
    }

    /// The Reset All Settings alert: what goes back to the defaults (the user's own rules counted), the counter.
    static func resetMessage(includingCounter: Bool, lifetime: Int, usbRules: Int = 0, chargerRules: Int = 0) -> String {
        var rules: [String] = []
        if usbRules > 0 { rules.append("\(usbRules) 條 USB 規則") }
        if chargerRules > 0 { rules.append("\(chargerRules) 條充電器規則") }
        let included = rules.isEmpty
            ? "包含自訂警報桌布和每個音效包的個別設定。"
            : "包含你建立的 " + rules.joined(separator: "、") + "、自訂警報桌布和每個音效包的個別設定。"
        let counter = includingCounter
            ? "拍打次數（\(L10n.count(lifetime)) 次）也會歸零。"
            : "拍打次數（\(L10n.count(lifetime)) 次）會保留。"
        return "所有設定都會回到預設值，" + included + counter + "這個動作無法復原。"
    }
}
