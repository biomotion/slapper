// LineLogger.swift — tiny thread-safe, append-only line logger with local timestamps.
//
// Location: $SLAPPER_LOG_DIR/slapper.log if set, else ~/Library/Logs/Slapper/slapper.log.
// The previous file is rotated to slapper.log.1 once it exceeds `maxBytes` (checked at open).
// Privacy: callers log decisions (peak g, jerk, tier, reason), never raw IMU samples.
import Foundation

final class LineLogger: @unchecked Sendable {
    let fileURL: URL
    private let lock = NSLock()
    private var handle: FileHandle?
    private let echoToStderr: Bool

    static func defaultDirectory(environment env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let dir = env["SLAPPER_LOG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Slapper", isDirectory: true)
    }

    init(directory: URL, fileName: String = "slapper.log", maxBytes: Int = 2_000_000, echoToStderr: Bool = false) {
        fileURL = directory.appendingPathComponent(fileName)
        self.echoToStderr = echoToStderr
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber, size.intValue > maxBytes {
            let old = directory.appendingPathComponent(fileName + ".1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: fileURL, to: old)
        }
        if !fm.fileExists(atPath: fileURL.path) { fm.createFile(atPath: fileURL.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: fileURL)
        _ = try? handle?.seekToEnd()
    }

    deinit { try? handle?.close() }

    func log(_ message: String) {
        let line = Self.timestamp() + " " + message + "\n"
        let data = Data(line.utf8)
        lock.lock()
        defer { lock.unlock() }
        if let handle {
            do { try handle.write(contentsOf: data) } catch { self.handle = nil }   // disk full etc.: stop logging
        }
        if echoToStderr { FileHandle.standardError.write(data) }
    }

    /// "2026-10-09 23:41:07.123" in local time (thread-safe, no formatter objects).
    static func timestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var secs = tv.tv_sec
        var t = tm()
        localtime_r(&secs, &t)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d",
                      Int(t.tm_year) + 1900, Int(t.tm_mon) + 1, Int(t.tm_mday),
                      Int(t.tm_hour), Int(t.tm_min), Int(t.tm_sec), Int(tv.tv_usec) / 1000)
    }
}

/// The app-wide logger (created lazily on first use; never touched by the sentinel process).
let appLog = LineLogger(directory: LineLogger.defaultDirectory(),
                        echoToStderr: ProcessInfo.processInfo.environment["SLAPPER_LOG_STDERR"] == "1")
