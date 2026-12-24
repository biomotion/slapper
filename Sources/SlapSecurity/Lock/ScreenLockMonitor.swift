// ScreenLockMonitor.swift — screen lock/unlock.
//
// DistributedNotificationCenter "com.apple.screenIsLocked" / "com.apple.screenIsUnlocked" (no TCC), registered
// with .deliverImmediately: AppKit suspends distributed delivery while an app is inactive, and a menu-bar app is
// almost never active, so coalesced delivery would arm only when the user next clicks the menu. Initial state from
// CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"] (plus kCGSessionOnConsoleKey == false). Also session
// resign/become active (NSWorkspace.sessionDidResignActive: fast user switch counts as locked; becoming active
// re-reads the session dictionary). `isLocked` = screen locked OR session inactive; `onChange` fires on the main
// actor only when that combined value changes.
//
// Automated checks never lock the screen: SLAPPER_DEBUG_EVENTS lock/unlock go through `inject(locked:)`, which
// takes the same path as a real notification.
import AppKit
import CoreGraphics
import Foundation

@MainActor
public final class ScreenLockMonitor {
    public static let lockedNotification = Notification.Name("com.apple.screenIsLocked")
    public static let unlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    /// Raw inputs of the combined state.
    enum Signal: Equatable {
        case screenLocked, screenUnlocked, sessionResigned, sessionBecameActive
    }

    private let lockSource: LockNotificationSource
    private let workspaceCenter: NotificationCenter
    private let workspaceQueue: OperationQueue?
    private let sessionLockedNow: () -> Bool
    private var lockToken: AnyObject?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenLocked: Bool
    private var sessionInactive = false
    private var handler: ((Bool) -> Void)?

    public convenience init() {
        self.init(lockSource: DistributedLockNotifications(), workspaceCenter: NSWorkspace.shared.notificationCenter,
                  workspaceQueue: .main, sessionLockedNow: ScreenLockMonitor.isLockedNow)
    }

    /// `workspaceQueue` nil delivers on the posting thread (tests post on the main actor).
    init(lockSource: LockNotificationSource, workspaceCenter: NotificationCenter, workspaceQueue: OperationQueue?,
         sessionLockedNow: @escaping () -> Bool) {
        self.lockSource = lockSource
        self.workspaceCenter = workspaceCenter
        self.workspaceQueue = workspaceQueue
        self.sessionLockedNow = sessionLockedNow
        screenLocked = sessionLockedNow()
    }

    /// true = locked. Called on the main actor, only on changes.
    public var onChange: ((Bool) -> Void)? {
        get { handler }
        set { handler = newValue }
    }

    /// Starts observing (idempotent). Re-reads the session state without calling `onChange`: read `isLocked`
    /// after `start()` for the initial value.
    public func start() {
        guard lockToken == nil else { return }
        screenLocked = sessionLockedNow()
        lockToken = lockSource.observe([Self.lockedNotification, Self.unlockedNotification]) { [weak self] name in
            guard let self else { return }
            self.receive(name == Self.lockedNotification ? .screenLocked : .screenUnlocked)
        }
        let pairs: [(Notification.Name, Signal)] = [(NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
                                                    (NSWorkspace.sessionDidBecomeActiveNotification, .sessionBecameActive)]
        workspaceObservers = pairs.map { name, signal in
            workspaceCenter.addObserver(forName: name, object: nil, queue: workspaceQueue) { [weak self] _ in
                MainActor.assumeIsolated { self?.receive(signal) }
            }
        }
    }

    /// Stops observing (idempotent). The last state stays readable.
    public func stop() {
        if let lockToken { lockSource.remove(lockToken) }
        lockToken = nil
        workspaceObservers.forEach { workspaceCenter.removeObserver($0) }
        workspaceObservers = []
    }

    public var isLocked: Bool { screenLocked || sessionInactive }

    public var isObserving: Bool { lockToken != nil }

    /// Debug injector (SLAPPER_DEBUG_EVENTS lock / unlock): the same path as a real lock notification.
    public func inject(locked: Bool) {
        receive(locked ? .screenLocked : .screenUnlocked)
    }

    /// CGSSessionScreenIsLocked right now.
    public static func isLockedNow() -> Bool {
        locked(session: CGSessionCopyCurrentDictionary() as? [String: Any])
    }

    /// Pure: locked if CGSSessionScreenIsLocked is true, or the session is not on the console (fast user switch).
    static func locked(session: [String: Any]?) -> Bool {
        guard let session else { return false }
        if bool(session["CGSSessionScreenIsLocked"]) == true { return true }
        if bool(session[kCGSessionOnConsoleKey as String]) == false { return true }
        return false
    }

    func receive(_ signal: Signal) {
        let before = isLocked
        switch signal {
        case .screenLocked: screenLocked = true
        case .screenUnlocked: screenLocked = false
        case .sessionResigned: sessionInactive = true
        case .sessionBecameActive:
            sessionInactive = false
            screenLocked = sessionLockedNow()
        }
        if isLocked != before { handler?(isLocked) }
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }
}

// MARK: - Notification sources

/// Where lock/unlock notifications come from (the distributed center in production, a local center in tests:
/// tests never post system-wide notifications).
@MainActor
protocol LockNotificationSource: AnyObject {
    func observe(_ names: [Notification.Name], _ handler: @escaping @MainActor (Notification.Name) -> Void) -> AnyObject
    func remove(_ token: AnyObject)
}

/// DistributedNotificationCenter with .deliverImmediately (selector-based: the block API has no suspension
/// behaviour parameter).
@MainActor
final class DistributedLockNotifications: LockNotificationSource {
    private final class Target: NSObject {
        let handler: @MainActor (Notification.Name) -> Void
        init(_ handler: @escaping @MainActor (Notification.Name) -> Void) { self.handler = handler }

        @objc func received(_ note: Notification) {
            let name = note.name
            if Thread.isMainThread {
                MainActor.assumeIsolated { handler(name) }
            } else {
                DispatchQueue.main.async { [handler] in MainActor.assumeIsolated { handler(name) } }
            }
        }
    }

    private let center = DistributedNotificationCenter.default()

    func observe(_ names: [Notification.Name], _ handler: @escaping @MainActor (Notification.Name) -> Void) -> AnyObject {
        let target = Target(handler)
        for name in names {
            center.addObserver(target, selector: #selector(Target.received(_:)), name: name, object: nil,
                               suspensionBehavior: .deliverImmediately)
        }
        return target
    }

    func remove(_ token: AnyObject) {
        center.removeObserver(token)
    }
}

/// A plain NotificationCenter (tests).
@MainActor
final class LocalLockNotifications: LockNotificationSource {
    let center: NotificationCenter
    init(center: NotificationCenter = NotificationCenter()) { self.center = center }

    func observe(_ names: [Notification.Name], _ handler: @escaping @MainActor (Notification.Name) -> Void) -> AnyObject {
        let tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { note in
                let posted = note.name
                MainActor.assumeIsolated { handler(posted) }
            }
        }
        return tokens as NSArray
    }

    func remove(_ token: AnyObject) {
        (token as? NSArray)?.forEach { center.removeObserver($0) }
    }
}
