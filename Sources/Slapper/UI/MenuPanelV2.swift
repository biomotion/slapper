// MenuPanelV2.swift — the menu-bar item (MenuBarLabelV2) and its panel (MenuPanelV2), written against the
// SlapperModel contract only. Used by the MenuBarExtra scene (.window style, so sliders work):
//
//     MenuBarExtra { MenuPanelV2(model: model) } label: { MenuBarLabelV2(model: model) }
//         .menuBarExtraStyle(.window)
//
// Layout (320 pt wide): header → 聲音 (slap, USB, lid creak, open/close, charger) → 防盜 → 畫面 (Motion Cues,
// Lid Effects) → 主音量 → notices → counters → footer. Every mode row has its own switch and a › link to its
// settings tab; a mode that is on but paused says why in orange ("暫停中：…") instead of silently doing nothing.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

/// Hand icon + model.menuBarText ("✋ 400"; icon only when the text is nil).
struct MenuBarLabelV2: View {
    let model: SlapperModel

    var body: some View {
        let text = model.menuBarText
        HStack(spacing: 3) {
            Image(systemName: Symbols.resolved(model.menuBarSymbol))
            if let text {
                Text(verbatim: text).monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text.map { "Slapper，\($0)" } ?? "Slapper")
    }
}

struct MenuPanelV2: View {
    @Bindable var model: SlapperModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.slapperActions) private var injected

    /// What 結束 Slapper finally calls. A seam for the view checks (pressing it in a test must never quit the test
    /// process); the app always uses NSApp.terminate. A logout / shutdown terminate never goes through here.
    @MainActor static var quitAction: () -> Void = { NSApp.terminate(nil) }
    /// Replaces opening the Settings window (view checks record the tab instead; nil in the app).
    @MainActor static var openSettingsHook: ((SettingsTab?) -> Void)? = nil

    // CLT: no @State macro. 歸零 and 結束 first ask inline (an alert from the menu-bar panel would close it).
    private let confirmingCounterReset = State(initialValue: false)
    private let confirmingQuit = State(initialValue: false)
    private let disarming = State(initialValue: false)

