// AntiTheftSettingsTab.swift — 防盜. Fixed layout (as every mode tab):
//   1. the 防盜模式 switch and one line; off: only that, plus what turning it on will do. On: the live state with
//      立即開始警戒 / 解除警戒… (alarming: one red banner holding 解除警戒…), the keep-awake repair banner and a warning
//      when no trigger is left on;
//   2. 什麼時候開始警戒 (lock to start, wait before);
//   3. 警報 (siren, inline-confirmed test, system volume, the arm/disarm cues);
//   4. 鎖定畫面 (the real alarm picture as thumbnail, or a custom image);
//   5. 入侵者自拍 (camera permission from the switch, count, interval, iCloud Drive copy);
//   6. 進階, collapsed: 觸發方式 (locked while arming / armed / alarming), the siren's other options and the
//      experimental 闔上蓋子時也不睡眠 (overheating warning first; the admin prompt only after confirming).
// Everything that reaches the system goes through SlapperActions (environment), never directly.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct AntiTheftSettingsTab: View {
    @Bindable var model: SlapperModel
    @Environment(\.slapperActions) private var injected

    // CLT: no @State macro; local state is a State value stored in a `let`.
    private let confirmingSiren = State(initialValue: false)
    private let confirmingKeepAwake = State(initialValue: false)
    private let keepAwakeBusy = State(initialValue: false)
    private let cameraBusy = State(initialValue: false)
    private let disarming = State(initialValue: false)
    private let advancedOpen: State<Bool>
    /// Whether iCloud Drive is set up (nil: not checked); only asked while the iCloud copy switch is on.
    private let iCloudCheck: @MainActor () -> Bool?

    init(model: SlapperModel, advancedExpanded: Bool = false,
         iCloudCheck: @escaping @MainActor () -> Bool? = {
             AntiTheftUILogic.iCloudDriveFound(environment: ProcessInfo.processInfo.environment,
                                               home: FileManager.default.homeDirectoryForCurrentUser)
         }) {
        _model = Bindable(model)
        advancedOpen = State(initialValue: advancedExpanded)
        self.iCloudCheck = iCloudCheck
    }

    private var actions: SlapperActions { injected ?? .live(model) }
    private var at: AntiTheftSettings { model.settings.antiTheft }

    var body: some View {
        Form {
            mainSection
            if at.enabled {
                startSection
                alarmSection
                wallpaperSection
                selfieSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 520)
    }

    // MARK: Texts

    static let mainCaption = "鎖定螢幕後，有人移動、打開你的 Mac 就響警笛；只有你能用 Touch ID 或密碼停止。這是嚇阻用的小工具，不是保全服務。"
    static let armNowCaption = "「立即開始警戒」不用鎖定螢幕；沒有鎖定時要解除，請按「解除警戒…」並用 Touch ID 或密碼確認。"
    static let waitCaption = "等待期間你可以離開，不會觸發到自己。"
    static let idleSleepCaption = "警戒期間 Mac 不會自己睡眠（螢幕照常變暗），比較耗電。闔上蓋子仍會睡眠並停止偵測，除非打開「進階 › 闔上蓋子時也不睡眠」。"
    static let sirenVolumeCaption = "警笛不受主音量影響：主音量調到 0% 時，警報一樣大聲。"
    static let systemVolumeCaption = "警報時把音量調到至少 75% 並取消靜音；結束後一定還原。"
    static let cueCaption = "提示音跟著主音量；警笛不受主音量影響，一定大聲。"
    static let wallpaperRestoreCaption = "解除警戒、關掉防盜或結束 Slapper 時，每個螢幕都會換回原本的桌布。"
    static let selfieCaption = "警報響起時用前鏡頭拍幾張照片，只存在這台 Mac（~/Pictures/Slapper/Intruders）。打開時才詢問相機權限。"
    static let keepAwakeCaption = "打開期間不只警戒時，平常闔上蓋子 Mac 也不會睡眠，放進包包可能過熱。關掉這個選項、關閉防盜或結束 Slapper 就恢復；電量低於 15% 或過熱時也會自動恢復。下次打開 Slapper 時會是關閉的。"
    static let keepAwakeWarning = "實驗性功能，請自行承擔風險。打開期間（不只警戒時）闔上蓋子 Mac 也不會睡眠：放進包包或密閉空間可能過熱，也比較耗電。電量低於 15% 或過熱時會自動恢復睡眠。按下後 macOS 會要求輸入管理員密碼。"

    static func sirenTestWarning(volume: Double, muted: Bool) -> String {
        if muted { return "靜音中，不會真的發出聲音。" }
        return "警笛會用警報音量大聲播放幾秒鐘（不受主音量 \(L10n.percent(volume)) 影響），不會改系統音量。確定周圍的人不會被嚇到嗎？"
    }

    static func wallpaperTitle(_ choice: AntiTheftUILogic.WallpaperChoice) -> String {
        switch choice {
        case .generated, .missing: "預設：Slapper 的警報圖（ALARM ACTIVE · 請勿移動）"
        case .custom(let url): "自訂圖片：\(url.lastPathComponent)"
        }
    }

    /// "10 秒後" / "立刻".
    static func delayPhrase(_ delay: Double) -> String {
        delay < 0.5 ? "立刻" : "\(L10n.duration(delay))後"
    }

    // MARK: 1. Main switch

    private var mainSection: some View {
        let phase = model.live.antiTheft
        return Section {
            Toggle("防盜模式", isOn: AntiTheftSwitch.binding(model, actions: actions, busy: disarming))
            SettingsCaption(Self.mainCaption)
            if !at.enabled {
                SettingsCaption(AntiTheftUILogic.whenOnSummary(at))
            } else if phase == .alarming {
                alarmBanner
            } else {
                LabeledContent("目前狀態") {
                    AntiTheftStatusLine(phase: phase, level: model.live.alarmLevel, settings: at)
                }
                HStack(spacing: 8) {
                    Button("立即開始警戒") { actions.armAntiTheftNow() }
                        .disabled(!AntiTheftUILogic.canArmNow(phase))
                    disarmButton
                    Spacer()
                }
                SettingsCaption(Self.armNowCaption)
            }
            if at.enabled, AntiTheftUILogic.noTriggers(at, lidAvailable: LidUILogic.sensorAvailable(model.live.lid)) {
                Label(AntiTheftUILogic.noTriggersWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.permissions.keepAwakeNeedsRepair {
                repairBanner
            }
        }
    }

    private var disarmButton: some View {
        HStack(spacing: 6) {
            Button("解除警戒…") { disarm() }
                .disabled(!AntiTheftUILogic.canDisarm(model.live.antiTheft) || disarming.wrappedValue)
            if disarming.wrappedValue {
                ProgressView().controlSize(.small)
            }
        }
    }

    /// While alarming: the only status shown, with the way out inside it.
    private var alarmBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: Symbols.resolved("light.beacon.max.fill", fallback: "exclamationmark.triangle.fill"))
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(verbatim: L10n.antiTheftStatus(phase: .alarming, level: model.live.alarmLevel, settings: at))
                .font(.headline)
                .foregroundStyle(.red)
            Spacer()
            disarmButton
        }
        .padding(8)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var repairBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("「闔蓋不睡」沒有正常還原，現在闔上蓋子 Mac 不會睡眠。", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("還原睡眠設定…") { Task { await actions.repairKeepAwake() } }
            SettingsCaption("會要求輸入一次管理員密碼。")
        }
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

    // MARK: 2. 什麼時候開始警戒

    private var startSection: some View {
        Section("什麼時候開始警戒") {
            Toggle("鎖定螢幕時自動開始警戒", isOn: model.binding(\.antiTheft.armOnLock))
            Picker("開始前等待", selection: model.binding(\.antiTheft.armingDelay)) {
                ForEach(AntiTheftUILogic.armingDelayChoices(current: at.armingDelay), id: \.self) { v in
                    Text(verbatim: L10n.duration(v)).tag(v)
                }
            }
            SettingsCaption(Self.waitCaption)
            SettingsCaption(Self.idleSleepCaption)
        }
    }

    // MARK: 3. 警報

    private var alarmSection: some View {
        let builtIn = at.sirenPackID == AntiTheftUILogic.builtInSirenPackID
        return Section("警報") {
            Picker("警笛", selection: model.binding(\.antiTheft.siren)) {
                ForEach(AlarmSiren.allCases, id: \.self) { s in
                    Text(verbatim: L10n.siren(s, builtInPack: builtIn)).tag(s)
                }
            }
            LabeledContent("試聽") {
                Button {
                    confirmingSiren.wrappedValue = true
                } label: {
                    Label("測試警笛…", systemImage: "speaker.wave.3.fill")
                }
                .disabled(confirmingSiren.wrappedValue)
            }
            if confirmingSiren.wrappedValue {
                InlineConfirm(text: Self.sirenTestWarning(volume: model.settings.general.masterVolume, muted: model.muted),
                              confirmTitle: "播放警笛",
                              onCancel: { confirmingSiren.wrappedValue = false },
                              onConfirm: {
                                  confirmingSiren.wrappedValue = false
                                  actions.testSiren()
                              })
            }
            SettingsCaption(Self.sirenVolumeCaption)
            Toggle("警報時調大系統音量", isOn: model.binding(\.antiTheft.overrideSystemVolume))
            SettingsCaption(Self.systemVolumeCaption)
            Toggle("開始／解除警戒時播提示音", isOn: model.binding(\.antiTheft.playArmCues))
            SettingsCaption(Self.cueCaption)
        }
    }

    // MARK: 4. 鎖定畫面

    private var wallpaperSection: some View {
        let choice = AntiTheftUILogic.wallpaper(path: at.customWallpaperPath,
                                                fileExists: { FileManager.default.fileExists(atPath: $0) })
        return Section("鎖定畫面") {
            Toggle("警戒時換成警報桌布", isOn: model.binding(\.antiTheft.swapWallpaper))
            if at.swapWallpaper {
                HStack(alignment: .top, spacing: 14) {
                    WallpaperThumbnail(choice: choice)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: Self.wallpaperTitle(choice))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("選擇圖片…") {
                            if let url = actions.chooseWallpaperImage() {
                                model.update { $0.antiTheft.customWallpaperPath = url.path }
                            }
                        }
                        .controlSize(.small)
                        Button("使用預設圖片") { model.update { $0.antiTheft.customWallpaperPath = nil } }
                            .controlSize(.small)
                            .disabled(choice == .generated)
                    }
                    Spacer(minLength: 0)
                }
                if case .missing(let path) = choice {
                    SettingsCaption("找不到「\(path)」，會改用預設的警報圖片。")
                }
                SettingsCaption(Self.wallpaperRestoreCaption)
            }
        }
    }

    // MARK: 5. 入侵者自拍

    private var selfieSection: some View {
        let camera = model.permissions.camera
        return Section("入侵者自拍") {
            Toggle("入侵者自拍", isOn: selfieBinding)
            SettingsCaption(Self.selfieCaption)
            if at.selfieEnabled {
                LabeledContent("相機") {
                    HStack(spacing: 8) {
                        Text(verbatim: L10n.cameraStatus(camera)).foregroundStyle(camera == .granted ? Color.secondary : Color.orange)
                        if camera == .denied {
                            Button("打開相機設定…") { actions.openPrivacySettings(.camera) }
                                .controlSize(.small)
                        } else if camera != .granted {
                            Button("允許使用相機") { requestCamera() }
                                .controlSize(.small)
                                .disabled(cameraBusy.wrappedValue)
                        }
                    }
                }
                if let warning = AntiTheftUILogic.cameraWarning(selfieEnabled: true, status: camera) {
                    SettingsCaption(warning)
                }
                Stepper(value: model.binding(\.antiTheft.selfieCount), in: SettingsLimits.selfieCount) {
                    LabeledContent("張數") { Text(verbatim: L10n.photoCount(at.selfieCount)).monospacedDigit() }
                }
                Stepper(value: selfieIntervalBinding, in: SettingsLimits.selfieInterval, step: AntiTheftUILogic.selfieIntervalStep) {
                    LabeledContent("間隔") { Text(verbatim: L10n.shortSeconds(at.selfieInterval)).monospacedDigit() }
                }
                Toggle("同時複製到 iCloud 雲碟", isOn: model.binding(\.antiTheft.copySelfiesToICloud))
                if at.copySelfiesToICloud, iCloudCheck() == false {
                    Label(AntiTheftUILogic.iCloudMissingNote, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    SettingsCaption("複製到 iCloud 雲碟的 Slapper／Intruders 資料夾，電腦被拿走也看得到照片。")
                }
                HStack(spacing: 8) {
                    Button("測試拍照") { actions.testSelfie() }
                        .disabled(!AntiTheftUILogic.canTestSelfie(selfieEnabled: at.selfieEnabled, camera: camera,
                                                                  test: model.selfieTest, phase: model.live.antiTheft))
                    if model.selfieTest == .running {
                        ProgressView().controlSize(.small)
                    }
                    Button("在 Finder 中顯示照片") {
                        if case .saved(let url) = model.selfieTest, FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            actions.revealIntruderPhotos()
                        }
                    }
                    Spacer()
                }
                if let text = AntiTheftUILogic.selfieTestText(model.selfieTest) {
                    SettingsCaption(text)
                }
            }
        }
    }

    private var selfieBinding: Binding<Bool> {
        Binding(get: { model.settings.antiTheft.selfieEnabled },
                set: { on in
                    model.update { $0.antiTheft.selfieEnabled = on }
                    if AntiTheftUILogic.shouldRequestCamera(turningOn: on, status: model.permissions.camera) { requestCamera() }
                })
    }

    private var selfieIntervalBinding: Binding<Double> {
        Binding(get: { model.settings.antiTheft.selfieInterval },
                set: { v in
                    let q = SliderMath.quantize(v, step: AntiTheftUILogic.selfieIntervalStep, in: SettingsLimits.selfieInterval)
                    model.update { $0.antiTheft.selfieInterval = q }
                })
    }

    private func requestCamera() {
        cameraBusy.wrappedValue = true
        let flag = cameraBusy
        let act = actions
        Task { @MainActor in
            await act.requestCameraAccess()
            flag.wrappedValue = false
        }
    }

    // MARK: 6. 進階

    /// The collapsed 進階 row; expanded, its three groups follow as their own sections (觸發方式, 警笛, 闔蓋不睡), laid
    /// out like every other settings row.
    @ViewBuilder
    private var advancedSection: some View {
        Section {
            DisclosureGroup("進階", isExpanded: advancedOpen.projectedValue) { EmptyView() }
        }
        if advancedOpen.wrappedValue {
            Section("觸發方式") { triggerRows }
            Section("警笛") { sirenRows }
            Section("闔蓋不睡") { keepAwakeRows }
        }
    }

    private func note(_ text: String) -> some View {
        SettingsCaption(text)
    }

    @ViewBuilder
    private var triggerRows: some View {
        let locked = AntiTheftUILogic.triggersLocked(model.live.antiTheft)
        let lidAvailable = LidUILogic.sensorAvailable(model.live.lid)
        if locked {
            Label(AntiTheftUILogic.triggersLockedNote, systemImage: "lock.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        }
        Toggle("移動電腦時觸發", isOn: model.binding(\.antiTheft.motionTriggers))
            .disabled(locked)
        if at.motionTriggers {
            EndLabeledSlider(title: "靈敏度", readout: L10n.tamperSensitivity(at.sensitivity),
                             value: sensitivityBinding, range: SettingsLimits.unit,
                             leading: "遲鈍", trailing: "很敏感")
                .disabled(locked)
            note("有人移動、抬起或傾斜電腦就觸發。這個靈敏度和拍打的「觸發力道」無關。")
        }
        Toggle("開闔蓋子時觸發", isOn: model.binding(\.antiTheft.lidTriggers))
            .disabled(locked || !lidAvailable)
        note(lidAvailable
                        ? "蓋子角度變化超過 5° 就觸發。"
                        : "這台 Mac 沒有蓋子角度感測器，無法用蓋子觸發。")
        Toggle("拔掉充電器時觸發", isOn: model.binding(\.antiTheft.powerUnplugTriggers))
            .disabled(locked)
        Toggle("插拔 USB 裝置時觸發", isOn: model.binding(\.antiTheft.usbTriggers))
            .disabled(locked)
    }

    private var sensitivityBinding: Binding<Double> {
        Binding(get: { model.settings.antiTheft.sensitivity },
                set: { v in
                    let q = SliderMath.quantize(v, step: AntiTheftUILogic.sensitivityStep, in: SettingsLimits.unit)
                    model.update { $0.antiTheft.sensitivity = q }
                })
    }

    @ViewBuilder
    private var sirenRows: some View {
        let sirenPacks = AntiTheftUILogic.sirenPacks(model.packs, current: at.sirenPackID)
        Toggle("越碰越大聲", isOn: model.binding(\.antiTheft.escalateOnTouch))
        note("警報中每多碰一次（間隔至少 1 秒）就升一級，最多 4 級。")
        Picker("最長警報時間", selection: model.binding(\.antiTheft.maxAlarmSeconds)) {
            ForEach(AntiTheftUILogic.maxAlarmChoices(current: at.maxAlarmSeconds), id: \.self) { v in
                Text(verbatim: L10n.duration(v)).tag(v)
            }
        }
        note("最後一次被碰之後過了這段時間，警笛就會停下、回到警戒中，系統音量也會還原；再被碰會重新響起。")
        if at.siren == .voicePack {
            ModePackPicker(title: "音效包", packID: model.binding(\.antiTheft.sirenVoicePackID),
                           candidates: AntiTheftUILogic.voicePacks(model.packs, current: at.sirenVoicePackID))
            note("把這個音效包裡最激烈的聲音不斷循環當成警笛；等級越高越大聲。")
        } else {
            if sirenPacks.count > 1 {
                ModePackPicker(title: "警笛音效包", packID: model.binding(\.antiTheft.sirenPackID), candidates: sirenPacks)
            }
            if let fallback = AntiTheftUILogic.sirenFallbackNote(siren: at.siren, pack: model.packs.first { $0.id == at.sirenPackID }) {
                note(fallback)
            }
        }
    }

    @ViewBuilder
    private var keepAwakeRows: some View {
        let busy = keepAwakeBusy.wrappedValue
        Toggle("闔上蓋子時也不睡眠（實驗性）", isOn: keepAwakeBinding)
            .disabled(busy || confirmingKeepAwake.wrappedValue
                      || !AntiTheftUILogic.keepAwakeSwitchEnabled(antiTheftEnabled: at.enabled, keepAwakeOn: at.keepAwakeLidClosed))
        if confirmingKeepAwake.wrappedValue {
            InlineConfirm(text: Self.keepAwakeWarning, confirmTitle: "我了解，打開",
                          tint: .red,
                          onCancel: { confirmingKeepAwake.wrappedValue = false },
                          onConfirm: {
                              confirmingKeepAwake.wrappedValue = false
                              setKeepAwake(true)
                          })
        }
        if busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("等待管理員授權…").font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        note(Self.keepAwakeCaption)
        LabeledContent("狀態") {
            Text(verbatim: AntiTheftUILogic.keepAwakeStatus(enabled: at.keepAwakeLidClosed,
                                                            active: model.permissions.keepAwakeActive,
                                                            phase: model.live.antiTheft))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var keepAwakeBinding: Binding<Bool> {
        Binding(get: { model.settings.antiTheft.keepAwakeLidClosed },
                set: { on in
                    if on {
                        confirmingKeepAwake.wrappedValue = true      // warning first; the prompt only after 我了解
                    } else {
                        setKeepAwake(false)
                    }
                })
    }

    private func setKeepAwake(_ on: Bool) {
        keepAwakeBusy.wrappedValue = true
        let flag = keepAwakeBusy
        let act = actions
        Task { @MainActor in
            await act.setKeepAwake(on)
            flag.wrappedValue = false
        }
    }
}
