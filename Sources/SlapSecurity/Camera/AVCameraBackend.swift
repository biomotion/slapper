// AVCameraBackend.swift — the production camera: the Mac's built-in front camera through AVCaptureSession +
// AVCapturePhotoOutput. A session is created for each burst and torn down right after it (the camera LED is on
// only meanwhile); all AVCapture work runs on one serial queue ("slapper.camera"). Never used by tests.
//
// Device choice: a connected .builtInWideAngleCamera on the built-in transport (or reporting the front position),
// never a Continuity Camera (an iPhone reports .builtInWideAngleCamera unless the app opts in) and never an
// external webcam. A notebook's camera is "suspended" while its display is closed: openSession waits for it
// (the user often runs lid-closed; a trigger from opening the lid comes before the camera wakes).
//
// TCC: starting a capture or calling requestAccess without NSCameraUsageDescription in the main bundle's
// Info.plist makes TCC kill the process, so both are refused (and logged) without it. requestAccess is reached
// only from IntruderCamera.requestAccess (a user action); openSession never prompts (it requires .authorized).
import AVFoundation
import Foundation
import SlapCore

/// The parts of an AVCaptureDevice the choice depends on (pure, unit-tested).
struct CameraCandidate: Equatable {
    enum Position: Equatable { case front, back, unspecified }
    var id: String
    var isBuiltInWideAngle: Bool
    var isBuiltInTransport: Bool
    var position: Position
    var isContinuity: Bool
    var isConnected: Bool
    var isSuspended: Bool

    /// The built-in front camera, if any: built-in transport or front position, never Continuity / external /
    /// disconnected. Prefers a camera that is not suspended, then front position, then built-in transport;
    /// ties keep discovery order.
    static func pickBuiltInFront(_ candidates: [CameraCandidate]) -> CameraCandidate? {
        let eligible = candidates.enumerated().filter { _, c in
            c.isConnected && c.isBuiltInWideAngle && !c.isContinuity && (c.isBuiltInTransport || c.position == .front)
        }
        func score(_ c: CameraCandidate) -> Int {
            (c.isSuspended ? 0 : 4) + (c.position == .front ? 2 : 0) + (c.isBuiltInTransport ? 1 : 0)
        }
        return eligible.max { a, b in
            let (sa, sb) = (score(a.element), score(b.element))
            return sa != sb ? sa < sb : a.offset > b.offset
        }?.element
    }
}

final class AVCameraBackend: IntruderCameraBackend {
    static let shared = AVCameraBackend()

    /// kIOAudioDeviceTransportTypeBuiltIn ('bltn').
    static let builtInTransport: Int32 = 0x626C_746E
    /// Discovery polling while waiting for a suspended camera.
    static let pollInterval: Double = 0.25
    /// startRunning may block for a long time if the camera service is wedged.
    static let startTimeout: Double = 6

    let gate = CaptureGate()
    private let queue = DispatchQueue(label: "slapper.camera")

    static func authorization(from status: AVAuthorizationStatus) -> CameraAuthorization {
        switch status {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    /// NSCameraUsageDescription is a non-empty string in the main bundle's Info.plist.
    static var hasUsageDescription: Bool {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String else {
            return false
        }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func accessStatus() -> CameraAuthorization {
        Self.authorization(from: AVCaptureDevice.authorizationStatus(for: .video))
    }

    func hasCamera() -> Bool { Self.builtInFrontCamera() != nil }

    func requestAccess() async -> Bool {
        guard Self.hasUsageDescription else { return false }      // TCC would terminate the process
        return await AVCaptureDevice.requestAccess(for: .video)
    }

    func openSession(wait: Double, log: @escaping (String) -> Void) async -> IntruderCameraSession? {
        guard Self.hasUsageDescription else {
            log("selfie: no NSCameraUsageDescription in Info.plist, camera not used")
            return nil
        }
        guard accessStatus() == .authorized else { return nil }    // never prompts from here
        let deadline = MonotonicClock.now() + max(0, wait)
        var device = Self.builtInFrontCamera()
        var waited = false
        while device.map({ $0.isSuspended }) ?? true, MonotonicClock.now() < deadline, !Task.isCancelled {
            if !waited { log("selfie: waiting for the camera (\(device == nil ? "none" : "suspended, display closed"))") }
            waited = true
            try? await SystemCameraClock.shared.sleep(Self.pollInterval)
            device = Self.builtInFrontCamera()
        }
        guard !Task.isCancelled else { return nil }
        guard let device, !device.isSuspended else {
            log(device == nil ? "selfie: no built-in camera" : "selfie: camera suspended (display closed)")
            return nil
        }
        let session = AVPhotoSession(device: device, queue: queue)
        guard await session.start(timeout: Self.startTimeout, log: log) else {
            session.close()
            return nil
        }
        await session.warmUp()
        return session
    }

    // MARK: - Discovery

    static func candidate(_ d: AVCaptureDevice) -> CameraCandidate {
        let position: CameraCandidate.Position = switch d.position {
        case .front: .front
        case .back: .back
        default: .unspecified
        }
        return CameraCandidate(id: d.uniqueID, isBuiltInWideAngle: d.deviceType == .builtInWideAngleCamera,
                               isBuiltInTransport: d.transportType == builtInTransport, position: position,
                               isContinuity: d.isContinuityCamera, isConnected: d.isConnected,
                               isSuspended: d.isSuspended)
    }

    static func builtInFrontCamera() -> AVCaptureDevice? {
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video,
                                                       position: .unspecified).devices
        guard let pick = CameraCandidate.pickBuiltInFront(devices.map(candidate)) else { return nil }
        return devices.first { $0.uniqueID == pick.id }
    }
}

/// Resumes a continuation exactly once: from the work's completion or from its timeout.
private final class OnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    private var timer: DispatchSourceTimer?

    init(_ cont: CheckedContinuation<T, Never>) { self.cont = cont }

    func arm(timeout: Double, fallback: T, on queue: DispatchQueue) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [self] in finish(fallback) }
        t.schedule(deadline: .now() + max(0, timeout), repeating: .never, leeway: .milliseconds(50))
        lock.lock(); timer = t; lock.unlock()
        t.resume()
    }

    func finish(_ value: T) {
        lock.lock()
        let c = cont, t = timer
        cont = nil; timer = nil
        lock.unlock()
        t?.cancel()
        c?.resume(returning: value)
    }
}