    private var actions: SlapperActions { injected ?? .live(model) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            soundGroup
            antiTheftGroup
            visualGroup
            volume
            if !model.notices.isEmpty {
                notices
            }
            Divider()
            counters
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 320)
        .onDisappear {
            confirmingCounterReset.wrappedValue = false
            confirmingQuit.wrappedValue = false
        }
    }

    // MARK: Header

    private var header: some View {
        let slapOn = model.settings.slap.enabled
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: Symbols.resolved(model.menuBarSymbol))
                .font(.title2)
                .foregroundStyle(slapOn ? Color.accentColor : Color.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Slapper").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(MenuPanelLogic.headerColor(accel: model.live.accel, slapEnabled: slapOn))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(verbatim: MenuPanelLogic.headerStatus(accel: model.live.accel, slapEnabled: slapOn))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .font(.caption)
            }
            Spacer(minLength: 8)
            if model.muted {
                Image(systemName: "speaker.slash.fill")
                    .foregroundStyle(.orange)
                    .help("靜音中：這次啟動不會發出聲音")
                    .accessibilityLabel("靜音中")
            }
        }
    }

    // MARK: Groups

    private func groupTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// 聲音: slap, USB, lid creak + open/close (only with a lid angle sensor), charger.
    private var soundGroup: some View {
        let lidAvailable = LidUILogic.sensorAvailable(model.live.lid)
        return VStack(alignment: .leading, spacing: 7) {
            groupTitle("聲音")
            ModeToggleRow(title: "拍打模式", subtitle: "拍一下 MacBook 就出聲", symbol: "hand.raised.fill",
                          isOn: model.binding(\.slap.enabled), onSettings: { showSettings(.slap) })
            ModeToggleRow(title: "USB 插拔音效", subtitle: "插入、拔除 USB 裝置時出聲", symbol: "cable.connector",
                          isOn: model.binding(\.usb.enabled), onSettings: { showSettings(.usb) })
            if lidAvailable {
                ModeToggleRow(title: "蓋子吱嘎聲", subtitle: "慢慢開闔蓋子時像老木門一樣響", symbol: "door.left.hand.open",
                              isOn: model.binding(\.lid.creakEnabled), onSettings: { showSettings(.lid) })
                ModeToggleRow(title: "開蓋／闔蓋音效",
                              subtitle: MenuPanelLogic.keepingAngleTogether(MenuPanelLogic.lidSubtitle(angle: model.live.lidAngle)),
                              symbol: "laptopcomputer", isOn: model.binding(\.lid.openCloseEnabled),
                              onSettings: { showSettings(.lid) })
            }
            ModeToggleRow(title: "充電器音效", subtitle: "接上、拔掉充電器時出聲", symbol: "powerplug.fill",
                          isOn: model.binding(\.power.enabled), onSettings: { showSettings(.power) })
        }
    }

    /// 防盜: the switch (turning it off while protecting asks for Touch ID / password first), what it will change,
    /// and 立即開始警戒 / 解除警戒….
    private var antiTheftGroup: some View {
        let phase = model.live.antiTheft
        return VStack(alignment: .leading, spacing: 7) {
            groupTitle("防盜")
            ModeToggleRow(title: "防盜模式",
                          subtitle: L10n.antiTheftStatus(phase: phase, level: model.live.alarmLevel,
                                                         settings: model.settings.antiTheft),
                          symbol: AntiTheftStatusLine.symbol(phase),
                          isOn: AntiTheftSwitch.binding(model, actions: actions, busy: disarming),
                          onSettings: { showSettings(.antiTheft) })
            if phase == .idle, let effects = MenuPanelLogic.antiTheftSideEffects(model.settings.antiTheft) {
                Text(verbatim: effects)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 30)
            }
            if AntiTheftUILogic.canArmNow(phase) || AntiTheftUILogic.canDisarm(phase) {
                antiTheftActions
            }
        }
    }

    /// 畫面: Motion Cues, Lid Effects (only with a lid angle sensor), then the USB learn banner.
    private var visualGroup: some View {
        let lidAvailable = LidUILogic.sensorAvailable(model.live.lid)
        let lowPower = model.live.power?.lowPowerMode ?? false
        let cues = MenuPanelLogic.motionCuesRow(model.settings, screenRecording: model.permissions.screenRecording,
                                                lowPowerMode: lowPower, lidClosed: model.live.lidPhase == .closed)
        let effects = MenuPanelLogic.lidEffectsRow(model.settings, screenRecording: model.permissions.screenRecording,
                                                   lowPowerMode: lowPower)
        return VStack(alignment: .leading, spacing: 7) {
            groupTitle("畫面")
            ModeToggleRow(title: "暈車輔助", subtitle: cues.text, symbol: "car.fill",
                          isOn: model.binding(\.motionCues.enabled), onSettings: { showSettings(.motionCues) },
                          subtitleWarning: cues.warning)
            if lidAvailable {
                ModeToggleRow(title: "畫面效果", subtitle: effects.text, symbol: "wand.and.stars",
                              isOn: model.binding(\.lidEffects.enabled), onSettings: { showSettings(.lidEffects) },
                              subtitleWarning: effects.warning)
            }
            if let text = MenuPanelLogic.learnText(learning: model.learnNextUSBDevice, draft: model.learnedRuleDraft) {
                learnBanner(text)
            }
        }
    }

    /// 立即開始警戒 while idle; 解除警戒… (Touch ID / password) while counting down or armed — inside a red banner
    /// during the alarm.
    private var antiTheftActions: some View {
        let phase = model.live.antiTheft
        return HStack(spacing: 6) {
            if phase == .alarming {
                Image(systemName: Symbols.resolved("light.beacon.max.fill", fallback: "exclamationmark.triangle.fill"))
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(verbatim: L10n.antiTheftStatus(phase: phase, level: model.live.alarmLevel, settings: model.settings.antiTheft))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 4)
            if AntiTheftUILogic.canArmNow(phase) {
                Button("立即開始警戒") { actions.armAntiTheftNow() }
                    .controlSize(.small)
            }
            if AntiTheftUILogic.canDisarm(phase) {
                if disarming.wrappedValue { ProgressView().controlSize(.mini) }
                Button("解除警戒…") { disarm() }
                    .controlSize(.small)
                    .disabled(disarming.wrappedValue)
            }
        }
        .padding(.leading, phase == .alarming ? 8 : 30)
        .padding(.vertical, phase == .alarming ? 6 : 0)
        .padding(.trailing, phase == .alarming ? 8 : 0)
        .background(phase == .alarming ? Color.red.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func disarm() {
        disarming.wrappedValue = true
        let flag = disarming
        let act = actions
        Task { @MainActor in
            await act.disarmAntiTheft()
            flag.wrappedValue = false
        }
    }

    /// USB learn mode: waiting for a device (cancel), or a captured device whose rule waits in Settings › USB.
    private func learnBanner(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: Symbols.resolved("dot.radiowaves.left.and.right", fallback: "cable.connector"))
                .foregroundStyle(.blue)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if model.learnedRuleDraft != nil {
                Button("完成設定") { showSettings(.usb) }
                    .controlSize(.small)
            } else {
                Button("取消") { model.learnNextUSBDevice = false }
                    .controlSize(.small)
            }
        }
        .font(.caption)
        .padding(8)
        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private func showSettings(_ tab: SettingsTab?) {
        if let hook = Self.openSettingsHook {
            hook(tab)
            return
        }
        WindowPresenter.openSettings(openSettings, tab: tab)
    }

    // MARK: Volume, notices, counters, footer

    private var volume: some View {
        HStack(spacing: 8) {
            Text("主音量")
            Image(systemName: "speaker.fill").foregroundStyle(.secondary).font(.caption)
                .accessibilityHidden(true)
            Slider(value: volumeBinding, in: SliderSpec.volume)
                .labelsHidden()
                .accessibilityLabel("主音量")
            Text(verbatim: L10n.percent(model.settings.general.masterVolume))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    private var volumeBinding: Binding<Double> {
        Binding(get: { model.settings.general.masterVolume },
                set: { v in
                    let q = SliderMath.quantize(v, step: SliderSpec.volumeStep, in: SliderSpec.volume)
                    model.update { $0.general.masterVolume = q }
                })
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(NoticeStyle.sorted(model.notices)) { notice in
                NoticeBanner(notice: notice) { action in handle(action) }
            }
        }
    }

    private var counters: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("拍打次數")
                Spacer()
                Text(verbatim: L10n.count(model.lifetimeSlaps))
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                    .accessibilityLabel(Text(verbatim: "總計 \(L10n.count(model.lifetimeSlaps)) 次"))
                Button("歸零") { confirmingCounterReset.wrappedValue = true }
                    .controlSize(.small)
                    .disabled(model.lifetimeSlaps == 0 && model.sessionSlaps == 0 || confirmingCounterReset.wrappedValue)
            }
            if confirmingCounterReset.wrappedValue {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: L10n.counterResetQuestion(lifetime: model.lifetimeSlaps))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("取消") { confirmingCounterReset.wrappedValue = false }
                            .controlSize(.small)
                        Button("確定歸零", role: .destructive) {
                            confirmingCounterReset.wrappedValue = false
                            model.resetCount()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
            }
            HStack(alignment: .firstTextBaseline) {
                Text("本次啟動")
                Spacer()
                Text(verbatim: "\(L10n.count(model.sessionSlaps)) 次")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("最近一次")
                Spacer()
                Text(verbatim: L10n.impact(model.live.lastImpact))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let reject = model.live.lastReject, reject.date > (model.live.lastImpact?.date ?? .distantPast) {
                Text(verbatim: L10n.reject(reject))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.live.comboCount > 1 {
                Text(verbatim: model.live.comboTier > 0
                     ? "連擊 \(model.live.comboCount)（第 \(model.live.comboTier) 階）"
                     : "連擊 \(model.live.comboCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.previewSlapPack(id: model.settings.slap.packID)
                } label: {
                    Label("測試音效", systemImage: "play.fill")
                }
                .help(model.muted ? "靜音中，不會發出聲音" : "用目前的音效包播放一次")
                Spacer(minLength: 4)
                Button("設定…") { showSettings(nil) }
                    .keyboardShortcut(",")
                Button("結束 Slapper") { quit() }
                    .keyboardShortcut("q")
            }
            if confirmingQuit.wrappedValue && model.antiTheftProtecting {
                InlineConfirm(text: MenuPanelLogic.quitWhileProtectingQuestion, confirmTitle: "結束並解除警戒",
                              onCancel: { confirmingQuit.wrappedValue = false },
                              onConfirm: {
                                  confirmingQuit.wrappedValue = false
                                  Self.quitAction()
                              })
            }
        }
    }

    /// 結束 Slapper / ⌘Q: while Anti-Theft counts down, is armed or alarming, quitting would also disarm it, so ask
    /// inline first. Otherwise quit right away.
    private func quit() {
        if model.antiTheftProtecting {
            confirmingQuit.wrappedValue = true
        } else {
            Self.quitAction()
        }
    }

    private func handle(_ action: NoticeAction) {
        switch action {
        case .showPacksSettings:
            showSettings(.packs)
            model.perform(action)
        case .showAntiTheftSettings:
            showSettings(.antiTheft)
            model.perform(action)
        case .repairKeepAwake:
            let act = actions
            Task { @MainActor in await act.repairKeepAwake() }       // admin prompt (the user clicked)
        case .openScreenRecordingSettings:
            actions.openPrivacySettings(.screenRecording)
        default:
            model.perform(action)
        }
    }
}

