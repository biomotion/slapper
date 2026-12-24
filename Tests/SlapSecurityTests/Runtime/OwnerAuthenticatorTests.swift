// OwnerAuthenticatorTests.swift — the disarm authentication logic with a fake evaluator. LocalAuthentication is
// never touched (no Touch ID / password sheet, no canEvaluatePolicy).
import Foundation
import Testing
@testable import SlapSecurity

private final class FakeEvaluator: OwnerEvaluating, @unchecked Sendable {
    var canEvaluate = true
    var enrolled = false
    var result: Result<Bool, Error> = .success(true)
    var reasons: [String] = []
    var canCalls = 0

    func canEvaluateOwner() -> Bool { canCalls += 1; return canEvaluate }
    func biometryEnrolled() -> Bool { enrolled }
    func evaluateOwner(reason: String) async throws -> Bool {
        reasons.append(reason)
        return try result.get()
    }
}

@Suite("OwnerAuthenticator (fake evaluator)")
struct OwnerAuthenticatorTests {
    @Test("success passes the (trimmed) reason through; an empty reason uses 解除防盜")
    func success() async {
        let e = FakeEvaluator()
        #expect(await OwnerAuthenticator.authenticate(reason: "  解除 Slapper 防盜 ", evaluator: e, safeMode: false))
        #expect(await OwnerAuthenticator.authenticate(reason: "", evaluator: e, safeMode: false))
        #expect(e.reasons == ["解除 Slapper 防盜", "解除防盜"])
    }

    @Test("failure, cancel or an error keeps it armed")
    func failure() async {
        let e = FakeEvaluator()
        e.result = .success(false)
        #expect(await !OwnerAuthenticator.authenticate(reason: "x", evaluator: e, safeMode: false))
        e.result = .failure(RuntimeFakeError())
        #expect(await !OwnerAuthenticator.authenticate(reason: "x", evaluator: e, safeMode: false))
    }

    @Test("policy unavailable: no sheet")
    func unavailable() async {
        let e = FakeEvaluator()
        e.canEvaluate = false
        #expect(await !OwnerAuthenticator.authenticate(reason: "x", evaluator: e, safeMode: false))
        #expect(e.reasons.isEmpty)
    }

    @Test("SLAPPER_SAFE_MODE refuses without asking LocalAuthentication anything")
    func safeMode() async {
        let e = FakeEvaluator()
        #expect(await !OwnerAuthenticator.authenticate(reason: "x", evaluator: e, safeMode: true))
        #expect(e.reasons.isEmpty && e.canCalls == 0)
    }

    @Test("biometry label follows enrolment")
    func biometry() {
        let e = FakeEvaluator()
        #expect(!OwnerAuthenticator.biometryAvailable(evaluator: e))
        e.enrolled = true
        #expect(OwnerAuthenticator.biometryAvailable(evaluator: e))
        #expect(OwnerAuthenticator.defaultReason == "解除防盜")
    }
}
