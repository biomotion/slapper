// IntruderCamera.swift — "Selfie of Shame": still photos from the built-in front
// camera when the armed alarm triggers. No video, no streaming, no face detection.
//
// Camera TCC (NSCameraUsageDescription in Info.plist): the system prompt is shown ONLY from the user's click when
// enabling the feature (requestAccess), never from a trigger (the screen would be locked and nobody could answer):
// `capture` without authorization returns [] at once and never touches the camera.
// Photos: ~/Pictures/Slapper/Intruders/yyyyMMdd-HHmmss-<n>.jpg (0600); optional copy to
// ~/Library/Mobile Documents/com~apple~CloudDocs/Slapper/Intruders/ (plain file copy; iCloud Drive syncs it).
// The session is created per trigger and torn down after the last photo (camera LED on only meanwhile).
//
// Layout: CameraSeams.swift (backend / clock / environment seams), AVCameraBackend.swift (the real camera),
// DryRunCameraBackend.swift (SLAPPER_SELFIE_DRY_RUN), IntruderPhotoStore.swift (paths, names, JPEG, 0600 files).
// SLAPPER_SAFE_MODE=1 turns `capture` into a logged no-op and `requestAccess` into a read of the current state;
// SLAPPER_INTRUDER_DIR / SLAPPER_ICLOUD_DIR redirect the folders (see CameraEnvironment).
import AVFoundation
import Foundation
import SlapCore

public enum CameraAuthorization: String, Sendable, Equatable {
    case notDetermined, authorized, denied, restricted, noCamera
}

public final class IntruderCamera {
    /// Limits of one burst.
    struct Timing: Equatable {
        /// How long a burst waits for a suspended / missing camera (display closed, lid being opened).
        var deviceWait: Double = 5
        /// Per still; a still that takes longer is skipped.
        var shotTimeout: Double = 6
    }

    /// The camera TCC state, or `.noCamera` without a built-in front camera. Never prompts. (It runs a device
    /// discovery: cache it in UI code rather than reading it on every render.)
    public static var authorization: CameraAuthorization { authorization(backend: defaultBackend()) }

    /// User action only (Settings › 防盜 › 「入侵者自拍」 switch or its test button).
    public static func requestAccess() async -> Bool {
        await requestAccess(backend: defaultBackend(), environment: .current)
    }

