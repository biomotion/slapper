// CameraSafetyTests.swift — the pure parts of the real camera backend (device choice, TCC mapping), the clock and
// gate seams, and static source checks of the camera rules (docs/ARCHITECTURE.md §10, §11.7): the permission
// prompt has exactly one call site, the trigger path cannot reach it, and nothing records video or audio.
// Nothing here discovers devices, reads TCC or opens the camera.
import AVFoundation
import Foundation
import Testing
@testable import SlapSecurity

private func cam(_ id: String, wide: Bool = true, builtIn: Bool = true, position: CameraCandidate.Position = .unspecified,
                 continuity: Bool = false, connected: Bool = true, suspended: Bool = false) -> CameraCandidate {
    CameraCandidate(id: id, isBuiltInWideAngle: wide, isBuiltInTransport: builtIn, position: position,
                    isContinuity: continuity, isConnected: connected, isSuspended: suspended)
}

@Suite("Camera device choice")
struct CameraChoiceTests {
    @Test("only a connected built-in wide-angle camera qualifies; Continuity and external cameras never")
    func eligibility() {
        #expect(CameraCandidate.pickBuiltInFront([]) == nil)
        #expect(CameraCandidate.pickBuiltInFront([cam("iphone", continuity: true)]) == nil)
        #expect(CameraCandidate.pickBuiltInFront([cam("usb", builtIn: false)]) == nil)
        #expect(CameraCandidate.pickBuiltInFront([cam("gone", connected: false)]) == nil)
        #expect(CameraCandidate.pickBuiltInFront([cam("deskview", wide: false)]) == nil)
        #expect(CameraCandidate.pickBuiltInFront([cam("front-usb", builtIn: false, position: .front)])?.id == "front-usb")
        #expect(CameraCandidate.pickBuiltInFront([cam("iphone", continuity: true), cam("usb", builtIn: false),
                                                  cam("facetime")])?.id == "facetime")
    }

    @Test("a suspended camera is still chosen when it is the only one (the caller waits for it)")
    func suspended() {
        #expect(CameraCandidate.pickBuiltInFront([cam("facetime", suspended: true)])?.id == "facetime")
    }

    @Test("preference: not suspended, then front, then built-in transport, then discovery order")
    func preference() {
        #expect(CameraCandidate.pickBuiltInFront([cam("a", suspended: true), cam("b")])?.id == "b")
        #expect(CameraCandidate.pickBuiltInFront([cam("a"), cam("b", position: .front)])?.id == "b")
        #expect(CameraCandidate.pickBuiltInFront([cam("a", builtIn: false, position: .front),
                                                  cam("b", position: .front)])?.id == "b")
        #expect(CameraCandidate.pickBuiltInFront([cam("a"), cam("b")])?.id == "a")
        #expect(CameraCandidate.pickBuiltInFront([cam("a", position: .front, suspended: true), cam("b")])?.id == "b")
    }

    @Test("TCC status mapping")
    func mapping() {
        #expect(AVCameraBackend.authorization(from: .authorized) == .authorized)
        #expect(AVCameraBackend.authorization(from: .denied) == .denied)
        #expect(AVCameraBackend.authorization(from: .restricted) == .restricted)
        #expect(AVCameraBackend.authorization(from: .notDetermined) == .notDetermined)
        #expect(AVCameraBackend.builtInTransport == 0x626C_746E)          // 'bltn'
    }

    @Test("the test runner has no NSCameraUsageDescription, so the real camera would refuse to start")
    func usageDescription() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") == nil)
        #expect(!AVCameraBackend.hasUsageDescription)
    }
}

@Suite("Camera clock and gate")
struct CameraClockGateTests {
    @Test("the system clock sleeps about as long as asked and never early")
    func sleeps() async throws {
        let clock = SystemCameraClock()
        let t0 = clock.now()
        try await clock.sleep(0.05)
        let dt = clock.now() - t0
        #expect(dt >= 0.049)
        #expect(dt < 2)
        try await clock.sleep(0)                                           // no-op
        try await clock.sleep(-1)
        try await clock.sleep(.nan)
    }

    @Test("cancelling a sleeping task ends the sleep at once with CancellationError")
    func cancellation() async {
        let clock = SystemCameraClock()
        let t0 = clock.now()
        let task = Task { try await clock.sleep(30) }
        try? await clock.sleep(0.05)
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(clock.now() - t0 < 5)
    }

