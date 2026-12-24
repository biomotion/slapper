// KeepAwakeFiles.swift — where Keep Awake keeps its files, the guard's state record, and the file operations the
// ROOT guard performs inside the user's folders.
//
//   <Application Support or SLAPPER_SUPPORT_DIR>/Slapper/keepawake-guard.fifo   app → guard ("release"), made by the app
//   <Application Support or SLAPPER_SUPPORT_DIR>/Slapper/keepawake-guard.json   guard state (the RestoreJournal's sibling)
//   <SLAPPER_LOG_DIR or ~/Library/Logs/Slapper>/keepawake-guard.log             guard decisions
//
// Root-safety: the guard never follows a symlink in the last path component (O_NOFOLLOW, rename, unlink), only
// writes into a real directory owned by the app's user (or root) that is not world-writable, creates temp files
// with O_EXCL, and hands what it creates to the app's user (fchown), so the app can remove it later.
import Darwin
import Foundation

struct KeepAwakePaths: Equatable {
    static let fifoName = "keepawake-guard.fifo"
    static let stateName = "keepawake-guard.json"
    static let logName = "keepawake-guard.log"

    var directory: URL
    var logDirectory: URL

    var fifo: URL { directory.appendingPathComponent(Self.fifoName) }
    var state: URL { directory.appendingPathComponent(Self.stateName) }
    var log: URL { logDirectory.appendingPathComponent(Self.logName) }

    /// Same rules as AppEnvironment / LineLogger: SLAPPER_SUPPORT_DIR replaces ~/Library/Application Support,
    /// SLAPPER_LOG_DIR replaces ~/Library/Logs/Slapper.
    static func resolve(environment: [String: String], home: URL) -> KeepAwakePaths {
        let support: URL
        if let dir = nonEmpty(environment["SLAPPER_SUPPORT_DIR"]) {
            support = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        let logs: URL
        if let dir = nonEmpty(environment["SLAPPER_LOG_DIR"]) {
            logs = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            logs = home.appendingPathComponent("Library/Logs/Slapper", isDirectory: true)
        }
        return KeepAwakePaths(directory: support.appendingPathComponent("Slapper", isDirectory: true),
                              logDirectory: logs)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
        return v
    }
}

/// What the guard records (written BEFORE it changes SleepDisabled, removed after it has restored it).
struct KeepAwakeGuardState: Codable, Equatable {
    enum Phase: String, Codable {
        /// About to run `disablesleep 1` (or deciding).
        case starting
        /// Holding: SleepDisabled is on, waiting for release / app exit / low battery / heat.
        case holding
        /// Running `disablesleep 0`.
        case releasing
        /// `disablesleep 0` failed: the app should offer the repair button.
        case restoreFailed
    }

    var guardPID: Int32
    var appPID: Int32
    var startedAt: Date
    /// SleepDisabled when the guard started (nil = unreadable).
    var sleepDisabledBefore: Bool?
    /// The guard runs `disablesleep 0` when it ends: it switched SleepDisabled on itself, or adopted the value a
    /// dead guard of ours left on. False when the user had switched it on themselves (left as it was).
    var restoreOnExit: Bool
    var adopted: Bool
    var phase: Phase
}

enum KeepAwakeStateFile {
    static let maxSize = 64 * 1024

    static func encode(_ state: KeepAwakeGuardState) -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(state)) ?? Data()
    }

    static func decode(_ data: Data) -> KeepAwakeGuardState? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(KeepAwakeGuardState.self, from: data)
    }

    /// Reads a regular file (never through a final symlink), at most `maxSize` bytes.
    static func load(_ path: String) -> KeepAwakeGuardState? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size <= maxSize else { return nil }
        var data = Data(count: Int(st.st_size))
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard n == Int(st.st_size) else { return nil }
        return decode(data)
    }
}

/// File operations of the guard (they run as root in production).
enum KeepAwakeFiles {
    typealias Owner = (uid: uid_t, gid: gid_t)

    /// A real directory (not a symlink), owned by `owner` or root, not writable by everyone.
    static func isTrustedDirectory(_ path: String, owner: uid_t) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard st.st_uid == owner || st.st_uid == 0 else { return false }
        return st.st_mode & S_IWOTH == 0
    }

    static func parentIsTrusted(_ path: String, owner: uid_t) -> Bool {
        isTrustedDirectory((path as NSString).deletingLastPathComponent, owner: owner)
    }

    /// Temp file (O_EXCL, O_NOFOLLOW) + rename; the result belongs to `owner`. False on any failure.
    @discardableResult
    static func writeAtomically(_ data: Data, to path: String, owner: Owner) -> Bool {
        guard parentIsTrusted(path, owner: owner.uid) else { return false }
        let tmp = path + ".tmp-\(getpid())"
        unlink(tmp)
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return false }
        handOver(fd, to: owner)
        let n = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let ok = n == data.count && fsync(fd) == 0
        close(fd)
        guard ok, rename(tmp, path) == 0 else {
            unlink(tmp)
            return false
        }
        return true
    }

    /// Opens (creating if needed) a log file for appending; -1 if unsafe or impossible.
    static func openLog(_ path: String, owner: Owner) -> Int32 {
        guard parentIsTrusted(path, owner: owner.uid) else { return -1 }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return -1 }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { close(fd); return -1 }
        if st.st_uid == 0 { handOver(fd, to: owner) }
        return fd
    }

    enum FIFOError: Error, Equatable {
        case missing
        case notAFIFO
        case wrongOwner
        case openFailed(Int32)
    }

    /// The app's FIFO, opened read-write (the guard is its own writer, so readers never see EOF) and non-blocking.
    /// Must be a FIFO owned by `owner` (or root); a symlink is refused.
    static func openFIFO(_ path: String, owner: uid_t) -> Result<Int32, FIFOError> {
        let fd = open(path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let e = errno
            if e == ENOENT { return .failure(.missing) }
            if e == ELOOP { return .failure(.notAFIFO) }
            return .failure(.openFailed(e))
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFIFO else { close(fd); return .failure(.notAFIFO) }
        guard st.st_uid == owner || st.st_uid == 0 else { close(fd); return .failure(.wrongOwner) }
        return .success(fd)
    }

    /// unlink (never follows a symlink); only regular files.
    static func removeFile(_ path: String) {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        unlink(path)
    }

    /// As root: give a file we created to the app's user.
    private static func handOver(_ fd: Int32, to owner: Owner) {
        guard geteuid() == 0, owner.uid != 0 else { return }
        _ = fchown(fd, owner.uid, owner.gid)
    }
}

/// Splits FIFO bytes into lines; a line longer than `maxPending` bytes is truncated (a garbage writer cannot grow
/// memory, and only an exact "release" line counts).
struct KeepAwakeLineBuffer {
    static let maxPending = 1024
    private var pending: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [String] {
        var lines: [String] = []
        for b in bytes {
            if b == 0x0A {
                lines.append(String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                pending.removeAll(keepingCapacity: true)
            } else if pending.count < Self.maxPending {
                pending.append(b)
            }
        }
        return lines
    }
}
