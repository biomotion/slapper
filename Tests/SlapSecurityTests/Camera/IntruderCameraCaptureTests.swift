// IntruderCameraCaptureTests.swift — the whole capture flow on fake backends and a fake clock: the unauthorized
// branches (no prompt, camera never opened), safe mode, the burst timing, file names / 0600 / iCloud copy,
// failures and cancellation, plus requestAccess / authorization decisions. No test reaches AVFoundation.
import Foundation
import Testing
@testable import SlapSecurity

private let taipei = TimeZone(identifier: "Asia/Taipei")!
private let triggerTime = Date(timeIntervalSince1970: 1_792_350_902)          // 2026-10-19 03:15:02 +08:00

private func makeCamera(_ backend: FakeCameraBackend, directory: URL, iCloud: URL? = nil,
                        environment: CameraEnvironment = CameraEnvironment(), clock: FakeClock = FakeClock(),
                        log: LogLines? = nil) -> IntruderCamera {
    let camera = IntruderCamera(directory: directory, iCloudCopy: iCloud, backend: backend, environment: environment,
                                clock: clock, date: { triggerTime }, timeZone: taipei)
    if let log { camera.log = { log.append($0) } }
    return camera
}

@Suite("IntruderCamera unauthorized and disabled branches")
struct IntruderCameraRefusalTests {
    @Test("not authorized (each TCC state): [] at once, no prompt, camera never opened, nothing written",
          arguments: [CameraAuthorization.notDetermined, .denied, .restricted])
    func unauthorized(status: CameraAuthorization) async throws {
        let tmp = try CameraTempFolder("unauth")
        defer { tmp.remove() }
        let backend = FakeCameraBackend(status: status)
        let log = LogLines()
        let clock = FakeClock()
        let urls = await makeCamera(backend, directory: tmp.sub("photos"), iCloud: tmp.sub("cloud"), clock: clock,
                                    log: log).capture(count: 3, interval: 1.5)
        #expect(urls.isEmpty)
        #expect(backend.calls == .init(accessStatus: 1))                     // read only: no prompt, no session
        #expect(clock.sleeps.isEmpty)
        #expect(listing(tmp.url).isEmpty)
        #expect(log.contains("skipped 3 (camera \(status.rawValue))"))
        #expect(!backend.gate.isBusy)
    }

    @Test("SLAPPER_SAFE_MODE: a logged no-op that does not even read the camera state")
    func safeMode() async throws {
        let tmp = try CameraTempFolder("safe")
        defer { tmp.remove() }
        let backend = FakeCameraBackend()
        let log = LogLines()
        let urls = await makeCamera(backend, directory: tmp.sub("photos"), environment: CameraEnvironment(safeMode: true),
                                    log: log).capture(count: 3, interval: 1.5)
        #expect(urls.isEmpty)
        #expect(backend.calls == .init())
        #expect(listing(tmp.url).isEmpty)
        #expect(log.contains("SLAPPER_SAFE_MODE"))
    }

    @Test("count ≤ 0 takes nothing and touches nothing", arguments: [0, -1, Int.min])
    func zeroCount(count: Int) async throws {
        let tmp = try CameraTempFolder("zero")
        defer { tmp.remove() }
        let backend = FakeCameraBackend()
        #expect(await makeCamera(backend, directory: tmp.url).capture(count: count, interval: 1).isEmpty)
        #expect(backend.calls == .init())
    }

    @Test("no usable camera (session does not open): [] and nothing written")
    func noCamera() async throws {
        let tmp = try CameraTempFolder("nocam")
        defer { tmp.remove() }
        let backend = FakeCameraBackend(sessionAvailable: false)
        let log = LogLines()
        let urls = await makeCamera(backend, directory: tmp.sub("photos"), log: log).capture(count: 3, interval: 1.5)
        #expect(urls.isEmpty)
        #expect(backend.calls == .init(accessStatus: 1, openSession: 1))
        #expect(listing(tmp.url).isEmpty)
        #expect(log.contains("fake: no camera") && log.contains("camera unavailable"))
        #expect(!backend.gate.isBusy)
    }

