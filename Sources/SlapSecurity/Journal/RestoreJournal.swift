// RestoreJournal.swift — every system-state change Slapper makes (alarm volume override, wallpaper swap,
// keep-awake) is journaled BEFORE it is made and removed only after it has been undone (a record whose device or
// screen is not connected stays until it is back). On launch, a journal whose
// owner pid is dead is restored first (crash / kill -9 recovery), like the accelerometer's SensorOwnerMarker.
// See docs/ARCHITECTURE.md §11.
//
// File: <Application Support>/Slapper/restore-journal.json (SLAPPER_SUPPORT_DIR replaces Application Support;
// SLAPPER_RESTORE_JOURNAL=<file> names the file directly, for automated checks). Written atomically (temp file
// created 0600 in the same folder, fsync, rename), so a crash leaves either the old or the new journal, never a
// torn one. Several owners update their own fields through `update(at:)` (the controller: volume and keep-awake;
// WallpaperSwapper: wallpapers), all on the main actor.
import Darwin
import Foundation

/// The original desktop picture of one screen.
public struct WallpaperRecord: Codable, Sendable, Equatable {
    /// OverlayScreens.identifier (display UUID); restore matches screens by it.
    public var screenID: String
    public var imageURL: URL
    /// NSWorkspace desktop image options, stored as plain values (scaling, allowClipping, fillColor RGBA).
    public var scaling: Int?
    public var allowClipping: Bool?
    public var fillColorRGBA: [Double]?
    /// The alarm picture we put on this screen. Restore skips (and forgets) a screen whose picture is no longer
    /// this one: the user chose a new wallpaper since, which must not be reverted. nil = unknown (always restore).
    public var appliedURL: URL? = nil

    public init(screenID: String, imageURL: URL, scaling: Int? = nil, allowClipping: Bool? = nil, fillColorRGBA: [Double]? = nil) {
        self.screenID = screenID; self.imageURL = imageURL; self.scaling = scaling; self.allowClipping = allowClipping
        self.fillColorRGBA = fillColorRGBA
    }
}

/// Original system output state (mirrors SlapAudio.OutputVolumeState; kept separate so SlapSecurity does not
/// depend on SlapAudio).
public struct VolumeRecord: Codable, Sendable, Equatable {
    public var deviceUID: String
    public var volume: Float
    public var muted: Bool
    /// Per-channel volumes ("1", "2") of a device without a main-element control (left / right balance); nil for
    /// main-element devices and in older journals (then `volume` is restored on every channel).
    public var channelVolumes: [String: Float]? = nil
    public init(deviceUID: String, volume: Float, muted: Bool) { self.deviceUID = deviceUID; self.volume = volume; self.muted = muted }

    public init(deviceUID: String, volume: Float, muted: Bool, channelVolumes: [String: Float]?) {
        self.init(deviceUID: deviceUID, volume: volume, muted: muted)
        self.channelVolumes = channelVolumes
    }
}

/// A volume record could not be restored because its output device is not connected (the record stays journaled).
public enum VolumeRestoreError: Error, Equatable {
    case deviceNotFound(String)
}

public struct RestoreJournal: Codable, Sendable, Equatable {
    public var ownerPID: Int32
    public var createdAt: Date
    public var volume: VolumeRecord?
    public var wallpapers: [WallpaperRecord]
    /// We switched `pmset disablesleep` on (KeepAwakeGuard) and have not switched it off yet.
    public var keepAwakeActive: Bool
    /// Executable path of the owner, so a recycled pid is not mistaken for a live owner (nil in old journals).
    public var ownerExecutable: String? = nil
    /// Originals of further output devices (`volume` holds the first): the default output changed while the alarm
    /// sounded, or a device whose record waits to be restored is not connected. nil when there are none (and in
    /// older journals).
    public var additionalVolumes: [VolumeRecord]? = nil

    public init(ownerPID: Int32, createdAt: Date = Date(), volume: VolumeRecord? = nil, wallpapers: [WallpaperRecord] = [],
                keepAwakeActive: Bool = false) {
        self.ownerPID = ownerPID; self.createdAt = createdAt; self.volume = volume; self.wallpapers = wallpapers
        self.keepAwakeActive = keepAwakeActive
    }

    public var isEmpty: Bool { volumeRecords.isEmpty && wallpapers.isEmpty && !keepAwakeActive }

    /// Every journaled output original, one per device UID (`volume` first, then `additionalVolumes`). Setting it
    /// stores the first in `volume` and the rest in `additionalVolumes` (nil when there is no second).
    public var volumeRecords: [VolumeRecord] {
        get { (volume.map { [$0] } ?? []) + (additionalVolumes ?? []) }
        set {
            volume = newValue.first
            let rest = Array(newValue.dropFirst())
            additionalVolumes = rest.isEmpty ? nil : rest
        }
    }

    /// The journaled original of this output device.
    public func volumeRecord(for deviceUID: String) -> VolumeRecord? {
        volumeRecords.first { $0.deviceUID == deviceUID }
    }
}

public enum RestoreJournalStore {
    public static let fileName = "restore-journal.json"

    /// What is at a journal path.
    public enum Contents: Equatable {
        case missing
        /// The file exists but does not decode (kept for inspection, never silently trusted).
        case unreadable
        case journal(RestoreJournal)
    }

    /// ~/Library/Application Support/Slapper/restore-journal.json (see the file comment for the overrides).
    public static func defaultURL() -> URL {
        defaultURL(environment: ProcessInfo.processInfo.environment)
    }

