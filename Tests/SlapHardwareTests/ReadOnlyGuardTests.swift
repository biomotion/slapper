// ReadOnlyGuardTests.swift — static safety checks on SlapHardware sources (docs/ARCHITECTURE.md §11).
//
// The lid angle sensor is READ-ONLY and the USB/power monitors only read the registry and receive notifications.
// These tests scan the source files for API calls that would write device or registry state, so a regression is
// caught by `make test` before anything runs on the Mac. Only the accelerometer files (AccelDriver.swift, the M1
// guarded writer) may write registry properties.
import Foundation
import Testing

private let hardwareDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/SlapHardware", isDirectory: true)

private func swiftFiles(in sub: String) throws -> [URL] {
    let dir = hardwareDir.appendingPathComponent(sub, isDirectory: true)
    guard FileManager.default.fileExists(atPath: dir.path) else { return [] }
    let items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    return items.filter { $0.pathExtension == "swift" }.sorted { $0.path < $1.path }
}

/// Source text without // comments (doc comments may name forbidden APIs to explain the rule).
private func code(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: false)
        .map { line -> Substring in
            if let r = line.range(of: "//") { return line[..<r.lowerBound] }
            return line
        }
        .joined(separator: "\n")
}

/// Calls that write device/registry state or take exclusive access.
private let writeAPIs = [
    "IORegistryEntrySetCFProperty", "IORegistryEntrySetCFProperties", "IOConnectSetCFProperty",
    "IOHIDDeviceSetProperty", "IOHIDDeviceSetReport", "IOHIDDeviceSetReportWithCallback",
    "IOHIDManagerSetProperty", "IOHIDDeviceSetValue", "IOHIDElementSetProperty",
    "kIOHIDOptionsTypeSeizeDevice", "IOServiceOpen", "IOConnectCall",
    "AccelDriver.", "SPUWriteResult",
]

@Suite("SlapHardware read-only guards")
struct ReadOnlyGuardTests {
    @Test("the hardware sources this test guards exist")
    func layout() throws {
        #expect(FileManager.default.fileExists(atPath: hardwareDir.appendingPathComponent("AccelDriver.swift").path))
        #expect(try !swiftFiles(in: "Lid").isEmpty)
        #expect(try !swiftFiles(in: "USB").isEmpty)
        #expect(try !swiftFiles(in: "Power").isEmpty)
    }

    @Test("lid sensor code never writes to the las device or driver", arguments: ["Lid"])
    func lidIsReadOnly(_ sub: String) throws {
        for file in try swiftFiles(in: sub) {
            let text = try code(file)
            for api in writeAPIs {
                #expect(!text.contains(api), "\(file.lastPathComponent) uses \(api): the lid sensor is read-only")
            }
        }
    }

    @Test("USB and power monitors only read the registry", arguments: ["USB", "Power"])
    func monitorsAreReadOnly(_ sub: String) throws {
        // IOAllowPowerChange / IORegisterForSystemPower are allowed (acknowledging sleep is required, not a write).
        for file in try swiftFiles(in: sub) {
            let text = try code(file)
            for api in writeAPIs {
                #expect(!text.contains(api), "\(file.lastPathComponent) uses \(api): monitors are read-only")
            }
            for forbidden in ["IOPMAssertionCreate", "pmset", "IOPMSetSystemPowerSetting", "IOPMSchedulePowerEvent"] {
                #expect(!text.contains(forbidden), "\(file.lastPathComponent) uses \(forbidden): power state is never changed here")
            }
        }
    }
}