    @Test("a task cancelled before the camera opens takes nothing and never opens it")
    func cancelledBeforeOpening() async throws {
        let tmp = try CameraTempFolder("precancel")
        defer { tmp.remove() }
        let backend = FakeCameraBackend()
        let camera = makeCamera(backend, directory: tmp.url)
        let urls = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await camera.capture(count: 3, interval: 1)
        }.value
        #expect(urls.isEmpty)
        #expect(backend.calls.openSession == 0)
        #expect(listing(tmp.url).isEmpty)
        #expect(!backend.gate.isBusy)
    }

    @Test("while a burst runs another capture returns [] without opening the camera")
    func busy() async throws {
        let tmp = try CameraTempFolder("busy")
        defer { tmp.remove() }
        let backend = FakeCameraBackend()
        #expect(backend.gate.tryEnter())                                    // a burst in progress
        let log = LogLines()
        let urls = await makeCamera(backend, directory: tmp.url, log: log).capture(count: 2, interval: 1)
        #expect(urls.isEmpty)
        #expect(backend.calls.openSession == 0)
        #expect(log.contains("already running"))
        #expect(backend.gate.isBusy)                                        // not released by the skipped call
        backend.gate.leave()
        #expect(await makeCamera(backend, directory: tmp.url).capture(count: 1, interval: 1).count == 1)
    }
}

@Suite("IntruderCamera burst")
struct IntruderCameraBurstTests {
    @Test("3 stills 1.5 s apart: named <trigger>-1…3.jpg, 0600, JPEG, iCloud copies, camera closed once")
    func burst() async throws {
        let tmp = try CameraTempFolder("burst")
        defer { tmp.remove() }
        let dir = tmp.sub("Pictures/Slapper/Intruders")
        let cloud = tmp.sub("cloud/Slapper/Intruders")
        let clock = FakeClock()
        let backend = FakeCameraBackend()
        let log = LogLines()
        let urls = await makeCamera(backend, directory: dir, iCloud: cloud, clock: clock, log: log)
            .capture(count: 3, interval: 1.5)
        let names = ["20261019-031502-1.jpg", "20261019-031502-2.jpg", "20261019-031502-3.jpg"]
        #expect(urls.map(\.lastPathComponent) == names)
        #expect(urls.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL })
        #expect(listing(dir) == names)
        #expect(listing(cloud) == names)
        for (k, url) in urls.enumerated() {
            #expect(posixMode(url) == 0o600)
            #expect(posixMode(cloud.appendingPathComponent(url.lastPathComponent)) == 0o600)
            let data = try Data(contentsOf: url)
            #expect(data == FakeImages.jpeg(index: k + 1))
            #expect(try Data(contentsOf: cloud.appendingPathComponent(url.lastPathComponent)) == data)
        }
        #expect(clock.sleeps == [1.5, 1.5])
        #expect(backend.calls == .init(accessStatus: 1, openSession: 1, shots: 3, close: 1))
        #expect(log.contains("saved 3/3") && log.contains("iCloud Drive 3"))
        #expect(!backend.gate.isBusy)
    }

    @Test("spacing is start to start: slow stills shorten the wait, very slow ones remove it")
    func spacing() async throws {
        let tmp = try CameraTempFolder("spacing")
        defer { tmp.remove() }
        let clock = FakeClock()
        let slow = FakeCameraBackend(onShot: { _ in clock.advance(0.4) })
        _ = await makeCamera(slow, directory: tmp.sub("a"), clock: clock).capture(count: 3, interval: 1.5)
        #expect(clock.sleeps.count == 2)
        #expect(clock.sleeps.allSatisfy { abs($0 - 1.1) < 1e-9 })

        let clock2 = FakeClock()
        let verySlow = FakeCameraBackend(onShot: { _ in clock2.advance(2.0) })
        let urls = await makeCamera(verySlow, directory: tmp.sub("b"), clock: clock2).capture(count: 3, interval: 1.5)
        #expect(urls.count == 3)
        #expect(clock2.sleeps.isEmpty)
    }