    /// <applicationSupport>/Slapper/restore-journal.json (the app passes AppEnvironment.applicationSupport).
    public static func url(applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("Slapper", isDirectory: true).appendingPathComponent(fileName)
    }

    public static func load(from url: URL) -> RestoreJournal? {
        if case .journal(let j) = contents(of: url) { return j }
        return nil
    }

    public static func contents(of url: URL) -> Contents {
        guard let data = try? Data(contentsOf: url) else {
            return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        guard let journal = try? decoder().decode(RestoreJournal.self, from: data) else { return .unreadable }
        return .journal(journal)
    }

    /// Atomic write (0600). An empty journal removes the file.
    public static func save(_ journal: RestoreJournal, to url: URL) throws {
        if journal.isEmpty {
            remove(at: url)
            return
        }
        try writeAtomically(try encoder().encode(journal), to: url)
        noteWritten(url)
    }

    @discardableResult
    public static func remove(at url: URL) -> Bool {
        (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// kill(pid, 0) == 0 or EPERM.
    public static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }          // 0 / -1 would address process groups
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Read-modify-write of the journal at `url`, owned by this process afterwards (ownerPID, ownerExecutable;
    /// createdAt is kept while the journal has entries). An unreadable file is moved aside first, never
    /// overwritten. Returns the journal as saved (empty = file removed).
    @discardableResult
    public static func update(at url: URL, _ body: (inout RestoreJournal) -> Void) throws -> RestoreJournal {
        // Whole seconds: the file stores ISO 8601 without fractions, so the returned value equals what is on disk.
        let fresh = RestoreJournal(ownerPID: getpid(), createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)))
        var journal: RestoreJournal
        switch contents(of: url) {
        case .journal(let existing):
            journal = existing.isEmpty ? fresh : existing
        case .unreadable:
            _ = moveAside(url)
            journal = fresh
        case .missing:
            journal = fresh
        }
        body(&journal)
        journal.ownerPID = getpid()
        journal.ownerExecutable = currentExecutable
        try save(journal, to: url)
        return journal
    }

    /// True if the journal's owner is a live process other than a recycled pid: a live pid that runs a different
    /// executable than recorded, or this very process when it never wrote the journal (the pid was recycled to
    /// us), counts as dead.
    public static func ownerAlive(_ journal: RestoreJournal, at url: URL) -> Bool {
        ownerAlive(journal, currentPID: getpid(), wroteHere: wasWrittenByThisProcess(url), executableOf: executablePath(of:))
    }

    /// Renames an unreadable journal to restore-journal.unreadable-<timestamp>.json; returns the new URL.
    @discardableResult
    public static func moveAside(_ url: URL) -> URL? {
        let stamp = Int(Date().timeIntervalSince1970)
        let base = url.deletingPathExtension().lastPathComponent
        let target = url.deletingLastPathComponent().appendingPathComponent("\(base).unreadable-\(stamp)-\(getpid()).json")
        return rename(url.path, target.path) == 0 ? target : nil
    }

    // MARK: - Internal

    static func defaultURL(environment env: [String: String]) -> URL {
        if let file = nonEmpty(env["SLAPPER_RESTORE_JOURNAL"]) {
            return URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
        }
        let base: URL
        if let dir = nonEmpty(env["SLAPPER_SUPPORT_DIR"]) {
            base = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support",
                                                                                          isDirectory: true)
        }
        return url(applicationSupport: base)
    }

    static func ownerAlive(_ journal: RestoreJournal, currentPID: Int32, wroteHere: Bool,
                           executableOf: (Int32) -> String?) -> Bool {
        if journal.ownerPID == currentPID { return wroteHere }
        guard isAlive(journal.ownerPID) else { return false }
        guard let recorded = journal.ownerExecutable, !recorded.isEmpty else { return true }
        guard let running = executableOf(journal.ownerPID) else { return true }   // e.g. EPERM: assume alive
        return running == recorded
    }

    static func encoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        return enc
    }

    static func decoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    /// Temp file created with O_EXCL and mode 0600 in the destination folder, fully written, fsynced, renamed
    /// over the destination, then the folder is fsynced. The file never exists with wider permissions.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        var renamed = false
        defer { if !renamed { unlink(tmp.path) } }
        do {
            defer { close(fd) }
            try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                guard let base = buf.baseAddress else { return }
                var offset = 0
                while offset < buf.count {
                    let n = write(fd, base + offset, buf.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw posixError()
                    }
                    offset += n
                }
            }
            guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw posixError() }
        }
        guard rename(tmp.path, url.path) == 0 else { throw posixError() }
        renamed = true
        let dfd = open(dir.path, O_RDONLY | O_CLOEXEC)
        if dfd >= 0 { _ = fsync(dfd); close(dfd) }
    }

    static func executablePath(of pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))     // PROC_PIDPATHINFO_MAXSIZE
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static let currentExecutable: String? = executablePath(of: getpid())

    // Journal paths this process has written (a journal naming our pid that we never wrote is a recycled pid).
    private static let writtenLock = NSLock()
    nonisolated(unsafe) private static var written: Set<String> = []

    static func noteWritten(_ url: URL) {
        writtenLock.lock(); defer { writtenLock.unlock() }
        written.insert(url.standardizedFileURL.path)
    }

    static func wasWrittenByThisProcess(_ url: URL) -> Bool {
        writtenLock.lock(); defer { writtenLock.unlock() }
        return written.contains(url.standardizedFileURL.path)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }
}
