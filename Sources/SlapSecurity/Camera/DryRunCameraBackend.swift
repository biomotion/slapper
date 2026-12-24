// DryRunCameraBackend.swift — SLAPPER_SELFIE_DRY_RUN=1: a camera that never touches AVFoundation or TCC.
// Access reads as authorized (no prompt), there is always a camera, and each still is a generated test pattern
// (IntruderPhotoStore.syntheticJPEG), so an automated run exercises the whole burst → name → 0600 → iCloud copy
// path without the camera. Point SLAPPER_INTRUDER_DIR at a temporary folder for such runs.
import Foundation

final class DryRunCameraBackend: IntruderCameraBackend {
    static let shared = DryRunCameraBackend()

    let gate = CaptureGate()

    func accessStatus() -> CameraAuthorization { .authorized }
    func hasCamera() -> Bool { true }
    func requestAccess() async -> Bool { true }

    func openSession(wait: Double, log: @escaping (String) -> Void) async -> IntruderCameraSession? {
        log("selfie: dry run (SLAPPER_SELFIE_DRY_RUN), generated images instead of the camera")
        return Session()
    }

    private final class Session: IntruderCameraSession {
        private let lock = NSLock()
        private var shots = 0

        func takePhoto(timeout: Double) async -> Data? {
            let n = lock.withLock { shots += 1; return shots }
            return IntruderPhotoStore.syntheticJPEG(index: n)
        }

        func close() {}
    }
}