    @Test("count and interval are clamped to the settings limits")
    func clamping() async throws {
        let tmp = try CameraTempFolder("clamp")
        defer { tmp.remove() }
        let clock = FakeClock()
        let backend = FakeCameraBackend()
        let urls = await makeCamera(backend, directory: tmp.url, clock: clock).capture(count: 50, interval: 0.01)
        #expect(urls.count == 10)
        #expect(clock.sleeps == Array(repeating: 0.5, count: 9))
        #expect(IntruderCamera.clampedCount(1) == 1 && IntruderCamera.clampedCount(10) == 10)
        #expect(IntruderCamera.clampedCount(11) == 10 && IntruderCamera.clampedCount(0) == 0)
        #expect(IntruderCamera.clampedInterval(.nan) == 1.5)
        #expect(IntruderCamera.clampedInterval(.infinity) == 1.5)
        #expect(IntruderCamera.clampedInterval(-3) == 0.5)
        #expect(IntruderCamera.clampedInterval(99) == 10)
        #expect(IntruderCamera.clampedInterval(2.25) == 2.25)
    }

    @Test("a failed or undecodable still is skipped; its number is not reused")
    func failedStill() async throws {
        let tmp = try CameraTempFolder("fail")
        defer { tmp.remove() }
        let backend = FakeCameraBackend(photo: { k in
            switch k {
            case 2: nil
            case 3: Data("garbage".utf8)
            default: FakeImages.jpeg(index: k)
            }
        })
        let log = LogLines()
        let urls = await makeCamera(backend, directory: tmp.url, log: log).capture(count: 4, interval: 1)
        #expect(urls.map(\.lastPathComponent) == ["20261019-031502-1.jpg", "20261019-031502-4.jpg"])
        #expect(log.contains("still 2/4 failed") && log.contains("still 3/4 undecodable"))
        #expect(log.contains("saved 2/4"))
        #expect(backend.calls.close == 1)
    }

