// SlapperApp.swift — SwiftUI scenes: the MenuBarExtra (.window style, so sliders work), the onboarding window
// and Settings, all built on the v2 views (UI/) and SlapperModel.
//
// CLT-ONLY CAVEAT: the macOS 27 SDK implements @State/@Entry/#Preview as macros whose plugin ships only
// with Xcode. State lives in @Observable models (AppServices) and views use @Bindable; local view state,
// if ever needed, must be declared as `private let x = State(initialValue: …)`.
// Not @main: main.swift runs the sensor-sentinel and pack-validation checks first, then calls SlapperApp.main().
import AppKit
import SwiftUI

struct SlapperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        let services = AppServices.shared
        MenuBarExtra {
            MenuPanelV2(model: services.model)
        } label: {
            MenuBarLabelHost(model: services.model, controller: services.controller)
        }
        .menuBarExtraStyle(.window)

        // Opened by the controller on a first launch (OnboardingFlow.shouldShow) and from 設定 › 重新顯示歡迎流程.
        Window(OnboardingView.windowTitle, id: OnboardingView.windowID) {
            OnboardingView(model: services.model)
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsRootView(model: services.model, loginItem: services.loginItem,
                             cachedAudioBytes: { services.controller.cachedAudioBytes })
        }
    }
}

/// The menu-bar label (MenuBarLabelV2). It is the first view SwiftUI shows at launch and it has the scene
/// environment, so it hands `openWindow` / `openSettings` to the controller (first-launch onboarding, debug actions).
struct MenuBarLabelHost: View {
    let model: SlapperModel
    let controller: AppController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        MenuBarLabelV2(model: model)
            .onAppear { controller.menuBarLabelAppeared(openWindow: openWindow, openSettings: openSettings) }
    }
}
