// OnboardingView.swift — the welcome flow: 歡迎 → 開始之前（主音量、光敏性）→ 用途（拍打／防盜／兩者）→
// 拍打測試（即時力道條，偵測到 1 下就通過，可略過；選「防盜」時跳過）→ 完成. Used by a Window scene with id
// `windowID`:
//
//     Window("歡迎使用 Slapper", id: OnboardingView.windowID) { OnboardingView(model: model) }
//         .windowResizability(.contentSize)
//
// Reaching 完成 calls finishOnboarding(intent:) (mode switches + onboardingCompletedVersion = 1), so closing the
// window from there still counts as finished; closing earlier shows the flow again on the next launch. On a re-run
// the intent card is pre-selected from the current switches, so finishing without a new pick changes nothing.
// No permission is requested here (asked later, when a feature that needs it is switched on).
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct OnboardingView: View {
    static let windowID = "onboarding"
    static let windowTitle = "歡迎使用 Slapper"

    @Bindable var model: SlapperModel
    @Environment(\.dismiss) private var dismiss

    // CLT: no @State macro; local state is a State value stored in a `let`.
    /// The reminder page is the second half of OnboardingStep.welcome.
    private let reminderShown = State(initialValue: false)
    /// Intent picked on this run (nil → OnboardingFlow.preselectedIntent: the current switches on a re-run).
    private let pickedIntent = State<OnboardingIntent?>(initialValue: nil)

    private var page: OnboardingPage {
        OnboardingFlow.page(step: model.onboardingStep, reminderShown: reminderShown.wrappedValue)
    }

    private var intent: OnboardingIntent {
        pickedIntent.wrappedValue ?? OnboardingFlow.preselectedIntent(settings: model.settings)
    }

    var body: some View {
        VStack(spacing: 0) {
            ProgressDots(current: page)
                .padding(.top, 18)
            Group {
                switch page {
                case .welcome: welcomePage
                case .reminder: reminderPage
                case .intent: intentPage
                case .slapTest: slapTestPage
                case .done: donePage
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            Divider()
            footer
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
        .frame(width: 560, height: 500)
        .onAppear {
            WindowPresenter.didAppear(Self.windowID)
            if page == .slapTest, !model.slapTest.running { model.startSlapTest() }
        }
        .onDisappear {
            if model.slapTest.running { model.stopSlapTest() }
            WindowPresenter.didClose(Self.windowID)
        }
    }

    // MARK: Pages

    private var welcomePage: some View {
        VStack(spacing: 14) {
            Image(systemName: Symbols.resolved("hand.raised.fill"))
                .font(.system(size: 54))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 6)
            Text("歡迎使用 Slapper").font(.largeTitle.weight(.semibold))
            Text("拍一下 MacBook，它就會叫。")
                .font(.title3)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                FeatureLine(symbol: "hand.tap.fill", title: "越用力越大聲",
                            text: "輕拍小聲抱怨，重擊大聲哀號；選單列會記下你總共拍了幾下。")
                FeatureLine(symbol: "speaker.wave.3.fill", title: "十幾組音效包",
                            text: "語音、動物、金屬、連擊播報員……全部來自開放素材庫，也能匯入自己的聲音。")
                FeatureLine(symbol: "lock.shield.fill", title: "不需要權限、不連網",
                            text: "只讀取內建的動作感測器；之後要用到其他權限的功能，會在你打開時才詢問。")
            }
            .padding(.top, 8)
        }
    }

    private var reminderPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("開始之前").font(.title.weight(.semibold))
            FeatureLine(symbol: "speaker.wave.2.fill", title: "主音量",
                        text: "Slapper 會發出聲音。在辦公室、圖書館或深夜，請先把主音量調小。")
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary).font(.caption)
                Slider(value: volumeBinding, in: SliderSpec.volume)
                    .labelsHidden()
                    .accessibilityLabel("主音量")
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).font(.caption)
                Text(verbatim: L10n.percent(model.settings.general.masterVolume))
                    .monospacedDigit()
                    .frame(width: 40, alignment: .trailing)
            }
            .padding(.leading, 34)
            FeatureLine(symbol: "bolt.fill", title: "光敏性",
                        text: "連擊音效包可以搭配全螢幕閃光。螢幕閃光預設關閉，開啟前會再提醒一次；有光敏性癲癇病史的人請不要開啟。")
            if OnboardingFlow.hasContentWarnings(model.packs) {
                FeatureLine(symbol: "exclamationmark.bubble.fill", title: "內容",
                            text: "有些音效包附有內容提醒，第一次選用時會先問你。")
            }
            FeatureLine(symbol: "hand.raised.fill", title: "輕一點",
                        text: "拍機身側邊或掌托旁就好，不要拍螢幕，也不要用力到傷了自己或電腦。")
        }
    }

    private var intentPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("你想用 Slapper 做什麼？").font(.title.weight(.semibold))
            Text("之後隨時可以在選單列打開或關閉各個模式。")
                .foregroundStyle(.secondary)
            if OnboardingFlow.isRerun(settings: model.settings) {
                Label(Self.rerunNote, systemImage: "arrow.triangle.2.circlepath")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                ForEach(OnboardingIntent.allCases, id: \.self) { option in
                    IntentCard(intent: option, selected: option == intent) {
                        pickedIntent.wrappedValue = option
                    }
                }
            }
            .padding(.top, 6)
            if intent != .slap {
                Label(Self.antiTheftHint(armingDelay: model.settings.antiTheft.armingDelay,
                                         armOnLock: model.settings.antiTheft.armOnLock,
                                         wallpaper: model.settings.antiTheft.swapWallpaper,
                                         raiseVolume: model.settings.antiTheft.overrideSystemVolume),
                      systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var slapTestPage: some View {
        let test = model.slapTest
        let threshold = SensitivityScale.thresholdG(slider: model.settings.slap.sensitivity,
                                                    engine: model.settings.advanced.detectorEngine)
        let fullScale = OnboardingFlow.meterFullScale(threshold: threshold)
        let passed = OnboardingFlow.slapTestPassed(test)
        return VStack(alignment: .leading, spacing: 14) {
            Text("拍打測試").font(.title.weight(.semibold))
            Text("用手掌拍一下 MacBook 的側邊或掌托旁，確認這台電腦感覺得到。")
                .foregroundStyle(.secondary)
            LevelMeter(fraction: OnboardingFlow.meterFraction(test.liveG, fullScale: fullScale),
                       marker: OnboardingFlow.meterFraction(threshold, fullScale: fullScale),
                       height: 16)
                .padding(.top, 4)
            Text("直線是目前的觸發力道。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if passed {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("偵測到了！").font(.title3.weight(.semibold))
                        Text(verbatim: "共 \(test.detectedHits) 下。Slapper 感覺得到你。")
                            .foregroundStyle(.secondary)
                    }
                } else if case .failed = model.live.accel {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("感測器無法啟動").font(.title3.weight(.semibold))
                        Text("讀不到動作感測器。可以先略過，之後在選單列的 ✋ 查看狀態。")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(test.running ? "等你拍一下…" : "準備中…").font(.title3.weight(.semibold))
                        SensorStatusLine(state: model.live.accel, enabled: true)
                            .font(.caption)
                    }
                }
            }
            .padding(.vertical, 6)
            EndLabeledSlider(title: "觸發力道",
                             readout: L10n.sensitivity(OnboardingFlow.nearestPreset(slider: model.settings.slap.sensitivity)),
                             value: sensitivityBinding,
                             range: SliderSpec.sensitivity,
                             leading: "輕輕碰就響",
                             trailing: "用力拍才響")
            Text("拍了沒反應？把「觸發力道」往左調；打字也會響就往右調。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var donePage: some View {
        VStack(spacing: 14) {
            Image(systemName: Symbols.resolved("checkmark.seal.fill"))
                .font(.system(size: 54))
                .foregroundStyle(.green)
                .padding(.top, 10)
            Text("準備好了！").font(.largeTitle.weight(.semibold))
            Text(Self.doneSummary(intent: intent, slapTestPassed: OnboardingFlow.slapTestPassed(model.slapTest)))
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(Self.doneFooter)
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let back = OnboardingFlow.previous(before: page), page != .done {
                Button("返回") { go(back) }
            }
            Spacer()
            switch page {
            case .slapTest:
                if !OnboardingFlow.slapTestPassed(model.slapTest) {
                    Button("略過") { go(.done) }
                }
                Button("下一步") { go(.done) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!OnboardingFlow.slapTestPassed(model.slapTest))
            case .done:
                Button("開始使用") { close() }
                    .keyboardShortcut(.defaultAction)
            default:
                Button("下一步") { if let next = OnboardingFlow.next(after: page, intent: intent) { go(next) } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: Navigation

    private func go(_ target: OnboardingPage) {
        let leaving = page
        if leaving == .slapTest, target != .slapTest, model.slapTest.running { model.stopSlapTest() }
        reminderShown.wrappedValue = target == .reminder
        model.onboardingStep = OnboardingFlow.step(for: target)
        if target == .slapTest, !model.slapTest.running { model.startSlapTest() }
        if target == .done { model.finishOnboarding(intent: intent) }
    }

    private func close() {
        if model.slapTest.running { model.stopSlapTest() }
        dismiss()
    }

    // MARK: Bindings and text

    private var volumeBinding: Binding<Double> {
        Binding(get: { model.settings.general.masterVolume },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.volumeStep, in: SliderSpec.volume)
                    model.update { $0.general.masterVolume = q }
                })
    }

    private var sensitivityBinding: Binding<Double> {
        Binding(get: { model.settings.slap.sensitivity },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.sensitivityStep, in: SliderSpec.sensitivity)
                    model.update { $0.slap.sensitivity = q }
                })
    }

    static func doneSummary(intent: OnboardingIntent, slapTestPassed: Bool) -> String {
        let test = slapTestPassed ? "拍打測試通過。" : "拍打測試略過了，之後拍拍看就知道。"
        switch intent {
        case .slap:
            return test + "拍打模式已打開：拍一下就會出聲。"
        case .antiTheft:
            return "防盜模式已打開：鎖定螢幕後就會開始警戒。拍打模式先關閉，隨時可以在選單列打開。"
        case .both:
            return test + "拍打模式和防盜模式都已打開：鎖定螢幕後就會開始警戒。"
        }
    }

    /// The small print on 完成: where Slapper lives and which modes start off.
    static let doneFooter = "Slapper 在螢幕右上角選單列的 ✋ 裡，每個功能都有自己的開關。USB、蓋子、充電器音效、暈車輔助和畫面效果預設關閉，想用時打開就好。"

    /// The extra line on the intent page when the flow runs again.
    static let rerunNote = "完成時會照你的選擇打開或關閉「拍打模式」和「防盜模式」。"

    /// The intent page's note when Anti-Theft is picked: when it starts, how it stops, and what it changes (only the
    /// options that are on, so the text never promises something switched off).
    static func antiTheftHint(armingDelay: Double, armOnLock: Bool = true, wallpaper: Bool = true,
                              raiseVolume: Bool = true) -> String {
        let wait = armingDelay < 0.5 ? "立刻" : L10n.duration(armingDelay) + "後"
        let start = armOnLock ? "鎖定螢幕（⌃⌘Q）\(wait)開始警戒" : "按選單列 ✋ 裡的「立即開始警戒」就開始警戒"
        var text = start + "：有人移動或打開電腦就響警笛，用 Touch ID 或密碼解鎖就停止。注意：警戒時你自己移動電腦也會響"
        var effects: [String] = []
        if wallpaper { effects.append("鎖定畫面會換成警報圖") }
        if raiseVolume { effects.append("警報時會調大系統音量") }
        switch effects.count {
        case 0: text += "。"
        case 1: text += "；\(effects[0])，可以在「設定 › 防盜」關掉。"
        default: text += "；\(effects.joined(separator: "，"))，這些都可以在「設定 › 防盜」關掉。"
        }
        return text
    }
}

// MARK: - Pieces

private struct ProgressDots: View {
    let current: OnboardingPage

    var body: some View {
        HStack(spacing: 7) {
            ForEach(OnboardingPage.allCases, id: \.self) { p in
                Circle()
                    .fill(p.rawValue <= current.rawValue ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L10n.onboardingProgress(current))
    }
}

private struct FeatureLine: View {
    let symbol: String
    let title: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: Symbols.resolved(symbol, fallback: "circle.fill"))
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct IntentCard: View {
    let intent: OnboardingIntent
    let selected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 8) {
                Image(systemName: Symbols.resolved(symbol, fallback: "circle.fill"))
                    .font(.system(size: 28))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(L10n.intent(intent)).font(.headline)
                Text(L10n.intentDescription(intent))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 130)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.intent(intent))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var symbol: String {
        switch intent {
        case .slap: "hand.raised.fill"
        case .antiTheft: "lock.shield.fill"
        case .both: "sparkles"
        }
    }
}