    @Test("non-JPEG camera data is saved as JPEG")
    func transcodes() async throws {
        let tmp = try CameraTempFolder("png")
        defer { tmp.remove() }
        let backend = FakeCameraBackend(photo: { _ in FakeImages.png(width: 48, height: 36) })
        let urls = await makeCamera(backend, directory: tmp.url).capture(count: 1, interval: 1)
        let data = try Data(contentsOf: try #require(urls.first))
        #expect(IntruderPhotoStore.isJPEG(data))
        #expect(FakeImages.size(data).map { [$0.0, $0.1] } == [48, 36])
    }

    @Test("a later burst in the same second gets the next free numbers")
    func secondBurstSameSecond() async throws {
        let tmp = try CameraTempFolder("again")
        defer { tmp.remove() }
        let first = await makeCamera(FakeCameraBackend(), directory: tmp.url).capture(count: 2, interval: 1)
        let second = await makeCamera(FakeCameraBackend(), directory: tmp.url).capture(count: 2, interval: 1)
        #expect(first.map(\.lastPathComponent) == ["20261019-031502-1.jpg", "20261019-031502-2.jpg"])
        #expect(second.map(\.lastPathComponent) == ["20261019-031502-3.jpg", "20261019-031502-4.jpg"])
    }

    @Test("the iCloud Drive copy keeps the local name when the local name moved up")
    func iCloudKeepsLocalName() async throws {
        let tmp = try CameraTempFolder("cloudname")
        defer { tmp.remove() }
        let dir = tmp.sub("photos"), cloud = tmp.sub("cloud")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("older".utf8).write(to: dir.appendingPathComponent("20261019-031502-1.jpg"))
        let urls = await makeCamera(FakeCameraBackend(), directory: dir, iCloud: cloud).capture(count: 2, interval: 1)
        #expect(urls.map(\.lastPathComponent) == ["20261019-031502-2.jpg", "20261019-031502-3.jpg"])
        #expect(listing(cloud) == ["20261019-031502-2.jpg", "20261019-031502-3.jpg"])
    }

    @Test("an iCloud Drive copy that fails does not lose the local photo")
    func iCloudFailure() async throws {
        let tmp = try CameraTempFolder("cloudfail")
        defer { tmp.remove() }
        let notAFolder = tmp.sub("cloud")
        try Data("file".utf8).write(to: notAFolder)
        let log = LogLines()
        let urls = await makeCamera(FakeCameraBackend(), directory: tmp.sub("photos"), iCloud: notAFolder, log: log)
            .capture(count: 2, interval: 1)
        #expect(urls.count == 2)
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(log.contains("iCloud Drive copy of 20261019-031502-1.jpg failed"))
        #expect(log.contains("iCloud Drive 0"))
    }

    @Test("a local folder that cannot be created saves nothing and still closes the camera")
    func localFailure() async throws {
        let tmp = try CameraTempFolder("localfail")
        defer { tmp.remove() }
        let notAFolder = tmp.sub("photos")
        try Data("file".utf8).write(to: notAFolder)
        let backend = FakeCameraBackend()
        let log = LogLines()
        let urls = await makeCamera(backend, directory: notAFolder, log: log).capture(count: 2, interval: 1)
        #expect(urls.isEmpty)
        #expect(log.contains("still 1/2 not saved"))
        #expect(backend.calls.close == 1 && !backend.gate.isBusy)
    }

    @Test("cancellation during the spacing ends the burst; the camera is closed")
    func cancelledWhileWaiting() async throws {
        let tmp = try CameraTempFolder("cancel")
        defer { tmp.remove() }
        let backend = FakeCameraBackend()
        let clock = FakeClock(cancelAtSleep: 1)
        let urls = await makeCamera(backend, directory: tmp.url, clock: clock).capture(count: 3, interval: 1.5)
        #expect(urls.map(\.lastPathComponent) == ["20261019-031502-1.jpg"])
        #expect(backend.calls.shots == 1 && backend.calls.close == 1)
        #expect(!backend.gate.isBusy)
    }

    @Test("cancelling the calling task stops after the current still")
    func taskCancellation() async throws {
        let tmp = try CameraTempFolder("taskcancel")
        defer { tmp.remove() }
        let backend = FakeCameraBackend(onShot: { k in
            if k == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        })
        let log = LogLines()
        let camera = makeCamera(backend, directory: tmp.url, log: log)
        let urls = await Task { await camera.capture(count: 5, interval: 1) }.value
        #expect(urls.count == 2)
        #expect(backend.calls.shots == 2 && backend.calls.close == 1)
        #expect(log.contains("cancelled"))
    }

    @Test("the dry-run backend writes generated JPEGs through the same path, without any camera")
    func dryRun() async throws {
        let tmp = try CameraTempFolder("dryrun")
        defer { tmp.remove() }
        let backend = DryRunCameraBackend()
        #expect(backend.accessStatus() == .authorized && backend.hasCamera())
        #expect(await backend.requestAccess())
        let env = CameraEnvironment(safeMode: true, dryRun: true, intruderDirectory: tmp.sub("photos"))
        let clock = FakeClock()
        let log = LogLines()
        let camera = IntruderCamera(directory: IntruderPhotoStore.defaultDirectory(environment: env, home: tmp.url),
                                    iCloudCopy: tmp.sub("cloud"), backend: backend, environment: env, clock: clock,
                                    date: { triggerTime }, timeZone: taipei)
        camera.log = { log.append($0) }
        let urls = await camera.capture(count: 3, interval: 2)
        #expect(urls.map(\.lastPathComponent) == ["20261019-031502-1.jpg", "20261019-031502-2.jpg", "20261019-031502-3.jpg"])
        #expect(urls.allSatisfy { $0.path.hasPrefix(tmp.sub("photos").path) })
        for url in urls {
            let data = try Data(contentsOf: url)
            #expect(FakeImages.size(data).map { [$0.0, $0.1] } == [640, 480])
            #expect(posixMode(url) == 0o600)
        }
        #expect(listing(tmp.sub("cloud")).count == 3)
        #expect(clock.sleeps == [2, 2])
        #expect(log.contains("dry run"))
    }
}

@Suite("IntruderCamera access decisions")
struct IntruderCameraAccessTests {
    @Test("authorization is .noCamera without a camera, else the TCC state")
    func authorization() {
        #expect(IntruderCamera.authorization(backend: FakeCameraBackend(status: .authorized, camera: false)) == .noCamera)
        for s in [CameraAuthorization.notDetermined, .authorized, .denied, .restricted] {
            #expect(IntruderCamera.authorization(backend: FakeCameraBackend(status: s)) == s)
        }
    }

