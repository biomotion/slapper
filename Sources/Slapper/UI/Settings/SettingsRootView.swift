// SettingsRootView.swift — the Settings window: tabs 一般 / 拍打 / 音效包 / USB / 蓋子 / 充電器 / 防盜 / 暈車輔助 /
// 畫面效果 / 關於 (the menu panel's order: 聲音 → 防盜 → 畫面). Every mode tab starts with the same switch as its
// menu row, shows only that switch and one caption while it is off, and keeps the rest in one collapsed 進階.
// Used by the Settings scene:
//
//     Settings { SettingsRootView(model: model, loginItem: loginItem, cachedAudioBytes: { engine.cachedBytes }) }
//
// 640 pt wide so the ten toolbar tabs fit without an overflow menu.
import AppKit
import SlapCore
import SwiftUI

struct SettingsRootView: View {
    @Bindable var model: SlapperModel
    @Bindable var loginItem: LoginItemController
    /// Decoded-audio cache size for the 關於 tab's diagnostics (SoundEngine.cachedBytes); nil hides the row.
    var cachedAudioBytes: (@MainActor () -> Int)? = nil

    private let navigation = SettingsNavigation.shared

    static let width: CGFloat = 640

    var body: some View {
        TabView(selection: tabBinding) {
            ForEach(SettingsTab.allCases) { tab in
                content(for: tab)
                    .tabItem { Label(tab.title, systemImage: Symbols.resolved(tab.symbol, fallback: "gearshape")) }
                    .tag(tab)
            }
        }
        .frame(width: Self.width)
        .onAppear {
            loginItem.refresh()
            WindowPresenter.didAppear(WindowPresenter.settingsID)
        }
        .onDisappear { WindowPresenter.didClose(WindowPresenter.settingsID) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()     // the user may have approved the login item in System Settings
        }
        .onChange(of: model.learnedRuleDraft?.id) { _, id in
            if id != nil { navigation.tab = .usb }      // learn mode captured a device: its rule editor opens there
        }
    }

    private var tabBinding: Binding<SettingsTab> {
        Binding(get: { navigation.tab }, set: { navigation.tab = $0 })
    }

    @ViewBuilder
    private func content(for tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralSettingsTab(model: model, loginItem: loginItem)
        case .slap: SlapSettingsTab(model: model)
        case .packs: PacksSettingsTab(model: model)
        case .usb: USBSettingsTab(model: model)
        case .lid: LidSettingsTab(model: model)
        case .power: PowerSettingsTab(model: model)
        case .antiTheft: AntiTheftSettingsTab(model: model)
        case .motionCues: MotionCuesSettingsTab(model: model)
        case .lidEffects: LidEffectsSettingsTab(model: model)
        case .about: AboutDebugTab(model: model, cachedAudioBytes: cachedAudioBytes)
        }
    }
}

/// Caption text under a settings row.
struct SettingsCaption: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
