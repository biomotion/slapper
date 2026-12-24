// RealMachineIntegrationTests.swift — the controller driving SlapCore's real AntiTheftMachine (C-security-core)
// with the same fakes. Opt-in with SLAPSECURITY_REAL_MACHINE=1 because this package was built in parallel with the
// machine (a stub that fatalErrors until C-security-core lands); C-app runs it once after merging:
//   SLAPSECURITY_REAL_MACHINE=1 make test HERMETIC=1
// Assertions are outcomes (phases, journal, fakes restored), not the machine's exact action lists.
import Foundation
import SlapCore
import Testing
@testable import SlapSecurity

@MainActor
private func realHarness(_ settings: AntiTheftSettings) -> (ControllerHarness, AntiTheftController) {
    let h = ControllerHarness(settings: settings)
    var lines: [String] = []
    let effectors = AntiTheftEffectors(
        sound: h.sound, volume: h.volume,
        monitorTamper: { [unowned h] on in h.tamperMonitor.append(on) },
        takeSelfies: { [unowned h] c, i in h.selfies.append((c, i)) },
        keepAwake: { [unowned h] on in h.keepAwake.append(on) },
        log: { lines.append($0) })
    let c = AntiTheftController(settings: settings, effectors: effectors, wallpaper: h.swapper, journalURL: h.journalURL,
                                machine: AntiTheftMachine(config: AntiTheftConfig(settings: settings), enabled: settings.enabled),
                                timer: h.timer, clock: { [unowned h] in h.clock.now }, disabledReason: nil)
    return (h, c)
}

@Suite("AntiTheftController × real AntiTheftMachine",
       .enabled(if: ProcessInfo.processInfo.environment["SLAPSECURITY_REAL_MACHINE"] == "1",
                "set SLAPSECURITY_REAL_MACHINE=1 to run on this Mac"))
struct RealMachineIntegrationTests {
    @MainActor @Test("lock → armed → touched twice → unlock: louder, then everything restored")
    func fullCycle() throws {
        let (h, c) = realHarness(antiTheftOn { $0.selfieEnabled = true; $0.keepAwakeLidClosed = true })
        c.handle(.screenLocked)
        #expect(c.phase == .arming)
        h.timer.fireNow(clock: h.clock)
        #expect(c.phase == .armed)
        #expect(h.journal?.wallpapers.count == 2 && h.tamperMonitor.last == true && h.keepAwake == [true])
        h.clock.now += 3
        c.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 2)))
        #expect(c.phase == .alarming && c.level == 1 && h.volume.journaledAtOverride.first??.volume == 0.3)
        #expect(h.selfies.count == 1)
        h.clock.now += 1.5
        c.handle(.tamper(.motion(peakG: 0.3, tiltDegrees: 2)))
        #expect(c.level == 2)
        c.handle(.screenUnlocked)
        #expect(c.phase == .idle && !c.hasActiveChanges && !h.journalExists)
        #expect(h.volume.restored.count == 1 && h.keepAwake == [true, false] && h.tamperMonitor.last == false)
        for (id, original) in h.originals { #expect(h.desktop.pictures[id]?.url == original) }
    }

    @MainActor @Test("alarm timeout re-arms with the volume restored; disable restores the rest")
    func timeoutThenDisable() throws {
        let (h, c) = realHarness(antiTheftOn { $0.maxAlarmSeconds = 30 })
        c.handle(.screenLocked)
        h.timer.fireNow(clock: h.clock)
        h.clock.now += 3
        c.handle(.tamper(.lidMoved(degrees: 6)))
        #expect(c.phase == .alarming)
        for _ in 0..<5 where c.phase == .alarming { h.timer.fireNow(clock: h.clock) }
        #expect(c.phase == .armed && h.volume.restored.count == 1 && h.journal?.volume == nil)
        c.apply(AntiTheftSettings())
        #expect(c.phase == .disabled && !h.journalExists && !c.hasActiveChanges)
    }

    @MainActor @Test("silent scenario with the production timer (SAFE_MODE, read-only backends)", .timeLimit(.minutes(1)))
    func silentScenario() async throws {
        try await runSilentScenario(machine: { AntiTheftMachine(config: AntiTheftConfig(settings: $0), enabled: true) },
                                    maxAlarmSeconds: 10, label: "silent-scenario-real-machine")
    }

    @MainActor @Test("shutdown while alarming leaves no journal behind")
    func shutdown() {
        let (h, c) = realHarness(antiTheftOn())
        c.handle(.armNow)
        h.timer.fireNow(clock: h.clock)
        h.clock.now += 3
        c.handle(.tamper(.motion(peakG: 0.5, tiltDegrees: 10)))
        c.shutdown()
        #expect(!h.journalExists && !c.hasActiveChanges && h.volume.restored.count == 1)
    }
}