    @Test("requestAccess prompts only for notDetermined with a camera")
    func requestAccess() async {
        let undetermined = FakeCameraBackend(status: .notDetermined, grant: true)
        #expect(await IntruderCamera.requestAccess(backend: undetermined, environment: CameraEnvironment()))
        #expect(undetermined.calls.requestAccess == 1)

        let declined = FakeCameraBackend(status: .notDetermined, grant: false)
        #expect(!(await IntruderCamera.requestAccess(backend: declined, environment: CameraEnvironment())))
        #expect(declined.calls.requestAccess == 1)

        let authorized = FakeCameraBackend(status: .authorized)
        #expect(await IntruderCamera.requestAccess(backend: authorized, environment: CameraEnvironment()))
        #expect(authorized.calls.requestAccess == 0)

        for s in [CameraAuthorization.denied, .restricted] {
            let b = FakeCameraBackend(status: s)
            #expect(!(await IntruderCamera.requestAccess(backend: b, environment: CameraEnvironment())))
            #expect(b.calls.requestAccess == 0)
        }

        let noCamera = FakeCameraBackend(status: .notDetermined, camera: false)
        #expect(!(await IntruderCamera.requestAccess(backend: noCamera, environment: CameraEnvironment())))
        #expect(noCamera.calls.requestAccess == 0)
    }

    @Test("safe mode never prompts: it reports the current state")
    func requestAccessSafeMode() async {
        let undetermined = FakeCameraBackend(status: .notDetermined)
        #expect(!(await IntruderCamera.requestAccess(backend: undetermined, environment: CameraEnvironment(safeMode: true))))
        #expect(undetermined.calls.requestAccess == 0)
        let authorized = FakeCameraBackend(status: .authorized)
        #expect(await IntruderCamera.requestAccess(backend: authorized, environment: CameraEnvironment(safeMode: true)))
        #expect(authorized.calls.requestAccess == 0)
    }

    @Test("the dry run selects the camera-less backend")
    func backendChoice() {
        #expect(IntruderCamera.backend(for: CameraEnvironment(dryRun: true)) === DryRunCameraBackend.shared)
        #expect(IntruderCamera.backend(for: CameraEnvironment(safeMode: true, dryRun: true)) === DryRunCameraBackend.shared)
        #expect(IntruderCamera.backend(for: CameraEnvironment()) === AVCameraBackend.shared)
        #expect(IntruderCamera.backend(for: CameraEnvironment(safeMode: true)) === AVCameraBackend.shared)
    }

    @Test("the public initializer keeps its folders")
    func publicInit() throws {
        let tmp = try CameraTempFolder("init")
        defer { tmp.remove() }
        let camera = IntruderCamera(directory: tmp.sub("a"), iCloudCopy: tmp.sub("b"))
        #expect(camera.directory == tmp.sub("a") && camera.iCloudCopy == tmp.sub("b"))
        #expect(IntruderCamera(directory: tmp.url, iCloudCopy: nil).iCloudCopy == nil)
    }
}
