// SilentScenarioTests.swift — the checkpoint-C silent check shape (lock, tamper, tamper, unlock under SAFE_MODE) run
// in-process with the PRODUCTION timer (DispatchSourceTimer on the main queue) and MonotonicClock. The desktop
// backend reads the real screens but its setter never forwards (any attempt is recorded and fails the test); the
// volume adapter only records. Nothing changes on this Mac.
import AppKit
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

/// Real reads, no writes: setPicture is recorded and refused.
@MainActor
final class ReadOnlyDesktopBackend: DesktopPictureBackend {
    let real = WorkspaceDesktopBackend()
    var writeAttempts = 0
    func screens() -> [DesktopScreen] { real.screens() }
    func picture(for screenID: String) -> DesktopPicture? { real.picture(for: screenID) }
    func setPicture(_ picture: DesktopPicture, for screenID: String) throws {
        writeAttempts += 1
        throw RuntimeFakeError()
    }
}

final class RecordingSystemVolume: SystemVolumeOverriding {
    var calls: [String] = []
    func snapshot() -> VolumeRecord? { calls.append("snapshot"); return nil }
    func override() throws { calls.append("override") }
    func restore(_ record: VolumeRecord) throws { calls.append("restore") }
}

@MainActor
func waitForPhase(_ phase: AntiTheftPhase, _ c: AntiTheftController, timeout: Double = 4) async -> Bool {
    let end = MonotonicClock.now() + timeout
    while c.phase != phase, MonotonicClock.now() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    return c.phase == phase
}

/// lock → armed (real timer) → tamper → tamper (+1.2 s) → alarm timeout (real timer) → unlock, under SAFE_MODE.
@MainActor
func runSilentScenario(machine makeMachine: (AntiTheftSettings) -> any AntiTheftStateMachine, maxAlarmSeconds: Double,
                       label: String) async throws {
    let folder = RuntimeTempFolder("SlapSecuritySilent")
    let journalURL = folder.path("support/Slapper/restore-journal.json")
    let desktop = ReadOnlyDesktopBackend()
    let swapper = WallpaperSwapper(journalURL: journalURL, backend: desktop, disabledReason: "SLAPPER_SAFE_MODE",
                                   notificationCenter: NotificationCenter(), notificationQueue: nil)
    let events = RuntimeEventLog()
    let volume = RecordingSystemVolume()
    var lines: [String] = []
    var settings = antiTheftOn { $0.selfieEnabled = true; $0.keepAwakeLidClosed = true }
    settings.armingDelay = 0.3
    settings.maxAlarmSeconds = maxAlarmSeconds
    let effectors = AntiTheftEffectors(sound: FakeAlarmSound(events), volume: volume, monitorTamper: { _ in },
                                       takeSelfies: { _, _ in events.add("selfies") },
                                       keepAwake: { _ in events.add("keepAwake") },
                                       log: { lines.append($0) })
    let c = AntiTheftController(settings: settings, effectors: effectors, wallpaper: swapper, journalURL: journalURL,
                                machine: makeMachine(settings), timer: MainQueueDeadlineTimer(), clock: MonotonicClock.now,
                                disabledReason: "SLAPPER_SAFE_MODE")
    var phases: [AntiTheftPhase] = []
    c.onPhaseChange = { phases.append($0) }

    c.handle(.screenLocked)
    #expect(c.phase == .arming)
    #expect(await waitForPhase(.armed, c))                                       // fired by the real timer
    try await Task.sleep(nanoseconds: 2_200_000_000)                        // settling period
    c.handle(.tamper(.motion(peakG: 0.21, tiltDegrees: 1.2)))
    #expect(c.phase == .alarming && c.level == 1)
    try await Task.sleep(nanoseconds: 1_200_000_000)
    c.handle(.tamper(.lidMoved(degrees: 6.5)))
    #expect(c.level == 2)
    #expect(await waitForPhase(.armed, c, timeout: maxAlarmSeconds + 4))        // maxAlarmSeconds, real timer
    c.handle(.screenUnlocked)
    #expect(c.phase == .idle)

    for line in lines { print("\(label): \(line)") }
    #expect(phases == [.arming, .armed, .alarming, .armed, .idle])
    #expect(desktop.writeAttempts == 0 && volume.calls.isEmpty)
    #expect(events.count("selfies") == 0 && events.count("keepAwake") == 0)
    #expect(events.events.contains("siren.start(1)") && events.events.contains("siren.level(2)"))
    #expect(!FileManager.default.fileExists(atPath: journalURL.path))
    for fragment in ["swapWallpaper: no-op", "overrideSystemVolume: no-op", "takeSelfies count=3 interval=1.5: no-op",
                     "keepAwake true: no-op", "restoreSystemVolume: no-op", "restoreWallpaper: no-op", "keepAwake false: no-op"] {
        #expect(lines.contains { $0.contains(fragment) }, "missing \(fragment)")
    }
}

@Suite("Silent scenario (production timer, SAFE_MODE, read-only backends)")
struct SilentScenarioTests {
    @MainActor @Test("lock → armed → alarming 1→2 → timeout → unlock, every system change a logged no-op",
                     .timeLimit(.minutes(1)))
    func scenario() async throws {
        try await runSilentScenario(machine: { ReferenceAntiTheftMachine(config: AntiTheftConfig(settings: $0), enabled: true) },
                                    maxAlarmSeconds: 2.5, label: "silent-scenario")
    }
}
