// OwnerAuthenticator.swift — disarming while the screen is UNLOCKED (menu "解除防盜" after "立即啟動防盜"):
// LAContext.evaluatePolicy(.deviceOwnerAuthentication) — Touch ID or the login password. At the lock screen the
// unlock itself is the authentication (ScreenLockMonitor), because LocalAuthentication cannot present there.
//
// A fresh LAContext per call (no reuse of an earlier success). SLAPPER_SAFE_MODE=1 refuses without presenting
// anything, so automated checks never show a system sheet (they inject .ownerAuthenticated instead).
// `biometryAvailable` only asks canEvaluatePolicy (never prompts).
import Foundation
import LocalAuthentication

public enum OwnerAuthenticator {
    /// Shown when the caller passes an empty reason.
    public static let defaultReason = "解除防盜"

    /// True if the owner authenticated. `reason` is shown in the system sheet (Traditional Chinese).
    public static func authenticate(reason: String) async -> Bool {
        await authenticate(reason: reason, evaluator: LAContextEvaluator(), safeMode: SystemChangePolicy.safeMode)
    }

    /// Touch ID available and enrolled (only changes the button label).
    public static var biometryAvailable: Bool { biometryAvailable(evaluator: LAContextEvaluator()) }

    // MARK: - Internal (tests use a fake evaluator; nothing here may reach LocalAuthentication in tests)

    static func authenticate(reason: String, evaluator: OwnerEvaluating, safeMode: Bool) async -> Bool {
        guard !safeMode else { return false }
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard evaluator.canEvaluateOwner() else { return false }
        do {
            return try await evaluator.evaluateOwner(reason: text.isEmpty ? defaultReason : text)
        } catch {
            return false        // cancelled, failed, lockout, no passcode: stays armed
        }
    }

    static func biometryAvailable(evaluator: OwnerEvaluating) -> Bool {
        evaluator.biometryEnrolled()
    }
}

/// The LocalAuthentication calls OwnerAuthenticator makes.
protocol OwnerEvaluating {
    /// canEvaluatePolicy(.deviceOwnerAuthentication) — a login password always counts.
    func canEvaluateOwner() -> Bool
    /// canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics) and a biometry type other than none.
    func biometryEnrolled() -> Bool
    /// evaluatePolicy(.deviceOwnerAuthentication) — presents the system sheet.
    func evaluateOwner(reason: String) async throws -> Bool
}

struct LAContextEvaluator: OwnerEvaluating {
    func canEvaluateOwner() -> Bool {
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    func biometryEnrolled() -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else { return false }
        return context.biometryType != .none
    }

    func evaluateOwner(reason: String) async throws -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }
}
