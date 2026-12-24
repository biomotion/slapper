// LiveReadOnlyTests.swift — opt-in READ-ONLY checks of the real backends (SLAPSECURITY_LIVE_READ=1): the screen list
// with display UUIDs and each screen's current desktop picture (NSWorkspace.desktopImageURL, read only), the session
// lock state and IOPMrootDomain SleepDisabled. Never sets a wallpaper, never posts a notification, never prompts.
import AppKit
import Foundation
import Testing
@testable import SlapSecurity

@Suite("Live read-only backends (opt-in)",
       .enabled(if: ProcessInfo.processInfo.environment["SLAPSECURITY_LIVE_READ"] == "1", "set SLAPSECURITY_LIVE_READ=1"))
struct LiveReadOnlyTests {
    @MainActor @Test("screens have display UUIDs and readable desktop pictures")
    func screens() throws {
        let backend = WorkspaceDesktopBackend()
        let screens = backend.screens()
        #expect(!screens.isEmpty)
        for s in screens {
            #expect(UUID(uuidString: s.id) != nil, "screen id \(s.id) is not a UUID")
            #expect(s.pixelSize.width >= 320 && s.pixelSize.height >= 320)
            let picture = backend.picture(for: s.id)
            #expect(picture != nil)
            print("live screen \(s.id) \(Int(s.pixelSize.width))x\(Int(s.pixelSize.height)) picture=\(picture != nil ? "readable" : "nil") "
                  + "scaling=\(picture?.scaling.map(String.init) ?? "-") ours=\(picture.map { WallpaperSwapper.isGeneratedAlarmImage($0.url) } ?? false)")
        }
    }

    @MainActor @Test("session lock state and SleepDisabled are readable")
    func session() {
        print("live session locked=\(ScreenLockMonitor.isLockedNow()) sleepDisabled=\(String(describing: AntiTheftController.readSleepDisabled()))")
        #expect(AntiTheftController.readSleepDisabled() != nil)
    }
}
