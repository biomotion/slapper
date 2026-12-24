// CameraFakes.swift — fakes for the IntruderCamera seams (no camera, no TCC, no real clock) and a temporary
// folder helper. Nothing here touches AVFoundation, the user's Pictures folder or iCloud Drive.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import SlapSecurity

/// A scripted camera that records every call.
final class FakeCameraBackend: IntruderCameraBackend, @unchecked Sendable {
    struct Calls: Equatable {
        var accessStatus = 0, hasCamera = 0, requestAccess = 0, openSession = 0, shots = 0, close = 0
    }

    let gate = CaptureGate()
    private let lock = NSLock()
    private var _calls = Calls()
    private let status: CameraAuthorization
    private let camera: Bool
    private let grant: Bool
    private let sessionAvailable: Bool
    /// Image for still k (1-based); nil = that still fails.
    private let photo: (Int) -> Data?
    /// Called inside takePhoto (before it returns) with the still number.
    private let onShot: (Int) -> Void

    init(status: CameraAuthorization = .authorized, camera: Bool = true, grant: Bool = true,
         sessionAvailable: Bool = true, photo: @escaping (Int) -> Data? = { FakeImages.jpeg(index: $0) },
         onShot: @escaping (Int) -> Void = { _ in }) {
        self.status = status; self.camera = camera; self.grant = grant; self.sessionAvailable = sessionAvailable
        self.photo = photo; self.onShot = onShot
    }

    var calls: Calls { lock.withLock { _calls } }

    private func record(_ change: (inout Calls) -> Void) { lock.withLock { change(&_calls) } }

    func accessStatus() -> CameraAuthorization { record { $0.accessStatus += 1 }; return status }
    func hasCamera() -> Bool { record { $0.hasCamera += 1 }; return camera }
    func requestAccess() async -> Bool { record { $0.requestAccess += 1 }; return grant }

    func openSession(wait: Double, log: @escaping (String) -> Void) async -> IntruderCameraSession? {
        record { $0.openSession += 1 }
        guard sessionAvailable else {
            log("fake: no camera")
            return nil
        }
        return Session(backend: self)
    }

    private final class Session: IntruderCameraSession {
        let backend: FakeCameraBackend
        init(backend: FakeCameraBackend) { self.backend = backend }

        func takePhoto(timeout: Double) async -> Data? {
            let k = backend.lock.withLock { () -> Int in backend._calls.shots += 1; return backend._calls.shots }
            backend.onShot(k)
            return backend.photo(k)
        }

        func close() { backend.record { $0.close += 1 } }
    }
}

/// Manual monotonic time: sleeping advances it instantly and is recorded.
final class FakeClock: CameraClock, @unchecked Sendable {
    private let lock = NSLock()
    private var t: Double = 1000
    private var _sleeps: [Double] = []
    /// Sleep number (1-based) that throws CancellationError instead, as if the task were cancelled meanwhile.
    private let cancelAtSleep: Int?

    init(cancelAtSleep: Int? = nil) { self.cancelAtSleep = cancelAtSleep }

    var sleeps: [Double] { lock.withLock { _sleeps } }

    func now() -> Double { lock.withLock { t } }

    func advance(_ seconds: Double) { lock.withLock { t += seconds } }

    func sleep(_ seconds: Double) async throws {
        let cancel = lock.withLock { () -> Bool in
            _sleeps.append(seconds)
            if let c = cancelAtSleep, _sleeps.count == c { return true }
            t += seconds
            return false
        }
        if cancel { throw CancellationError() }
    }
}

/// Thread-safe log sink.
final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func append(_ line: String) { lock.withLock { _lines.append(line) } }
    func contains(_ text: String) -> Bool { lines.contains { $0.contains(text) } }
}

/// A unique folder under the test run's temporary directory, removed by `remove()`.
struct CameraTempFolder {
    let url: URL

    init(_ name: String = "camera") throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("slapper-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func sub(_ path: String) -> URL { url.appendingPathComponent(path) }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

enum FakeImages {
    static func image(width: Int = 32, height: Int = 24, gray: CGFloat = 0.5) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: gray, green: gray * 0.5, blue: 1 - gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    static func encode(_ image: CGImage, type: UTType) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out as CFMutableData, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        precondition(CGImageDestinationFinalize(dest))
        return out as Data
    }

    static func jpeg(index: Int) -> Data {
        encode(image(gray: CGFloat(index % 10) / 10), type: .jpeg)
    }

    static func png(width: Int = 32, height: Int = 24) -> Data {
        encode(image(width: width, height: height), type: .png)
    }

    /// Pixel size of the first image ImageIO decodes from `data`.
    static func size(_ data: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return (img.width, img.height)
    }

    static func typeIdentifier(_ data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceGetType(src) as String?
    }
}

/// POSIX permission bits of a path (lstat: a symlink reports itself).
func posixMode(_ url: URL) -> Int? {
    var st = stat()
    guard lstat(url.path, &st) == 0 else { return nil }
    return Int(st.st_mode & 0o7777)
}

func isSymlink(_ url: URL) -> Bool {
    var st = stat()
    return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
}

func listing(_ dir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
}
