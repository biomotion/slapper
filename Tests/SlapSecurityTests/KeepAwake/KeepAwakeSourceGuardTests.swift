// KeepAwakeSourceGuardTests.swift — static safety checks on Sources/SlapSecurity/KeepAwake (docs/ARCHITECTURE.md
// §5.7, §11): the root guard runs only `/usr/bin/pmset -a disablesleep 0|1`, the admin prompt is built in exactly one
// place, nothing else privileged or power-related is called, and no test in this folder starts enable() or repair.
import Foundation
import Testing

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let sourceDir = repoRoot.appendingPathComponent("Sources/SlapSecurity/KeepAwake", isDirectory: true)
private let testDir = repoRoot.appendingPathComponent("Tests/SlapSecurityTests/KeepAwake", isDirectory: true)

private func swiftFiles(_ dir: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
}

/// Source text without // comments.
private func code(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map { line -> Substring in
            var inString = false
            var prev: Character = " "
            for i in line.indices {
                let ch = line[i]
                if ch == "\"" && prev != "\\" { inString.toggle() }
                if !inString, ch == "/", line.index(after: i) < line.endIndex, line[line.index(after: i)] == "/" {
                    return line[..<i]
                }
                prev = ch
            }
            return line
        }
        .joined(separator: "\n")
}

/// Absolute executable-looking string literals ("/usr/bin/x", "/bin/x", "/sbin/x", "/usr/sbin/x").
private func executableLiterals(_ text: String) -> [String] {
    let re = try! NSRegularExpression(pattern: #""(/(?:usr/)?s?bin/[A-Za-z0-9._-]+)""#)
    return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        Range($0.range(at: 1), in: text).map { String(text[$0]) }
    }
}

@Suite("Keep Awake — source safety guards")
struct KeepAwakeSourceGuardTests {
    @Test("the only executables are /usr/bin/pmset and /usr/bin/osascript")
    func executables() throws {
        let files = try swiftFiles(sourceDir)
        #expect(files.count >= 5)
        var found: Set<String> = []
        for f in files { found.formUnion(executableLiterals(try code(f))) }
        #expect(found == ["/usr/bin/pmset", "/usr/bin/osascript"])
    }

    @Test("\"administrator privileges\" is built only by KeepAwakeScript.doShellScript")
    func adminInOnePlace() throws {
        for f in try swiftFiles(sourceDir) {
            let n = try code(f).components(separatedBy: "administrator privileges").count - 1
            #expect(n == (f.lastPathComponent == "KeepAwakeScript.swift" ? 1 : 0), "\(f.lastPathComponent): \(n)")
        }
    }

    @Test("pmset only ever gets -a disablesleep 0|1")
    func pmsetArguments() throws {
        for f in try swiftFiles(sourceDir) {
            let text = try code(f)
            #expect(!text.contains("\"sleepnow\"") && !text.contains("\"shutdown\"") && !text.contains("\"restart\""))
            #expect(!text.contains("\"schedule\"") && !text.contains("\"repeat\"") && !text.contains("\"displaysleepnow\""))
            let n = text.components(separatedBy: "\"disablesleep\"").count - 1
            #expect(n == (f.lastPathComponent == "KeepAwakeScript.swift" ? 1 : 0), "\(f.lastPathComponent)")
        }
    }

    @Test("no other privileged, power or system-changing API")
    func forbiddenAPIs() throws {
        let forbidden = ["sudo", "IOPMAssertionCreate", "IOPMSetSystemPowerSetting", "IOPMSchedulePowerEvent",
                         "IORegistryEntrySetCFProperty", "IOServiceOpen", "SMAppService", "AuthorizationExecuteWithPrivileges",
                         "launchctl", "killall", "NSAppleScript", "LAContext", "AVCaptureDevice", "setDesktopImageURL",
                         "AudioObjectSetPropertyData", "CGRequestScreenCaptureAccess", "SCShareableContent", "URLSession",
                         "setuid(", "seteuid(", "chmod(", "\"/etc", "\"/Library", "\"/System"]
        for f in try swiftFiles(sourceDir) {
            let text = try code(f)
            for api in forbidden {
                #expect(!text.contains(api), "\(f.lastPathComponent) uses \(api)")
            }
        }
    }

    @Test("signals are only probed (kill(pid, 0)), never sent")
    func killOnlyProbes() throws {
        var probes = 0, calls = 0
        for f in try swiftFiles(sourceDir) {
            let text = try code(f)
            probes += text.components(separatedBy: "kill(pid, 0)").count - 1
            calls += text.components(separatedBy: "kill(").count - 1
        }
        #expect(probes == 1 && calls == 1)
    }

    @Test("the only ownership change is fchown of a file the guard itself just created")
    func chownOnlyOwnFiles() throws {
        var fchowns = 0, chowns = 0
        for f in try swiftFiles(sourceDir) {
            let text = try code(f)
            fchowns += text.components(separatedBy: "fchown(fd, owner.uid, owner.gid)").count - 1
            chowns += text.components(separatedBy: "chown(").count - 1
        }
        #expect(fchowns == 1 && chowns == 1)
    }

    @Test("no Keep Awake test starts enable() or repairAfterReboot()")
    func testsNeverEnable() throws {
        let needles = ["KeepAwakeGuard" + ".enable(", "KeepAwakeGuard" + ".repairAfterReboot(", "perform" + "Enable(",
                       "administrator: " + "true", "KeepAwakeOsascript" + ".run(KeepAwakeScript.",
                       "KeepAwakeOsascript" + ".run(try", "LiveKeepAwake" + "System(", "runGuard" + "Mode("]
        for f in try swiftFiles(testDir) {
            let text = try code(f)
            for n in needles { #expect(!text.contains(n), "\(f.lastPathComponent) contains \(n)") }
        }
    }
}