/// A mode switch row in the menu panel: symbol, title, subtitle, optional settings link, switch.
struct ModeToggleRow: View {
    let title: String
    let subtitle: String
    let symbol: String
    @Binding var isOn: Bool
    /// Opens the mode's settings tab (a small chevron button before the switch); nil hides it.
    var onSettings: (() -> Void)? = nil
    /// The mode is on but paused (or blocked): the subtitle is the reason, in orange. The switch still shows on.
    var subtitleWarning: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Symbols.resolved(symbol))
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(subtitleWarning ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(MenuPanelLogic.plain(subtitle))
            }
            Spacer(minLength: 8)
            if let onSettings {
                Button(action: onSettings) {
                    Image(systemName: "chevron.right.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("打開\(title)的設定")
                .accessibilityLabel("\(title)設定")
            }
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }
}

/// Menu-panel texts that depend on live state.
enum MenuPanelLogic {
    /// A row subtitle, and whether it is a pause / blocked reason (shown in orange).
    struct RowSubtitle: Equatable {
        var text: String
        var warning: Bool = false
    }

    /// The header's status line: what Slapper is doing right now, in plain words.
    static func headerStatus(accel: AccelState, slapEnabled: Bool) -> String {
        guard slapEnabled else { return "拍打模式已關閉" }
        switch accel {
        case .streaming: return "正在偵測拍打"
        case .starting: return "感測器啟動中…"
        case .stalled: return "感測器沒有回應，重新喚醒中…"
        case .failed: return "讀不到動作感測器"
        case .stopped: return "感測器已關閉"
        }
    }

