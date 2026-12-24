// IdleSleepAssertion.swift — keeps the Mac from idle-sleeping while Anti-Theft is arming, armed or alarming, so the
// tamper detector keeps listening after the display goes dark ("Lock your Mac. Walk away. It's listening now.").
// kIOPMAssertPreventUserIdleSystemSleep: the display still sleeps on schedule and closing the lid still sleeps
// (only Keep Awake With Lid Closed changes that). The assertion belongs to this process: the kernel drops it when
// Slapper quits or crashes, so nothing is journaled and nothing outlives the app. SLAPPER_SAFE_MODE does not change
// it for the same reason (an automated check holds it for its few seconds of being armed, then exits).
import Foundation
import IOKit.pwr_mgt

@MainActor
public final class IdleSleepAssertion {
    /// The assertion calls (tests use a fake: no power-management call at all).
    public struct Backend {
        /// Creates the assertion; its ID, nil when IOKit refused.
        public var create: (_ name: String) -> UInt32?
        public var release: (_ id: UInt32) -> Void

        public init(create: @escaping (_ name: String) -> UInt32?, release: @escaping (_ id: UInt32) -> Void) {
            self.create = create
            self.release = release
        }

        /// IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep) / IOPMAssertionRelease.
        public static let system = Backend(create: { name in
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                                     IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
            return result == kIOReturnSuccess ? id : nil
        }, release: { id in
            _ = IOPMAssertionRelease(id)
        })
    }

    /// Shown by `pmset -g assertions` next to Slapper's pid (ASCII: pmset prints a non-ASCII name as "").
    public static let assertionName = "Slapper Anti-Theft armed (prevents idle sleep)"

    private let backend: Backend
    public private(set) var assertionID: UInt32?
    /// Decision lines.
    public var log: ((String) -> Void)?

    public init(backend: Backend = .system) {
        self.backend = backend
    }

    public var isHeld: Bool { assertionID != nil }

    /// Holds the assertion (on) or releases it (off); idempotent.
    public func set(_ on: Bool, reason: String) {
        if on, assertionID == nil {
            if let id = backend.create(Self.assertionName) {
                assertionID = id
                log?("idle-sleep assertion on (PreventUserIdleSystemSleep, id \(id); \(reason)): the display may sleep, the Mac does not idle-sleep")
            } else {
                log?("idle-sleep assertion could not be created (\(reason)); the Mac may idle-sleep while armed")
            }
        } else if !on, let id = assertionID {
            backend.release(id)
            assertionID = nil
            log?("idle-sleep assertion off (\(reason))")
        }
    }
}
