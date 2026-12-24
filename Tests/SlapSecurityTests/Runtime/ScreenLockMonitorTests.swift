// ScreenLockMonitorTests.swift — lock state from LOCAL notification centers (never the distributed center: tests
// must not post system-wide lock notifications) and an injected session reader. Nothing locks the screen.
import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import SlapSecurity

@MainActor
private final class LockRig {
    let lockCenter = NotificationCenter()
    let workspace = NotificationCenter()
    var sessionLocked = false
    var changes: [Bool] = []
    lazy var monitor: ScreenLockMonitor = {
        let m = ScreenLockMonitor(lockSource: LocalLockNotifications(center: lockCenter), workspaceCenter: workspace,
                                  workspaceQueue: nil, sessionLockedNow: { [unowned self] in self.sessionLocked })
        m.onChange = { [unowned self] in self.changes.append($0) }
        return m
    }()

    func post(_ name: Notification.Name) { lockCenter.post(name: name, object: nil) }
    func postWorkspace(_ name: Notification.Name) { workspace.post(name: name, object: nil) }
}

@Suite("ScreenLockMonitor")
struct ScreenLockMonitorTests {
    @MainActor @Test("initial state comes from the session dictionary")
    func initialState() {
        let rig = LockRig()
        rig.sessionLocked = true
        #expect(rig.monitor.isLocked)
        let rig2 = LockRig()
        #expect(!rig2.monitor.isLocked)
    }

    @MainActor @Test("lock/unlock notifications report only changes")
    func changesOnly() {
        let rig = LockRig()
        rig.monitor.start()
        #expect(rig.monitor.isObserving)
        rig.post(ScreenLockMonitor.lockedNotification)
        rig.post(ScreenLockMonitor.lockedNotification)            // duplicate: no second callback
        rig.post(ScreenLockMonitor.unlockedNotification)
        rig.post(ScreenLockMonitor.unlockedNotification)
        #expect(rig.changes == [true, false])
        rig.post(Notification.Name("com.apple.somethingElse"))
        #expect(rig.changes == [true, false])
    }

    @MainActor @Test("fast user switch counts as locked; becoming active re-reads the session")
    func sessionSwitch() {
        let rig = LockRig()
        rig.monitor.start()
        rig.postWorkspace(NSWorkspace.sessionDidResignActiveNotification)
        #expect(rig.changes == [true] && rig.monitor.isLocked)
        rig.post(ScreenLockMonitor.unlockedNotification)            // still switched away: stays locked
        #expect(rig.changes == [true])
        rig.sessionLocked = true                                    // came back to a locked screen
        rig.postWorkspace(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(rig.changes == [true] && rig.monitor.isLocked)
        rig.post(ScreenLockMonitor.unlockedNotification)
        #expect(rig.changes == [true, false] && !rig.monitor.isLocked)
        rig.postWorkspace(NSWorkspace.sessionDidResignActiveNotification)
        rig.sessionLocked = false
        rig.postWorkspace(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(rig.changes == [true, false, true, false])
    }

    @MainActor @Test("stop() ignores later notifications; start() is idempotent and re-reads silently")
    func startStop() {
        let rig = LockRig()
        rig.monitor.start()
        rig.monitor.start()
        rig.post(ScreenLockMonitor.lockedNotification)
        #expect(rig.changes == [true])                              // one observer, not two
        rig.monitor.stop()
        rig.monitor.stop()
        #expect(!rig.monitor.isObserving)
        rig.post(ScreenLockMonitor.unlockedNotification)
        rig.postWorkspace(NSWorkspace.sessionDidResignActiveNotification)
        #expect(rig.changes == [true] && rig.monitor.isLocked)      // last state stays readable
        rig.sessionLocked = false
        rig.monitor.start()                                         // re-read: unlocked, no callback
        #expect(!rig.monitor.isLocked && rig.changes == [true])
    }

    @MainActor @Test("the debug injector takes the notification path")
    func inject() {
        let rig = LockRig()
        rig.monitor.inject(locked: true)
        rig.monitor.inject(locked: true)
        rig.monitor.inject(locked: false)
        #expect(rig.changes == [true, false])
    }

    @MainActor @Test("session dictionary parsing")
    func parsing() {
        #expect(ScreenLockMonitor.locked(session: ["CGSSessionScreenIsLocked": true]))
        #expect(ScreenLockMonitor.locked(session: ["CGSSessionScreenIsLocked": NSNumber(value: 1), kCGSessionOnConsoleKey as String: true]))
        #expect(ScreenLockMonitor.locked(session: [kCGSessionOnConsoleKey as String: false]))
        #expect(!ScreenLockMonitor.locked(session: [kCGSessionOnConsoleKey as String: true]))
        #expect(!ScreenLockMonitor.locked(session: ["CGSSessionScreenIsLocked": false, kCGSessionOnConsoleKey as String: true]))
        #expect(!ScreenLockMonitor.locked(session: [:]))
        #expect(!ScreenLockMonitor.locked(session: nil))
        _ = ScreenLockMonitor.isLockedNow()                         // read-only session query: must not crash
    }

    @MainActor @Test("notification names")
    func names() {
        #expect(ScreenLockMonitor.lockedNotification.rawValue == "com.apple.screenIsLocked")
        #expect(ScreenLockMonitor.unlockedNotification.rawValue == "com.apple.screenIsUnlocked")
    }
}