    /// The colour of the header's status dot.
    static func headerColor(accel: AccelState, slapEnabled: Bool) -> Color {
        guard slapEnabled else { return .gray }
        switch accel {
        case .streaming: return .green
        case .starting, .stalled: return .orange
        case .failed: return .red
        case .stopped: return .gray
        }
    }

    /// The confirmation shown when 結束 Slapper is pressed while Anti-Theft protects the Mac.
    static let quitWhileProtectingQuestion = "防盜正在警戒。結束 Slapper 會同時解除警戒，確定要結束嗎？"

    /// What Anti-Theft will change once it arms or alarms, only the options that are on ("警戒時會換成警報桌布、
    /// 警報時會調大音量"); nil when neither is on.
    static func antiTheftSideEffects(_ a: AntiTheftSettings) -> String? {
        var parts: [String] = []
        if a.swapWallpaper { parts.append("警戒時會換成警報桌布") }
        if a.overrideSystemVolume { parts.append("警報時會調大音量") }
        return parts.isEmpty ? nil : parts.joined(separator: "、")
    }

    /// "打開、闔上蓋子時各響一聲 · 目前 104°".
    static func lidSubtitle(angle: Double?) -> String {
        "打開、闔上蓋子時各響一聲" + (angle.map { " · 目前 \(L10n.degrees($0))" } ?? "")
    }

