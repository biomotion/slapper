// WindowPresenter.swift — bringing the Settings and onboarding windows to the front from an LSUIElement app.
//
// An accessory app's windows open behind the frontmost app unless the app temporarily becomes a regular app
// and activates first (M1's SettingsWindow trick). With two possible windows (Settings, onboarding) the policy
// goes back to .accessory only when the last one closes. Outside an .app bundle (tests, `swift run`) the
// activation policy is left alone.
import AppKit
import Observation
import SwiftUI

@MainActor
enum WindowPresenter {
    static let settingsID = "settings"

    private static var visible: Set<String> = []
    private static let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"

    /// Opens Settings (optionally on `tab`) in front of other apps.
    static func openSettings(_ openSettings: OpenSettingsAction, tab: SettingsTab? = nil) {
        if let tab { SettingsNavigation.shared.tab = tab }
        willShow(settingsID)
        openSettings()
        bringToFront()
    }

    /// Opens the onboarding window (scene id OnboardingView.windowID) in front of other apps.
    static func openOnboarding(_ openWindow: OpenWindowAction) {
        willShow(OnboardingView.windowID)
        openWindow(id: OnboardingView.windowID)
        bringToFront()
    }

    /// Called from a window's root view .onAppear (covers windows opened by the system or the app delegate).
    static func didAppear(_ id: String) {
        let first = !visible.contains(id)
        willShow(id)
        if first { bringToFront() }
    }

    /// Called from a window's root view .onDisappear.
    static func didClose(_ id: String) {
        visible.remove(id)
        guard isAppBundle, visible.isEmpty else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    private static func willShow(_ id: String) {
        visible.insert(id)
        guard isAppBundle else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    private static func bringToFront() {
        guard isAppBundle else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible && window.canBecomeMain && !(window is NSPanel) {
                    window.makeKeyAndOrderFront(nil)
                    window.orderFrontRegardless()
                }
            }
        }
    }
}

/// The settings tabs, in the menu panel's order (聲音 → 防盜 → 畫面). Raw values are also SLAPPER_DEBUG_ACTIONS
/// "settings=<tab>" names, so they never change.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, slap, packs, usb, lid, power, antiTheft, motionCues, lidEffects, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "一般"
        case .slap: "拍打"
        case .packs: "音效包"
        case .usb: "USB"
        case .lid: "蓋子"
        case .power: "充電器"
        case .antiTheft: "防盜"
        case .motionCues: "暈車輔助"
        case .lidEffects: "畫面效果"
        case .about: "關於"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .slap: "hand.raised.fill"
        case .packs: "speaker.wave.2.fill"
        case .usb: "cable.connector"
        case .lid: "laptopcomputer"
        case .power: "powerplug.fill"
        case .antiTheft: "lock.shield.fill"
        case .motionCues: "car.fill"
        case .lidEffects: "wand.and.stars"
        case .about: "info.circle"
        }
    }
}

/// Selected settings tab, shared so the menu panel (notice buttons) can open Settings on a given tab.
@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var tab: SettingsTab = .general
}
