import AppKit
import AVFAudio
import Security
import ServiceManagement

/// Writes a startup diagnostic log and (probe builds only) quits itself after a fixed time.
///
/// Log location: $SLAPPER_LOG_DIR if set (e.g. `open --env SLAPPER_LOG_DIR=/path App.app`),
/// otherwise the directory that contains the .app bundle. Nothing is written elsewhere.
/// Auto-quit: Info.plist key `SlapperAutoQuitSeconds` (> 0) or $SLAPPER_AUTOQUIT_SECONDS.
/// SMAppService is only QUERIED here (status) — never register()ed.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var log: StartupLog?
    private var heartbeat: Timer?
    private let launchedAt = Date()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        let dir = env["SLAPPER_LOG_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? Bundle.main.bundleURL.deletingLastPathComponent()
        let log = StartupLog(url: dir.appendingPathComponent("slapper-startup.log"))
        self.log = log

        let info = Bundle.main.infoDictionary ?? [:]
        log.write("=== Slapper startup \(ISO8601DateFormatter().string(from: launchedAt)) ===")
        log.write("pid=\(getpid()) ppid=\(getppid()) uid=\(getuid())")
        log.write("bundlePath=\(Bundle.main.bundlePath)")
        log.write("executablePath=\(Bundle.main.executablePath ?? "nil")")
        log.write("Bundle.main.bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "nil")")
        for key in ["CFBundleName", "CFBundleShortVersionString", "CFBundleVersion",
                    "LSUIElement", "LSMinimumSystemVersion", "SlapperAutoQuitSeconds"] {
            log.write("Info.plist \(key)=\(info[key].map { "\($0)" } ?? "nil")")
        }
        log.write("NSApp.activationPolicy=\(Self.describe(NSApp.activationPolicy()))")
        let status = SMAppService.mainApp.status            // query only
        log.write("SMAppService.mainApp.status=\(status.rawValue) (\(Self.describe(status)))")
        logCodeSignature(log)
        logResources(log)

        // Windows exist only after SwiftUI has built the scenes; check on the next turns of the run loop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, let log = self.log else { return }
            let windows = NSApp.windows.map { "\(type(of: $0))(visible=\($0.isVisible))" }
            log.write("NSApp.windows after 1s: \(windows)")
            log.write("NSApp.activationPolicy after 1s=\(Self.describe(NSApp.activationPolicy()))")
        }

        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let log = self.log else { return }
                log.write(String(format: "heartbeat uptime=%.1fs", Date().timeIntervalSince(self.launchedAt)))
            }
        }

        let autoQuit = env["SLAPPER_AUTOQUIT_SECONDS"].flatMap(Double.init)
            ?? (info["SlapperAutoQuitSeconds"] as? NSNumber)?.doubleValue ?? 0
        if autoQuit > 0 {
            log.write("auto-quit armed: \(autoQuit)s")
            DispatchQueue.main.asyncAfter(deadline: .now() + autoQuit) {
                log.write("auto-quit fired -> NSApp.terminate")
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        log?.write(String(format: "applicationWillTerminate uptime=%.1fs", Date().timeIntervalSince(launchedAt)))
    }

    // MARK: - Diagnostics

    private func logCodeSignature(_ log: StartupLog) {
        var code: SecCode?
        var rc = SecCodeCopySelf([], &code)
        log.write(String(format: "SecCodeCopySelf=0x%08X", rc))
        guard rc == errSecSuccess, let code else { return }
        var staticCode: SecStaticCode?
        rc = SecCodeCopyStaticCode(code, [], &staticCode)
        log.write(String(format: "SecCodeCopyStaticCode=0x%08X", rc))
        guard rc == errSecSuccess, let staticCode else { return }
        var infoCF: CFDictionary?
        rc = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        log.write(String(format: "SecCodeCopySigningInformation=0x%08X", rc))
        if let dict = infoCF as? [String: Any] {
            log.write("signing identifier=\(dict[kSecCodeInfoIdentifier as String] ?? "nil") "
                + "flags=\(dict[kSecCodeInfoFlags as String] ?? "nil") "
                + "teamID=\(dict[kSecCodeInfoTeamIdentifier as String] ?? "nil")")
        }
        var req: SecRequirement?
        rc = SecCodeCopyDesignatedRequirement(staticCode, [], &req)
        log.write(String(format: "SecCodeCopyDesignatedRequirement=0x%08X", rc))
        if rc == errSecSuccess, let req {
            var text: CFString?
            let rc2 = SecRequirementCopyString(req, [], &text)
            log.write(String(format: "SecRequirementCopyString=0x%08X DR=%@", rc2, (text as String?) ?? "nil"))
        }
        rc = SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
        log.write(String(format: "SecStaticCodeCheckValidity=0x%08X", rc))
    }

    private func logResources(_ log: StartupLog) {
        let sounds = Bundle.main.urls(forResourcesWithExtension: nil, subdirectory: "Sounds") ?? []
        log.write("Bundle.main Sounds/: \(sounds.map(\.lastPathComponent).sorted())")
        guard let url = Bundle.main.url(forResource: "ouch", withExtension: "caf", subdirectory: "Sounds") else {
            log.write("Sounds/ouch.caf NOT FOUND via Bundle.main")
            return
        }
        do {
            let file = try AVAudioFile(forReading: url)       // open + read header only; no playback
            log.write("AVAudioFile(Sounds/ouch.caf) OK frames=\(file.length) format=\(file.processingFormat)")
        } catch {
            log.write("AVAudioFile(Sounds/ouch.caf) FAILED: \(error)")
        }
    }

    private static func describe(_ p: NSApplication.ActivationPolicy) -> String {
        switch p {
        case .regular: "regular(0)"
        case .accessory: "accessory(1)"
        case .prohibited: "prohibited(2)"
        @unknown default: "unknown(\(p.rawValue))"
        }
    }

    private static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        @unknown default: "unknown"
        }
    }
}

/// Minimal append-only, line-buffered text log (main-actor only).
@MainActor
final class StartupLog {
    private let handle: FileHandle?

    init(url: URL) {
        FileManager.default.createFile(atPath: url.path, contents: nil)   // truncate per launch
        handle = try? FileHandle(forWritingTo: url)
    }

    func write(_ line: String) {
        let stamped = String(format: "[%.3f] ", ProcessInfo.processInfo.systemUptime) + line + "\n"
        handle?.write(Data(stamped.utf8))
        FileHandle.standardError.write(Data(stamped.utf8))
    }
}
