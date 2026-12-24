// KeepAwakeSystem.swift — what the Keep Awake guard reads from and does to the system, behind a protocol so the
// guard logic runs against fakes in tests.
//
// Reads (any user): IOPMrootDomain "SleepDisabled", IOPS battery percentage / power source, ProcessInfo
// thermalState, process liveness. The one write is LiveKeepAwakeSystem.setSleepDisabled: `/usr/bin/pmset -a
// disablesleep 0|1`, run only by the root guard. DryRunKeepAwakeSystem (SLAPPER_KEEPAWAKE_DRY_RUN /
// SLAPPER_SAFE_MODE) simulates that write and never starts pmset. SlapSecurity does not depend on SlapHardware, so
// the root-domain read is repeated here (same key as SystemPowerMonitor.sleepDisabled()).
import Darwin
import Foundation
import IOKit
import IOKit.ps

struct KeepAwakeBattery: Equatable {
    var percent: Int
    /// Running on battery (not on AC, so not charging).
    var onBattery: Bool
}

protocol KeepAwakeSystem: AnyObject {
    /// IOPMrootDomain SleepDisabled (nil if unreadable).
    func sleepDisabled() -> Bool?
    /// `pmset -a disablesleep 1|0`; true on success.
    func setSleepDisabled(_ on: Bool) -> Bool
    /// nil without a battery.
    func battery() -> KeepAwakeBattery?
    func thermalState() -> ProcessInfo.ThermalState
    func isAlive(_ pid: pid_t) -> Bool
}

enum KeepAwakeSystemInfo {
    /// IOPMrootDomain "SleepDisabled" (set by pmset disablesleep); read-only.
    static func sleepDisabled() -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return bool(value)
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "yes", "true", "1": return true
            case "no", "false", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    static func battery() -> KeepAwakeBattery? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        let providing = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        var descriptions: [[String: Any]] = []
        if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                if let d = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] {
                    descriptions.append(d)
                }
            }
        }
        return battery(providingType: providing, sources: descriptions)
    }

    /// Pure: the internal battery's percentage and whether the Mac runs on it.
    static func battery(providingType: String?, sources: [[String: Any]]) -> KeepAwakeBattery? {
        guard let b = sources.first(where: { ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType }) else {
            return nil
        }
        guard let current = (b[kIOPSCurrentCapacityKey] as? NSNumber)?.intValue else { return nil }
        let maximum = (b[kIOPSMaxCapacityKey] as? NSNumber)?.intValue ?? 100
        let percent = maximum > 0 ? Int((Double(current) * 100 / Double(maximum)).rounded()) : current
        let onBattery: Bool
        if let providingType {
            onBattery = providingType == kIOPSBatteryPowerValue
        } else {
            onBattery = (b[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue
        }
        return KeepAwakeBattery(percent: max(0, min(100, percent)), onBattery: onBattery)
    }
}

enum KeepAwakeProcess {
    /// kill(pid, 0) == 0 or EPERM (a root guard is alive but not ours to signal).
    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))     // PROC_PIDPATHINFO_MAXSIZE
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// This process's executable, symlinks resolved (what the guard is launched as).
    static func ownExecutablePath() -> String? {
        if let p = executablePath(of: getpid()), FileManager.default.isExecutableFile(atPath: p) { return p }
        guard let u = Bundle.main.executableURL?.resolvingSymlinksInPath(),
              FileManager.default.isExecutableFile(atPath: u.path) else { return nil }
        return u.path
    }

    /// Effective uid/gid of `pid` (works for any pid as root, for our own user's pids otherwise).
    static func owner(of pid: pid_t) -> (uid: uid_t, gid: gid_t)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (info.pbi_uid, info.pbi_gid)
    }

    /// A FIFO reader exists (our guard keeps its FIFO open read-write, so a probe writer never causes EOF).
    static func fifoHasReader(_ path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        return fstat(fd, &st) == 0 && (st.st_mode & S_IFMT) == S_IFIFO
    }

    /// Writes "release\n" to the guard's FIFO. False when nobody listens (ENXIO) or the path is not a FIFO.
    static func sendRelease(_ path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFIFO else { return false }
        let bytes = Array(KeepAwakeGuardCore.releaseCommand.utf8) + [0x0A]
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return n == bytes.count
    }

    /// `pid` is a live guard of this executable (or at least holds our FIFO), not a recycled pid.
    static func isGuard(_ pid: pid_t, fifo: String) -> Bool {
        guard isAlive(pid) else { return false }
        if let path = executablePath(of: pid), let own = ownExecutablePath(), path == own { return true }
        return fifoHasReader(fifo)
    }
}

/// The real system (root guard only for setSleepDisabled).
final class LiveKeepAwakeSystem: KeepAwakeSystem {
    /// pmset normally returns at once; a hung pmset is killed after this many seconds.
    static let pmsetTimeout: TimeInterval = 10
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void) { self.log = log }

    func sleepDisabled() -> Bool? { KeepAwakeSystemInfo.sleepDisabled() }

    func setSleepDisabled(_ on: Bool) -> Bool {
        let args = KeepAwakeScript.pmsetArguments(sleepDisabled: on)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: KeepAwakeScript.pmsetPath)
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do {
            try p.run()
        } catch {
            log("pmset \(args.joined(separator: " ")) could not start: \(error)")
            return false
        }
        if done.wait(timeout: .now() + Self.pmsetTimeout) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 2)
            log("pmset \(args.joined(separator: " ")) timed out")
            return false
        }
        let ok = p.terminationReason == .exit && p.terminationStatus == 0
        log("ran \(KeepAwakeScript.pmsetPath) \(args.joined(separator: " ")): "
            + (ok ? "ok" : "failed (status \(p.terminationStatus))"))
        return ok
    }

    func battery() -> KeepAwakeBattery? { KeepAwakeSystemInfo.battery() }
    func thermalState() -> ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }
    func isAlive(_ pid: pid_t) -> Bool { KeepAwakeProcess.isAlive(pid) }
}

/// Dry run: real reads, simulated SleepDisabled, pmset never started.
final class DryRunKeepAwakeSystem: KeepAwakeSystem {
    private let log: (String) -> Void
    private var simulated: Bool

    init(log: @escaping (String) -> Void) {
        self.log = log
        simulated = KeepAwakeSystemInfo.sleepDisabled() ?? false
    }

    func sleepDisabled() -> Bool? { simulated }

    func setSleepDisabled(_ on: Bool) -> Bool {
        log("dry run: would run \(KeepAwakeScript.pmsetPath) \(KeepAwakeScript.pmsetArguments(sleepDisabled: on).joined(separator: " "))")
        simulated = on
        return true
    }

    func battery() -> KeepAwakeBattery? { KeepAwakeSystemInfo.battery() }
    func thermalState() -> ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }
    func isAlive(_ pid: pid_t) -> Bool { KeepAwakeProcess.isAlive(pid) }
}
