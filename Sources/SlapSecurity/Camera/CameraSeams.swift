// CameraSeams.swift — what IntruderCamera needs from the outside world, as internal protocols so tests run the
// whole capture flow on fakes (no camera, no TCC, no real clock):
//
//   IntruderCameraBackend   TCC state, hardware discovery, the permission prompt and one capture session
//                           (AVCameraBackend in production, DryRunCameraBackend under SLAPPER_SELFIE_DRY_RUN)
//   CameraClock             monotonic time + cancellable sleep (spacing between stills)
//   CameraEnvironment       the process environment switches read by the camera (automated checks)
//   CaptureGate             one burst at a time per backend (the camera is a shared device)
import Foundation
import SlapCore

/// One capture session: the camera is on (LED lit) from `openSession` until `close`.
protocol IntruderCameraSession: AnyObject {
    /// One still image (JPEG or any format ImageIO decodes), nil on error or after `timeout` seconds.
    func takePhoto(timeout: Double) async -> Data?
    /// Stops the session and releases the camera. Idempotent; never blocks the caller.
    func close()
}

protocol IntruderCameraBackend: AnyObject, Sendable {
    /// The camera TCC state only: never prompts, never `.noCamera`.
    func accessStatus() -> CameraAuthorization
    /// A built-in front camera exists (it may be suspended: notebook display closed).
    func hasCamera() -> Bool
    /// The system permission prompt. Only ever reached from a user action (`IntruderCamera.requestAccess`).
    func requestAccess() async -> Bool
    /// Waits up to `wait` seconds for a usable (connected, not suspended) camera, then starts and warms up a
    /// session. nil when there is none or it cannot start (logged through `log`).
    func openSession(wait: Double, log: @escaping (String) -> Void) async -> IntruderCameraSession?
    /// Serialises bursts on this backend's device.
    var gate: CaptureGate { get }
}

protocol CameraClock: AnyObject, Sendable {
    /// Monotonic seconds.
    func now() -> Double
    /// Throws CancellationError when the calling task is cancelled (the burst then stops early).
    func sleep(_ seconds: Double) async throws
}

/// MonotonicClock + a strict DispatchSourceTimer (docs/ARCHITECTURE.md §13: no long asyncAfter delays).
final class SystemCameraClock: CameraClock {
    static let shared = SystemCameraClock()
    private static let queue = DispatchQueue(label: "slapper.camera.clock")

    func now() -> Double { MonotonicClock.now() }

    func sleep(_ seconds: Double) async throws {
        try Task.checkCancellation()
        guard seconds.isFinite, seconds > 0 else { return }
        let box = SleepBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: Self.queue)
                timer.setEventHandler { box.finish(nil) }
                timer.schedule(deadline: .now() + min(seconds, 1e6), repeating: .never, leeway: .milliseconds(5))
                // Always resumed: libdispatch traps when a never-resumed source is released.
                if !box.install(cont, timer) { timer.cancel() }
                timer.resume()
            }
        } onCancel: {
            box.finish(CancellationError())
        }
    }

    /// Resumes the sleep exactly once, from the timer or from cancellation (which may come first).
    private final class SleepBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Void, Error>?
        private var timer: DispatchSourceTimer?
        private var pendingError: Error?
        private var done = false

        /// False when cancellation already happened (the continuation is then resumed here).
        func install(_ c: CheckedContinuation<Void, Error>, _ t: DispatchSourceTimer) -> Bool {
            lock.lock()
            if done {
                let error = pendingError
                lock.unlock()
                c.resume(throwing: error ?? CancellationError())
                return false
            }
            cont = c; timer = t
            lock.unlock()
            return true
        }

        func finish(_ error: Error?) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let c = cont, t = timer
            cont = nil; timer = nil
            if c == nil { pendingError = error }
            lock.unlock()
            t?.cancel()
            if let error { c?.resume(throwing: error) } else { c?.resume() }
        }
    }
}

/// One burst at a time (a second trigger while a burst runs is skipped: the running burst already photographs
/// the same person). Thread-safe.
final class CaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    func tryEnter() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func leave() {
        lock.lock(); busy = false; lock.unlock()
    }

    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return busy
    }
}

/// Environment switches (read when an IntruderCamera is created and by the static helpers):
///
///   SLAPPER_SAFE_MODE=1         capture is a logged no-op (no camera, no file); requestAccess never prompts
///   SLAPPER_SELFIE_DRY_RUN=1    never uses the camera: capture writes generated JPEGs through the same naming,
///                               0600 and iCloud-copy path (combine with SLAPPER_INTRUDER_DIR); access reads as
///                               authorized without any prompt
///   SLAPPER_INTRUDER_DIR=<dir>  replaces ~/Pictures/Slapper/Intruders
///   SLAPPER_ICLOUD_DIR=<dir>    replaces the iCloud Drive root (…/com~apple~CloudDocs); photos then go to
///                               <dir>/Slapper/Intruders. Under safe mode, dry run or SLAPPER_INTRUDER_DIR without
///                               it there is no iCloud directory at all, so automated runs never write to the
///                               user's real iCloud Drive.
///
/// The two flags are parsed fail-safe: any non-empty value except 0 / false / no / off turns them on.
struct CameraEnvironment: Equatable {
    var safeMode: Bool
    var dryRun: Bool
    var intruderDirectory: URL?
    var iCloudRoot: URL?

    init(safeMode: Bool = false, dryRun: Bool = false, intruderDirectory: URL? = nil, iCloudRoot: URL? = nil) {
        self.safeMode = safeMode; self.dryRun = dryRun
        self.intruderDirectory = intruderDirectory; self.iCloudRoot = iCloudRoot
    }

    init(_ env: [String: String]) {
        safeMode = Self.flag(env["SLAPPER_SAFE_MODE"])
        dryRun = Self.flag(env["SLAPPER_SELFIE_DRY_RUN"])
        intruderDirectory = Self.directory(env["SLAPPER_INTRUDER_DIR"])
        iCloudRoot = Self.directory(env["SLAPPER_ICLOUD_DIR"])
    }

    static var current: CameraEnvironment { CameraEnvironment(ProcessInfo.processInfo.environment) }

    /// An automated / development run: never touches the user's real iCloud Drive.
    var isAutomated: Bool { safeMode || dryRun || intruderDirectory != nil }

    static func flag(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else {
            return false
        }
        return !["0", "false", "no", "off"].contains(v)
    }

    static func directory(_ value: String?) -> URL? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return URL(fileURLWithPath: (v as NSString).expandingTildeInPath, isDirectory: true).standardized
    }
}