private let timeoutQueue = DispatchQueue(label: "slapper.camera.timeout")

/// Runs `work` (which must call its completion once, from any thread) and returns its value, or `fallback`
/// after `timeout` seconds.
private func withTimeout<T>(_ timeout: Double, fallback: T, _ work: (@escaping (T) -> Void) -> Void) async -> T {
    await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        let box = OnceBox(cont)
        box.arm(timeout: timeout, fallback: fallback, on: timeoutQueue)
        work { box.finish($0) }
    }
}

/// One AVCaptureSession with a photo output. Every AVCapture call happens on `queue`.
private final class AVPhotoSession: IntruderCameraSession, @unchecked Sendable {
    /// The first frames after startRunning are dark while auto exposure settles.
    static let minWarmUp: Double = 0.8
    static let maxWarmUp: Double = 2.0

    private let device: AVCaptureDevice
    private let queue: DispatchQueue
    private let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    /// The photo output keeps only a weak reference to its delegate: in-flight delegates live here (on `queue`).
    private var inFlight: [Int64: PhotoDelegate] = [:]
    private var closed = false

    init(device: AVCaptureDevice, queue: DispatchQueue) {
        self.device = device
        self.queue = queue
    }

    func start(timeout: Double, log: @escaping (String) -> Void) async -> Bool {
        let ok = await withTimeout(timeout, fallback: false) { done in
            queue.async { [self] in
                session.beginConfiguration()
                if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
                let input: AVCaptureDeviceInput
                do {
                    input = try AVCaptureDeviceInput(device: device)
                } catch {
                    session.commitConfiguration()
                    log("selfie: camera input failed: \(error.localizedDescription)")
                    return done(false)
                }
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    session.commitConfiguration()
                    log("selfie: capture session refused the camera or the photo output")
                    return done(false)
                }
                session.addInput(input)
                session.addOutput(output)
                session.commitConfiguration()
                session.startRunning()
                done(session.isRunning)
            }
        }
        if !ok { log("selfie: capture session did not start") }
        return ok
    }

    func warmUp() async {
        let start = MonotonicClock.now()
        try? await SystemCameraClock.shared.sleep(Self.minWarmUp)
        while device.isAdjustingExposure, MonotonicClock.now() - start < Self.maxWarmUp, !Task.isCancelled {
            try? await SystemCameraClock.shared.sleep(0.05)
        }
    }

    func takePhoto(timeout: Double) async -> Data? {
        await withTimeout(timeout, fallback: nil) { done in
            queue.async { [self] in
                guard !closed, session.isRunning else { return done(nil) }
                let settings = output.availablePhotoCodecTypes.contains(.jpeg)
                    ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                    : AVCapturePhotoSettings()
                let id = settings.uniqueID
                let delegate = PhotoDelegate { [weak self] data in
                    done(data)
                    self?.queue.async { self?.inFlight[id] = nil }
                }
                inFlight[id] = delegate
                output.capturePhoto(with: settings, delegate: delegate)
            }
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            if session.isRunning { session.stopRunning() }
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            session.commitConfiguration()
            inFlight.removeAll()
        }
    }
}

private final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let lock = NSLock()
    private var done: ((Data?) -> Void)?

    init(done: @escaping (Data?) -> Void) { self.done = done }

    private func finish(_ data: Data?) {
        lock.lock()
        let d = done
        done = nil
        lock.unlock()
        d?(data)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        finish(error == nil ? photo.fileDataRepresentation() : nil)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        finish(nil)      // no-op after didFinishProcessingPhoto delivered the data
    }
}
