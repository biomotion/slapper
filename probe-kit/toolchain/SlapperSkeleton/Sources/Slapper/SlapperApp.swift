import AppKit
import Observation
import SlapCore
import SwiftUI

/// App-wide state. Nothing is persisted in the skeleton (no UserDefaults writes),
/// so running the probe leaves no preference files behind.
@MainActor
@Observable
final class AppModel {
    var enabled = true
    var sensitivity = 0.5
    let mapper = IntensityMapper(floor: 0.05, ceiling: 2.0, minimumGain: 0.15)
}

// CLT-ONLY CAVEAT: in the macOS 27 SDK `@State` is an attached macro (SwiftUIMacros.StateMacro).
// The SwiftUIMacros/PreviewsMacros compiler plugins ship only inside Xcode.app, so with Command
// Line Tools `@State`, `@Entry` and `#Preview` fail with "plugin for module 'SwiftUIMacros' not found".
// Workaround used here: declare the `State` DynamicProperty explicitly (no attribute syntax).
// `@Observable`, `@Bindable`, `@Environment`, `@AppStorage`, `@FocusState` and `@Binding` are unaffected.

@main
struct SlapperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = State(initialValue: AppModel())     // == `@State var model = AppModel()`

    var body: some Scene {
        MenuBarExtra("Slapper", systemImage: "hand.raised") {
            MenuContent(model: model.wrappedValue)
        }
        // .menuBarExtraStyle(.window) gives a popover-style panel instead of a menu.

        Settings {
            SettingsView(model: model.wrappedValue)
        }
    }
}

struct MenuContent: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Toggle("Enabled", isOn: $model.enabled)
        Divider()
        Button("Settings…") {
            // An LSUIElement (.accessory) app opens Settings behind other windows unless it activates first.
            NSApp.activate()
            openSettings()
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit Slapper") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    private let showCurve = State(initialValue: false)       // local view state without the @State macro

    var body: some View {
        Form {
            Toggle("Enabled", isOn: $model.enabled)
            Slider(value: $model.sensitivity, in: 0...1) { Text("Sensitivity") }
            Toggle("Show loudness curve", isOn: showCurve.projectedValue)
            if showCurve.wrappedValue {
                ForEach([0.1, 0.25, 0.5, 1.0], id: \.self) { t in
                    LabeledContent(String(format: "t = %.2f", t)) {
                        Text(String(format: "%.3f", IntensityMapper.loudness(t)))
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
