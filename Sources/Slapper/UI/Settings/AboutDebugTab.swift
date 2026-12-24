// AboutDebugTab.swift — 關於: version, what Slapper does, the log folder; 狀態: sensor, lid angle sensor, camera,
// Screen Recording, 闔蓋不睡; 診斷資訊（開發用） (collapsed): bundle ID, why the sensor runs, sampling and stream
// statistics, detector, lid / USB / power / anti-theft state, packs, decoded-audio cache, output, log file and the
// emergency sensor instructions.
import AppKit
import SlapCore
@preconcurrency import SlapHardware
import SwiftUI

struct AboutDebugTab: View {
    let model: SlapperModel
    var cachedAudioBytes: (@MainActor () -> Int)? = nil

    // CLT: no @State macro; local state is a State value stored in a `let`.
    /// Bumped by "重新整理" so the (non-observable) cache size is read again.
    private let refreshTick = State(initialValue: 0)
    private let diagnosticsOpen: State<Bool>

    init(model: SlapperModel, cachedAudioBytes: (@MainActor () -> Int)? = nil, advancedExpanded: Bool = false) {
        self.model = model
        self.cachedAudioBytes = cachedAudioBytes
        diagnosticsOpen = State(initialValue: advancedExpanded)
    }

    static let introText = "拍一下 MacBook 就出聲，另外還有 USB、蓋子、充電器音效、防盜、暈車輔助和畫面效果。音效全部來自開放素材庫（出處見各音效包的 CREDITS.md），不連網、不收集資料。"

    var body: some View {
        Form {
            Section("關於") {
                LabeledContent("版本") { Text(L10n.versionString) }
                SettingsCaption(Self.introText)
                HStack {
                    Button("打開記錄檔資料夾") { model.perform(.openLogFolder) }
                    Spacer()
                }
            }
            Section("狀態") {
                LabeledContent("感測器") {
                    SensorStatusLine(state: model.live.accel, enabled: model.settings.slap.enabled, showPrefix: false)
                }
                LabeledContent("蓋子角度感測器") {
                    Text(verbatim: L10n.lidService(model.live.lid)).multilineTextAlignment(.trailing)
                }
                LabeledContent("相機") { Text(verbatim: Self.permissionText(model.permissions.camera)) }
                LabeledContent("螢幕錄製") { Text(verbatim: Self.permissionText(model.permissions.screenRecording)) }
                LabeledContent("闔蓋不睡") { Text(verbatim: Self.keepAwakeText(model.permissions)) }
            }
            Section {
                DisclosureGroup("診斷資訊（開發用）", isExpanded: diagnosticsOpen.projectedValue) { EmptyView() }
                if diagnosticsOpen.wrappedValue {
                    diagnostics
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 460)
    }

    @ViewBuilder
    private var diagnostics: some View {
        LabeledContent("Bundle ID") { Text(Bundle.main.bundleIdentifier ?? "—").textSelection(.enabled) }
        LabeledContent("啟動原因") {
            Text(verbatim: model.live.accelReasons.isEmpty ? "—" : model.live.accelReasons.joined(separator: "、"))
                .multilineTextAlignment(.trailing)
        }
        LabeledContent("設定取樣間隔") {
            Text(verbatim: Self.intervalText(model.settings.advanced.reportIntervalUS)).monospacedDigit()
        }
        LabeledContent("實測取樣率") {
            Text(verbatim: model.stats.rateHz > 0 ? String(format: "%.1f Hz", model.stats.rateHz) : "—").monospacedDigit()
        }
        LabeledContent("已收樣本") { Text(verbatim: L10n.count(model.stats.samples)).monospacedDigit() }
        LabeledContent("漏失筆數") { Text(verbatim: L10n.count(model.stats.drops)).monospacedDigit() }
        LabeledContent("資料中斷") { Text(verbatim: "\(L10n.count(model.stats.gaps)) 次").monospacedDigit() }
        LabeledContent("偵測方式") { Text(L10n.detectorEngine(model.settings.advanced.detectorEngine)) }
        LabeledContent("目前角度") {
            Text(verbatim: Self.lidText(angle: model.live.lidAngle, phase: model.live.lidPhase)).monospacedDigit()
        }
        LabeledContent("USB 規則") {
            Text(verbatim: "\(model.settings.usb.rules.count) 條 · 這次啟動插拔過 \(USBDeviceLogic.recentRows(model.recentUSBDevices, limit: .max).count) 個裝置")
                .monospacedDigit()
        }
        LabeledContent("電源") {
            Text(verbatim: L10n.powerStatus(model.live.power)).multilineTextAlignment(.trailing)
        }
        LabeledContent("防盜") {
            Text(verbatim: Self.antiTheftText(phase: model.live.antiTheft, level: model.live.alarmLevel))
        }
        LabeledContent("音效包") {
            Text(verbatim: "\(model.packs.count) 個（\(model.packIssues.count) 個無法載入）").monospacedDigit()
        }
        if let cachedAudioBytes {
            LabeledContent("已解碼的音效快取") {
                HStack {
                    Text(verbatim: cacheText(cachedAudioBytes)).monospacedDigit()
                    Button("重新整理") { refreshTick.wrappedValue += 1 }
                        .controlSize(.small)
                }
            }
        }
        LabeledContent("輸出") {
            Text(verbatim: model.muted ? "靜音中" : "主音量 \(L10n.percent(model.settings.general.masterVolume))")
        }
        LabeledContent("記錄檔") {
            Text(model.logFileURL.path)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .multilineTextAlignment(.trailing)
        }
        SettingsCaption("記錄檔只有判斷結果（力道、等級、略過原因），不含原始感測器資料。")
        Text("緊急關閉感測器：先在選單關閉「拍打模式」或結束 Slapper。只有在 Slapper 已結束、make hwcheck ARGS=status 仍顯示感測器在運作時，才到專案資料夾執行 make hwcheck ARGS=stop（Slapper 執行中這樣做的話，看門狗約 3 秒後會再把感測器喚醒）。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func cacheText(_ read: @MainActor () -> Int) -> String {
        _ = refreshTick.wrappedValue        // re-read when "重新整理" is pressed
        return L10n.bytes(read())
    }

    /// "104°（開著）", "—" when unknown.
    static func lidText(angle: Double?, phase: LidPhase?) -> String {
        guard let angle else { return "—" }
        return L10n.degrees(angle) + (phase.map { "（\(L10n.lidPhase($0))）" } ?? "")
    }

    /// "警戒中", "警報中（第 2 級）".
    static func antiTheftText(phase: AntiTheftPhase, level: Int) -> String {
        L10n.antiTheftPhase(phase) + (phase == .alarming && level > 0 ? "（第 \(level) 級）" : "")
    }

    static func keepAwakeText(_ p: PermissionsState) -> String {
        if p.keepAwakeNeedsRepair { return "需要還原睡眠設定" }
        return p.keepAwakeActive ? "生效中" : "未生效"
    }

    static func permissionText(_ p: PermissionStatus) -> String {
        switch p {
        case .notNeeded: "目前不需要"
        case .unknown: "尚未詢問"
        case .granted: "已允許"
        case .denied: "未允許"
        }
    }

    /// "1250 µs（800 Hz）"; non-positive intervals print without a rate.
    static func intervalText(_ us: Int) -> String {
        guard us > 0 else { return "\(us) µs" }
        return "\(us) µs（\(Int((1_000_000 / Double(us)).rounded())) Hz）"
    }
}