    /// ~/Pictures/Slapper/Intruders
    public static func defaultDirectory() -> URL {
        IntruderPhotoStore.defaultDirectory(environment: .current,
                                            home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// iCloud Drive/Slapper/Intruders, nil if iCloud Drive is not set up.
    public static func iCloudDirectory() -> URL? {
        IntruderPhotoStore.iCloudDirectory(environment: .current, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// User action only (the 「同時複製到 iCloud Drive」 switch): creates iCloud Drive/Slapper/Intruders now, so a
    /// system question about iCloud Drive access (if macOS asks one) comes while the user is present, not during an
    /// alarm. Returns the folder, nil when iCloud Drive is not set up or the folder cannot be created.
    public static func prepareICloudDirectory() -> URL? {
        guard let dir = iCloudDirectory() else { return nil }
        do {
            try IntruderPhotoStore.ensureDirectory(dir)
            return dir
        } catch {
            return nil
        }
    }

    /// NSCameraUsageDescription is present in the app's Info.plist (without it the camera is never used: TCC
    /// would terminate the app). Always true under SLAPPER_SELFIE_DRY_RUN.
    public static var hasUsageDescription: Bool {
        CameraEnvironment.current.dryRun || AVCameraBackend.hasUsageDescription
    }

    /// A burst is running (the test button can be disabled meanwhile).
    public static var isCapturing: Bool { defaultBackend().gate.isBusy }

    /// Decision lines ("selfie: …"); set before the first capture. Never raw image data.
    public var log: ((String) -> Void)?

    let directory: URL
    let iCloudCopy: URL?
    private let backend: IntruderCameraBackend
    private let environment: CameraEnvironment
    private let clock: CameraClock
    private let date: () -> Date
    private let timeZone: TimeZone
    private let timing: Timing

    public convenience init(directory: URL, iCloudCopy: URL?) {
        let env = CameraEnvironment.current
        self.init(directory: directory, iCloudCopy: iCloudCopy, backend: Self.backend(for: env), environment: env)
    }

    init(directory: URL, iCloudCopy: URL?, backend: IntruderCameraBackend, environment: CameraEnvironment,
         clock: CameraClock = SystemCameraClock.shared, date: @escaping () -> Date = Date.init,
         timeZone: TimeZone = .current, timing: Timing = Timing()) {
        self.directory = directory
        self.iCloudCopy = iCloudCopy
        self.backend = backend
        self.environment = environment
        self.clock = clock
        self.date = date
        self.timeZone = timeZone
        self.timing = timing
    }

    /// Takes `count` stills `interval` seconds apart; returns the saved files (empty if not authorized or no
    /// camera). Never throws to the alarm path.
    ///
    /// count is clamped to 1…10 (≤ 0 takes nothing), interval to 0.5…10 s (non-finite → 1.5) and measured start to
    /// start. Only the local files are returned (the iCloud Drive copies are extra). A still that fails is skipped
    /// (its number is not reused); a taken name moves n up, and the iCloud Drive copy keeps the local name. Cancelling
    /// the calling task ends the burst after the current still. While a burst runs, another call returns [] at once.
    public func capture(count: Int, interval: Double) async -> [URL] {
        let n = Self.clampedCount(count)
        guard n > 0 else { return [] }
        let spacing = Self.clampedInterval(interval)
        if environment.safeMode && !environment.dryRun {
            note("selfie: skipped \(n) (SLAPPER_SAFE_MODE)")
            return []
        }
        let access = backend.accessStatus()
        guard access == .authorized else {
            note("selfie: skipped \(n) (camera \(access.rawValue))")        // never prompts from a trigger
            return []
        }
        guard backend.gate.tryEnter() else {
            note("selfie: skipped \(n) (a burst is already running)")
            return []
        }
        defer { backend.gate.leave() }

        let stamp = IntruderPhotoStore.stamp(date(), timeZone: timeZone)
        guard !Task.isCancelled else {
            note("selfie: cancelled before the camera opened")
            return []
        }
        guard let session = await backend.openSession(wait: timing.deviceWait, log: { [weak self] in self?.note($0) }) else {
            note("selfie: no photo (camera unavailable)")
            return []
        }
        defer { session.close() }

        var saved: [URL] = []
        var copied = 0
        var nextStart = clock.now()
        for i in 1...n {
            if Task.isCancelled { break }
            let delay = nextStart - clock.now()
            if delay > 0 {
                do { try await clock.sleep(delay) } catch { break }
            }
            nextStart = clock.now() + spacing
            guard let raw = await session.takePhoto(timeout: timing.shotTimeout) else {
                note("selfie: still \(i)/\(n) failed")
                continue
            }
            guard let jpeg = IntruderPhotoStore.jpegData(from: raw) else {
                note("selfie: still \(i)/\(n) undecodable (\(raw.count) bytes)")
                continue
            }
            let url: URL
            do {
                url = try IntruderPhotoStore.save(jpeg, in: directory, stamp: stamp, index: i)
            } catch {
                note("selfie: still \(i)/\(n) not saved (\(error))")
                continue
            }
            saved.append(url)
            if let iCloudCopy {
                do {
                    // Same name as the local file unless that name is taken in iCloud Drive too.
                    let n = IntruderPhotoStore.index(inFileName: url.lastPathComponent) ?? i
                    try IntruderPhotoStore.save(jpeg, in: iCloudCopy, stamp: stamp, index: n)
                    copied += 1
                } catch {
                    note("selfie: iCloud Drive copy of \(url.lastPathComponent) failed (\(error))")
                }
            }
        }
        let cancelled = Task.isCancelled ? ", cancelled" : ""
        let cloud = iCloudCopy == nil ? "" : ", iCloud Drive \(copied)"
        note("selfie: saved \(saved.count)/\(n) in \(directory.path)\(cloud)\(environment.dryRun ? ", dry run" : "")\(cancelled)")
        return saved
    }

    // MARK: - Internals (unit-tested with fake backends)

    static func defaultBackend() -> IntruderCameraBackend { backend(for: .current) }

    static func backend(for environment: CameraEnvironment) -> IntruderCameraBackend {
        environment.dryRun ? DryRunCameraBackend.shared : AVCameraBackend.shared
    }

    static func authorization(backend: IntruderCameraBackend) -> CameraAuthorization {
        backend.hasCamera() ? backend.accessStatus() : .noCamera
    }

    /// The prompt only for `.notDetermined` with a camera present, and never under safe mode (without dry run).
    static func requestAccess(backend: IntruderCameraBackend, environment: CameraEnvironment) async -> Bool {
        let status = backend.accessStatus()
        if environment.safeMode && !environment.dryRun { return status == .authorized }
        switch status {
        case .authorized: return true
        case .notDetermined: return backend.hasCamera() ? await backend.requestAccess() : false
        case .denied, .restricted, .noCamera: return false
        }
    }

    static func clampedCount(_ count: Int) -> Int {
        count <= 0 ? 0 : min(count, SettingsLimits.selfieCount.upperBound)
    }

    static func clampedInterval(_ interval: Double) -> Double {
        let range = SettingsLimits.selfieInterval
        guard interval.isFinite else { return AntiTheftSettings().selfieInterval }
        return min(max(interval, range.lowerBound), range.upperBound)
    }

    private func note(_ line: String) { log?(line) }
}

extension IntruderCamera: @unchecked Sendable {}
