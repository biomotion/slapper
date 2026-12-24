// LoginItemController.swift — "登入時自動打開" via SMAppService.mainApp.
//
// register()/unregister() are called ONLY from the user's toggle in Settings; everything else just
// queries the status. notFound (never registered, e.g. an ad-hoc build outside Applications) and
// notRegistered both mean "off".
//
// The switch can be turned ON only from an installed copy (/Applications or ~/Applications, what `make setup`
// produces): a login item registered from a build folder would launch a stale copy later. A copy that is
// already on can always be turned off, wherever it runs.
import AppKit
import Observation
import ServiceManagement

@MainActor
@Observable
final class LoginItemController {
    enum State: Equatable {
        case enabled, requiresApproval, off
    }

    private(set) var state: State = .off
    private(set) var lastError: String?
    /// SMAppService needs a signed .app bundle; a bare `swift run` binary has none.
    let isAvailable: Bool
    /// The bundle lives in /Applications or ~/Applications.
    let isInstalledLocation: Bool
    /// False for the offline controller used by view checks: no SMAppService call of any kind.
    @ObservationIgnored private let live: Bool

    init() {
        let url = Bundle.main.bundleURL
        isAvailable = url.pathExtension == "app"
        isInstalledLocation = Self.isInstalled(url, home: FileManager.default.homeDirectoryForCurrentUser)
        live = true
        refresh()
    }

    /// View checks only: a controller that never talks to SMAppService (no status query, no register or
    /// unregister); the switch just flips `state`.
    init(offlineBundleURL url: URL, state: State, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        isAvailable = url.pathExtension == "app"
        isInstalledLocation = Self.isInstalled(url, home: home)
        live = false
        self.state = state
    }

    /// True when `bundleURL` is a .app somewhere under /Applications or ~/Applications.
    nonisolated static func isInstalled(_ bundleURL: URL, home: URL) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        let path = bundleURL.standardizedFileURL.path
        let roots = ["/Applications", home.appendingPathComponent("Applications").standardizedFileURL.path]
        return roots.contains { path.hasPrefix($0 + "/") }
    }

    func refresh() {
        guard live else { return }
        guard isAvailable else { state = .off; return }
        switch SMAppService.mainApp.status {
        case .enabled: state = .enabled
        case .requiresApproval: state = .requiresApproval
        case .notRegistered, .notFound: state = .off
        @unknown default: state = .off
        }
    }

    /// Bound to the Settings toggle (user action only).
    var isOn: Bool {
        get { state == .enabled || state == .requiresApproval }
        set { setEnabled(newValue) }
    }

    /// The switch may be turned on only from an installed .app.
    var canTurnOn: Bool { isAvailable && isInstalledLocation }

    /// The switch is usable: it can be turned on, or it is on (so it can always be turned off).
    var switchEnabled: Bool { canTurnOn || isOn }

    var statusText: String {
        switch state {
        case .enabled: return "登入 Mac 時會自動打開 Slapper。"
        case .requiresApproval: return "等待允許：請到「系統設定」的「登入項目」允許 Slapper。"
        case .off:
            return canTurnOn ? "打開後，登入 Mac 時會自動打開 Slapper。"
                             : "請先用 make setup 安裝，再從「應用程式」資料夾打開 Slapper，才能使用這個選項。"
        }
    }

    func openSystemSettings() {
        guard live else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    private func setEnabled(_ on: Bool) {
        guard on != isOn, !on || canTurnOn else { return }
        guard live else {
            state = on ? .enabled : .off
            return
        }
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            lastError = nil
            appLog.log("login item \(on ? "register" : "unregister") ok")
        } catch {
            lastError = (on ? "無法加入登入項目：" : "無法移除登入項目：") + error.localizedDescription
            appLog.log("login item \(on ? "register" : "unregister") failed: \(error)")
        }
        refresh()
        appLog.log("login item status: \(state)")
    }
}
