// SensorOwnerMarker.swift — orphan detection for the global accelerometer wake state.
//
// While Slapper keeps the sensor awake, a small JSON file records the owning pid and the ReportInterval
// to restore. A clean stop deletes it. A crash of the app alone is covered by SensorSentinel, which
// restores the sensor (the marker then stays behind, harmlessly). If the app AND the sentinel die
// together (e.g. `killall -9 Slapper`: same executable name) the sensor keeps streaming for nobody; the
// next launch finds a marker whose owner is gone, and restores the recorded value before starting.
//
// Location: ~/Library/Application Support/Slapper/sensor-owner.json (or under SLAPPER_SUPPORT_DIR). Only this
// process writes it.
import Darwin
import Foundation

struct SensorOwnerMarker: Codable, Equatable {
    var pid: Int32
    /// ReportInterval to restore (0 = off); nil until start() has measured the pre-existing rate.
    var restoreIntervalUS: Int32?
    /// Executable path of the owner, so a recycled pid is not mistaken for a live owner.
    var executable: String
    var written: Date

    static let fileName = "sensor-owner.json"

    /// <Application Support>/Slapper/sensor-owner.json. `applicationSupport` is AppEnvironment.applicationSupport
    /// (SLAPPER_SUPPORT_DIR for automated checks, so a check instance never replaces the user's own marker).
    static func defaultURL(applicationSupport: URL? = nil) -> URL {
        let base = applicationSupport
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Slapper", isDirectory: true).appendingPathComponent(fileName)
    }

    static func current(restoreIntervalUS: Int32?) -> SensorOwnerMarker {
        SensorOwnerMarker(pid: getpid(), restoreIntervalUS: restoreIntervalUS,
                          executable: executablePath(of: getpid()) ?? CommandLine.arguments.first ?? "",
                          written: Date())
    }

    static func load(from url: URL) -> SensorOwnerMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SensorOwnerMarker.self, from: data)
    }

    /// Atomic write; creates the folder if needed.
    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    /// Removes the file (also an unreadable one). Returns true if something was removed.
    @discardableResult
    static func remove(at url: URL) -> Bool {
        (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// True if `pid` is a live process running the recorded executable (a recycled pid does not count).
    var ownerAlive: Bool {
        guard pid > 1, kill(pid, 0) == 0 || errno == EPERM else { return false }
        guard let path = Self.executablePath(of: pid) else { return false }
        return path == executable
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))     // PROC_PIDPATHINFO_MAXSIZE
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