    @Test("an already cancelled task does not sleep")
    func preCancelled() async {
        let clock = SystemCameraClock()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await clock.sleep(30)
        }
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    @Test("cancellation racing the start of a sleep always ends it promptly (no trap, no hang)")
    func cancellationRace() async {
        let clock = SystemCameraClock()
        let t0 = clock.now()
        for k in 0..<300 {
            let task = Task { try await clock.sleep(10) }
            if k % 3 == 1 { await Task.yield() }
            task.cancel()
            let result = await task.result
            #expect(throws: CancellationError.self) { try result.get() }
        }
        #expect(clock.now() - t0 < 10)
    }

    @Test("the gate admits one burst at a time")
    func gate() {
        let gate = CaptureGate()
        #expect(!gate.isBusy)
        #expect(gate.tryEnter())
        #expect(gate.isBusy)
        #expect(!gate.tryEnter())
        gate.leave()
        #expect(!gate.isBusy)
        #expect(gate.tryEnter())
        gate.leave()
    }
}

// MARK: - Static source checks

private let cameraDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/SlapSecurity/Camera", isDirectory: true)

/// Source text without // comments (doc comments may name APIs to explain the rules).
private func code(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map { line -> Substring in
            if let r = line.range(of: "//") { return line[..<r.lowerBound] }
            return line
        }
        .joined(separator: "\n")
}

private func cameraSources() throws -> [String: String] {
    let files = try FileManager.default.contentsOfDirectory(at: cameraDir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" }
    var out: [String: String] = [:]
    for f in files { out[f.lastPathComponent] = try code(f) }
    return out
}

private func occurrences(_ needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

@Suite("Camera source rules")
struct CameraSourceRuleTests {
    @Test("the camera sources are where the test expects them")
    func found() throws {
        let sources = try cameraSources()
        #expect(Set(sources.keys).isSuperset(of: ["IntruderCamera.swift", "AVCameraBackend.swift", "CameraSeams.swift",
                                                  "IntruderPhotoStore.swift", "DryRunCameraBackend.swift"]))
    }

    @Test("AVCaptureDevice.requestAccess has exactly one call site, guarded by the usage description")
    func singlePrompt() throws {
        let sources = try cameraSources()
        let total = sources.values.reduce(0) { $0 + occurrences("AVCaptureDevice.requestAccess", in: $1) }
        #expect(total == 1)
        let backend = try #require(sources["AVCameraBackend.swift"])
        #expect(occurrences("AVCaptureDevice.requestAccess", in: backend) == 1)
        let body = try #require(backend.components(separatedBy: "func requestAccess() async -> Bool {").last?
            .components(separatedBy: "func openSession").first)
        #expect(body.contains("guard Self.hasUsageDescription else { return false }"))
        #expect(!(sources.values.contains { $0.contains("AVCaptureDevice.requestAccess(for: .audio") }))
    }

    @Test("the trigger path (capture, openSession) never reaches the prompt")
    func captureNeverPrompts() throws {
        let sources = try cameraSources()
        let camera = try #require(sources["IntruderCamera.swift"])
        let capture = try #require(camera.components(separatedBy: "public func capture(count: Int, interval: Double)").last?
            .components(separatedBy: "static func defaultBackend()").first)
        #expect(capture.contains("backend.accessStatus()"))
        #expect(!capture.contains("requestAccess"))
        let backend = try #require(sources["AVCameraBackend.swift"])
        let open = try #require(backend.components(separatedBy: "func openSession(").last?
            .components(separatedBy: "static func candidate(").first)
        #expect(!open.contains("requestAccess"))
        #expect(open.contains("guard accessStatus() == .authorized"))
    }

    @Test("stills only: no video, audio or movie outputs, no microphone")
    func stillsOnly() throws {
        let forbidden = ["AVCaptureMovieFileOutput", "AVCaptureVideoDataOutput", "AVCaptureAudioDataOutput",
                         "AVCaptureAudioFileOutput", "AVAssetWriter", ".audio", "AVCaptureVideoPreviewLayer",
                         "AVCaptureScreenInput", "inputNode"]
        for (name, text) in try cameraSources() {
            for api in forbidden {
                #expect(!text.contains(api), "\(name) uses \(api)")
            }
        }
    }
}
