// SlapperActions.swift — what the Phase C views (防盜 / 暈車輔助 / 畫面效果 tabs, menu panel) ask for beyond plain
// settings changes: the SlapperModel actions that reach the system (arm / disarm, camera and admin prompts,
// screen recording, Motion Cues, Lid Effects preview) and the few AppKit panels the views open themselves
// (System Settings privacy panes, the wallpaper image chooser, Finder).
//
// The views read it from the environment; nothing injected (the app) means `live(model)`, which forwards to the
// model and AppKit. View checks inject a recorder, so pressing a button in a test never prompts for Touch ID, the
// camera, an admin password or Screen Recording, never opens a window and never changes system state.
import AppKit
import SlapCore
import SlapSecurity
import SwiftUI
import UniformTypeIdentifiers

/// A System Settings › Privacy & Security pane.
enum PrivacyPane: String, Equatable, Sendable {
    case screenRecording, camera

    var url: URL? {
        switch self {
        case .screenRecording: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .camera: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
        }
    }
}

struct SlapperActions: Sendable {
    // Anti-Theft (SlapperModel)
    var armAntiTheftNow: @MainActor @Sendable () -> Void
    /// Touch ID / password, then disarm.
    var disarmAntiTheft: @MainActor @Sendable () async -> Void
    /// Camera TCC prompt (only from the 入侵者自拍 switch).
    var requestCameraAccess: @MainActor @Sendable () async -> Void
    /// Admin prompt on → (explicit click after the overheating warning); off never prompts.
    var setKeepAwake: @MainActor @Sendable (Bool) async -> Void
    var repairKeepAwake: @MainActor @Sendable () async -> Void
    var testSiren: @MainActor @Sendable () -> Void
    // Visual (SlapperModel)
    var requestScreenRecording: @MainActor @Sendable () -> Void
    var recenterMotionCues: @MainActor @Sendable () -> Void
    var resetMotionCues: @MainActor @Sendable () -> Void
    var playLidEffectPreview: @MainActor @Sendable () -> Void
    // AppKit panels opened by the views
    var openPrivacySettings: @MainActor @Sendable (PrivacyPane) -> Void
    /// NSOpenPanel for one image file; nil when cancelled.
    var chooseWallpaperImage: @MainActor @Sendable () -> URL?
    /// Opens the intruder photo folder in Finder (its parent when it does not exist yet).
    var revealIntruderPhotos: @MainActor @Sendable () -> Void
    /// 測試拍照: one still (camera allowed); the result lands in model.selfieTest.
    var testSelfie: @MainActor @Sendable () -> Void = {}

    /// The app's actions: the model's Phase C methods and AppKit.
    static func live(_ model: SlapperModel) -> SlapperActions {
        SlapperActions(
            armAntiTheftNow: { model.armAntiTheftNow() },
            disarmAntiTheft: { await model.disarmAntiTheft() },
            requestCameraAccess: { await model.requestCameraAccess() },
            setKeepAwake: { on in await model.setKeepAwake(on) },
            repairKeepAwake: { await model.repairKeepAwake() },
            testSiren: { model.testSiren() },
            requestScreenRecording: { model.requestScreenRecording() },
            recenterMotionCues: { model.recenterMotionCues() },
            resetMotionCues: { model.resetMotionCues() },
            playLidEffectPreview: { model.playLidEffectPreview() },
            openPrivacySettings: { pane in
                switch pane {
                case .screenRecording: model.perform(.openScreenRecordingSettings)
                case .camera: if let url = pane.url { NSWorkspace.shared.open(url) }
                }
            },
            chooseWallpaperImage: { WallpaperImageChooser.run() },
            revealIntruderPhotos: {
                let dir = IntruderCamera.defaultDirectory()
                if FileManager.default.fileExists(atPath: dir.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([dir])
                } else {
                    NSWorkspace.shared.open(dir.deletingLastPathComponent())
                }
            },
            testSelfie: { Task { @MainActor in await model.testSelfie() } })
    }
}

private struct SlapperActionsKey: EnvironmentKey {
    static let defaultValue: SlapperActions? = nil
}

extension EnvironmentValues {
    /// Injected actions (view checks); nil = SlapperActions.live(model).
    var slapperActions: SlapperActions? {
        get { self[SlapperActionsKey.self] }
        set { self[SlapperActionsKey.self] = newValue }
    }
}

/// The alarm-wallpaper image chooser (Settings › 防盜 › 鎖定畫面 › 選擇圖片…).
@MainActor
enum WallpaperImageChooser {
    static func run() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "選擇警戒時的桌布"
        panel.prompt = "使用這張圖片"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}
