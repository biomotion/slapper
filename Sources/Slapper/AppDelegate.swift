// AppDelegate.swift — process lifecycle hooks; the work itself lives in AppController.
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var services: AppServices { AppServices.shared }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // As early as possible: a SIGTERM must go through NSApp.terminate → applicationWillTerminate.
        services.controller.installSignalHandlers()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        services.controller.launch()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        services.controller.shutdown(reason: "applicationWillTerminate")
    }

    /// Closing the Settings window must not quit a menu-bar app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the app again while it runs (Finder, `open`, Spotlight) opens Settings: a menu-bar app has no window
    /// to bring back, and doing nothing looks broken. false: AppKit does nothing else.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        services.controller.openSettingsFromReopen()
        return false
    }
}
