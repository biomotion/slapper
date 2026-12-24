// SecurityComponents.swift — pieces shared by the Phase C tabs and the menu panel: the anti-theft status line,
// the alarm-wallpaper thumbnail (the real generated picture, scaled down), the Screen Recording permission rows and
// an inline confirmation box (alerts from a menu-bar panel would close it, and inline boxes keep the view checks
// free of real windows).
import AppKit
import ImageIO
import SlapCore
@preconcurrency import SlapSecurity
import SwiftUI

/// "● 警戒中：有人動電腦就會響" with a phase-coloured dot.
struct AntiTheftStatusLine: View {
    let phase: AntiTheftPhase
    let level: Int
    let settings: AntiTheftSettings

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Self.color(phase)).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(verbatim: L10n.antiTheftStatus(phase: phase, level: level, settings: settings))
                .foregroundStyle(phase == .alarming ? Color.red : Color.secondary)
                .lineLimit(2)
        }
    }

    static func color(_ phase: AntiTheftPhase) -> Color {
        switch phase {
        case .disabled: .gray
        case .idle: .blue
        case .arming: .orange
        case .armed: .green
        case .alarming: .red
        }
    }

    static func symbol(_ phase: AntiTheftPhase) -> String {
        switch phase {
        case .disabled, .idle: "lock.shield"
        case .arming: "lock.shield"
        case .armed: "lock.shield.fill"
        case .alarming: "light.beacon.max.fill"
        }
    }
}

/// The generated alarm wallpaper as it really looks: WallpaperSwapper.alarmPreviewPNG (the same drawing as the
/// wallpaper set while armed, at 320 × 200 px), decoded once and kept in ThumbnailCache. The name stays from the
/// time it was a hand-made sketch.
struct AlarmWallpaperSketch: View {
    var body: some View {
        Group {
            if let image = ThumbnailCache.shared.alarmPreview() {
                Image(image, scale: 1, label: Text("預設的警報桌布"))
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color(red: 0.32, green: 0.03, blue: 0.06)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("預設的警報桌布")
    }
}

/// The custom wallpaper's thumbnail (aspect fill), or the sketch when it cannot be read.
struct WallpaperThumbnail: View {
    let choice: AntiTheftUILogic.WallpaperChoice

    var body: some View {
        Group {
            if case .custom(let url) = choice, let image = ThumbnailCache.shared.thumbnail(for: url) {
                Image(image, scale: 1, label: Text("自訂的警報桌布"))
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                AlarmWallpaperSketch()
            }
        }
        .frame(width: 160, height: 100)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1))
    }
}

/// Small downscaled images of user-chosen files (a wallpaper can be a 6K photo; the tab redraws often), keyed by
/// path and modification date. ImageIO thumbnails, never the full image. Also the generated alarm picture's preview
/// (rendered once per process).
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private var images: [String: CGImage] = [:]
    private var alarm: CGImage?

    /// Preview size of the generated alarm wallpaper (2× the 160 × 100 pt thumbnail).
    static let alarmPreviewSize = (width: 320, height: 200)

    /// WallpaperSwapper.alarmPreviewPNG decoded; nil if it cannot be drawn (the thumbnail then shows a plain red).
    func alarmPreview() -> CGImage? {
        if let alarm { return alarm }
        guard let data = try? WallpaperSwapper.alarmPreviewPNG(width: Self.alarmPreviewSize.width,
                                                               height: Self.alarmPreviewSize.height),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        alarm = image
        return image
    }

    func thumbnail(for url: URL, maxPixelSize: Int = 480) -> CGImage? {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?
            .timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(modified)|\(maxPixelSize)"
        if let hit = images[key] { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if images.count > 16 { images.removeAll() }
        images[key] = image
        return image
    }
}

/// The 防盜模式 switch (menu panel and settings). Turning it off while arming, armed or alarming first asks for the
/// owner (解除警戒…: Touch ID / password) — otherwise anyone at an unlocked, armed Mac could just switch it off —
/// and switches the mode off only once the disarm went through.
@MainActor
enum AntiTheftSwitch {
    static func binding(_ model: SlapperModel, actions: SlapperActions, busy: State<Bool>) -> Binding<Bool> {
        Binding(get: { model.settings.antiTheft.enabled },
                set: { on in
                    guard !on, AntiTheftUILogic.canDisarm(model.live.antiTheft) else {
                        model.update { $0.antiTheft.enabled = on }
                        return
                    }
                    guard !busy.wrappedValue else { return }
                    busy.wrappedValue = true
                    Task { @MainActor in
                        await actions.disarmAntiTheft()
                        busy.wrappedValue = false
                        if !AntiTheftUILogic.canDisarm(model.live.antiTheft) {
                            model.update { $0.antiTheft.enabled = false }
                        }
                    }
                })
    }
}

/// Screen Recording rows for a feature that needs it (Lid Effects, Motion Cues Simple). Place inside a Section.
struct ScreenRecordingRows: View {
    let state: PermissionUILogic.State
    let onRequest: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        switch state {
        case .notNeeded:
            EmptyView()
        case .granted:
            LabeledContent("螢幕錄製") {
                Label("已允許", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .ask:
            LabeledContent("螢幕錄製") {
                Button("允許螢幕錄製…", action: onRequest)
            }
            SettingsCaption("需要螢幕錄製權限才能擷取桌面畫面。按下後 macOS 會詢問一次；允許之後，請從選單列 ✋ 按「結束 Slapper」再重新打開才會生效。")
        case .denied:
            LabeledContent("螢幕錄製") {
                Button("打開系統設定…", action: onOpenSettings)
            }
            SettingsCaption("Slapper 沒有螢幕錄製權限。按下方按鈕打開系統設定，在螢幕錄製的項目裡打開 Slapper，再結束並重新打開 Slapper。")
        }
    }
}

/// An inline "are you sure" box: text, 取消 and a confirm button.
struct InlineConfirm: View {
    let text: String
    let confirmTitle: String
    var destructive = false
    var tint: Color = .orange
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(tint)
            }
            .font(.callout)
            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .controlSize(.small)
                Button(confirmTitle, role: destructive ? .destructive : nil, action: onConfirm)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 7).fill(tint.opacity(0.12)))
    }
}