    /// For display: "目前 104°" never splits across lines (word joiner inside 目前, no-break space before the number), so
    /// a 320 pt row wraps after "·" instead of leaving "104°" alone on the second line.
    static func keepingAngleTogether(_ s: String) -> String {
        s.replacingOccurrences(of: "目前 ", with: "目\u{2060}前\u{00A0}")
    }

    /// The text without the display-only joiners (what VoiceOver reads).
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    /// "螢幕兩側的圓點跟著車子動", with the look while on.
    static func motionCuesSubtitle(_ s: SlapperSettings) -> String {
        let base = "螢幕兩側的圓點跟著車子動"
        return s.motionCues.enabled ? base + " · " + L10n.motionCueLook(s.motionCues.look) : base
    }

    /// As above, or why the dots do not show although the switch is on.
    static func motionCuesSubtitle(_ s: SlapperSettings, screenRecording: PermissionStatus,
                                   lowPowerMode: Bool = false, lidClosed: Bool = false) -> String {
        motionCuesRow(s, screenRecording: screenRecording, lowPowerMode: lowPowerMode, lidClosed: lidClosed).text
    }

    /// The 暈車輔助 row: the look while on; "暫停中：蓋子闔著" / "暫停中：低耗電模式" / "需要螢幕錄製權限" (orange) when
    /// it is on but cannot show anything (the same order as the tab's pausedNote).
    static func motionCuesRow(_ s: SlapperSettings, screenRecording: PermissionStatus,
                              lowPowerMode: Bool = false, lidClosed: Bool = false) -> RowSubtitle {
        let m = s.motionCues
        guard m.enabled else { return RowSubtitle(text: motionCuesSubtitle(s)) }
        if lidClosed { return RowSubtitle(text: "暫停中：蓋子闔著", warning: true) }
        if lowPowerMode && !m.runInLowPowerMode { return RowSubtitle(text: "暫停中：低耗電模式", warning: true) }
        if MotionCuesUILogic.simpleBlocked(m, screenRecording: screenRecording) {
            return RowSubtitle(text: "需要螢幕錄製權限", warning: true)
        }
        return RowSubtitle(text: motionCuesSubtitle(s))
    }

    /// "闔上蓋子時桌面往後倒 · 流動"; why it does not show when paused or Screen Recording is missing.
    static func lidEffectsSubtitle(_ s: SlapperSettings, screenRecording: PermissionStatus,
                                   lowPowerMode: Bool = false) -> String {
        lidEffectsRow(s, screenRecording: screenRecording, lowPowerMode: lowPowerMode).text
    }

    /// The 畫面效果 row. On but paused (orange): an old stored "無" style, Motion Cues on, Low Power Mode (unless
    /// it runs in Low Power Mode) or Screen Recording missing.
    static func lidEffectsRow(_ s: SlapperSettings, screenRecording: PermissionStatus,
                              lowPowerMode: Bool = false) -> RowSubtitle {
        let fx = s.lidEffects
        guard fx.enabled else { return RowSubtitle(text: "闔上蓋子時桌面跟著往後倒") }
        if fx.style == .none { return RowSubtitle(text: "暫停中：還沒有選樣式", warning: true) }
        if s.motionCues.enabled { return RowSubtitle(text: "暫停中：暈車輔助開著", warning: true) }
        if lowPowerMode && !fx.runInLowPowerMode { return RowSubtitle(text: "暫停中：低耗電模式", warning: true) }
        if PermissionUILogic.screenRecording(needed: true, status: screenRecording) != .granted {
            return RowSubtitle(text: "需要螢幕錄製權限", warning: true)
        }
        return RowSubtitle(text: "闔上蓋子時桌面往後倒 · " + L10n.lidEffectStyle(fx.style))
    }

    /// The learn-mode banner text, nil when learn mode is idle.
    static func learnText(learning: Bool, draft: USBDeviceRule?) -> String? {
        if let draft { return "已偵測到「\(USBRuleLogic.displayName(draft))」，到 USB 設定確認規則。" }
        return learning ? "學習中：請插入要設定的 USB 裝置。" : nil
    }
}
