// EnergyPolicyTests.swift — the §5.1 / §12 tables (docs/ARCHITECTURE.md): hand-written rows for the corners,
// plus exhaustive sweeps over every feature combination against the tables transcribed independently.
import Foundation
import Testing
@testable import SlapCore

private typealias R = EnergyPolicy.Reason
private let monitoringPhases: Set<AntiTheftPhase> = [.arming, .armed, .alarming]

private func settings(_ edit: (inout SlapperSettings) -> Void = { _ in }) -> SlapperSettings {
    var s = SlapperSettings()
    s.slap.enabled = false                         // every row states what it turns on
    edit(&s)
    return s
}

private func context(_ edit: (inout SystemContext) -> Void = { _ in }) -> SystemContext {
    var c = SystemContext()
    edit(&c)
    return c
}

/// One accelerometer table row: Slap Mode × anti-theft phase × Motion Cues × sleep × lid × Low Power (× lock, slap test).
struct EnergyAccelRow: CustomTestStringConvertible, Sendable {
    var slap = false, phase = AntiTheftPhase.disabled, motionCues = false, asleep = false, lidClosed = false
    var lowPower = false, locked = false, slapTest = false
    var running: Bool, interval: Int32, reasons: [String]

    var testDescription: String {
        "slap=\(slap) phase=\(phase) mc=\(motionCues) asleep=\(asleep) closed=\(lidClosed) lpm=\(lowPower) locked=\(locked) test=\(slapTest)"
    }

    func evaluate() -> AccelRequirement {
        EnergyPolicy.accel(settings { $0.slap.enabled = slap; $0.motionCues.enabled = motionCues },
                           context {
                               $0.antiTheft = phase; $0.asleep = asleep; $0.lidClosed = lidClosed
                               $0.lowPowerMode = lowPower; $0.screenLocked = locked; $0.slapTestActive = slapTest
                           })
    }
}

let energyAccelRows: [EnergyAccelRow] = [
    // Nothing on: off (the interval still says what a start would use).
    EnergyAccelRow(running: false, interval: 1250, reasons: []),
    EnergyAccelRow(phase: .idle, running: false, interval: 1250, reasons: []),
    // Slap Mode alone: 800 Hz — also locked, on battery saver, but not asleep or with the lid closed.
    EnergyAccelRow(slap: true, running: true, interval: 1250, reasons: [R.slap]),
    EnergyAccelRow(slap: true, lowPower: true, locked: true, running: true, interval: 1250, reasons: [R.slap]),
    EnergyAccelRow(slap: true, asleep: true, running: false, interval: 1250, reasons: []),
    EnergyAccelRow(slap: true, lidClosed: true, running: false, interval: 1250, reasons: []),
    // FEATURES 1.3: Slap off, anti-theft on → 100 Hz.
    EnergyAccelRow(phase: .armed, running: true, interval: 10_000, reasons: [R.antiTheft(.armed)]),
    EnergyAccelRow(phase: .arming, running: true, interval: 10_000, reasons: [R.antiTheft(.arming)]),
    EnergyAccelRow(phase: .alarming, lidClosed: true, running: true, interval: 10_000, reasons: [R.antiTheft(.alarming)]),
    EnergyAccelRow(phase: .armed, asleep: true, running: false, interval: 1250, reasons: []),
    // Slap + anti-theft, unlocked (立即啟動防盜): 800 Hz wins.
    EnergyAccelRow(slap: true, phase: .armed, running: true, interval: 1250, reasons: [R.slap, R.antiTheft(.armed)]),
    // Phase C fix: armed with the screen locked (or the lid closed), every touch is a tamper — anti-theft's 100 Hz only,
    // for the hours the Mac may stay armed (§12: 800 Hz costs WindowServer ≈ 2.4 % CPU).
    EnergyAccelRow(slap: true, phase: .armed, locked: true, running: true, interval: 10_000, reasons: [R.antiTheft(.armed)]),
    EnergyAccelRow(slap: true, phase: .arming, locked: true, running: true, interval: 10_000,
             reasons: [R.antiTheft(.arming)]),
    EnergyAccelRow(slap: true, phase: .alarming, locked: true, running: true, interval: 10_000,
             reasons: [R.antiTheft(.alarming)]),
    EnergyAccelRow(slap: true, phase: .armed, lidClosed: true, running: true, interval: 10_000,
             reasons: [R.antiTheft(.armed)]),
    EnergyAccelRow(slap: true, phase: .armed, lidClosed: true, locked: true, running: true, interval: 10_000,
             reasons: [R.antiTheft(.armed)]),
    EnergyAccelRow(slap: true, phase: .idle, locked: true, running: true, interval: 1250, reasons: [R.slap]),
    EnergyAccelRow(slap: true, phase: .idle, lidClosed: true, running: false, interval: 1250, reasons: []),
    // Motion Cues: 100 Hz while its overlay may show (unlocked, no Low Power Mode, lid open).
    EnergyAccelRow(motionCues: true, running: true, interval: 10_000, reasons: [R.motionCues]),
    EnergyAccelRow(motionCues: true, locked: true, running: false, interval: 1250, reasons: []),
    EnergyAccelRow(motionCues: true, lowPower: true, running: false, interval: 1250, reasons: []),
    EnergyAccelRow(motionCues: true, lidClosed: true, running: false, interval: 1250, reasons: []),
    EnergyAccelRow(slap: true, motionCues: true, running: true, interval: 1250, reasons: [R.slap, R.motionCues]),
    EnergyAccelRow(motionCues: true, locked: true, slapTest: true, running: true, interval: 1250, reasons: [R.slapTest]),
    // Onboarding slap test: 800 Hz even with Slap Mode off; never while asleep.
    EnergyAccelRow(slapTest: true, running: true, interval: 1250, reasons: [R.slapTest]),
    EnergyAccelRow(lidClosed: true, slapTest: true, running: true, interval: 1250, reasons: [R.slapTest]),
    EnergyAccelRow(asleep: true, slapTest: true, running: false, interval: 1250, reasons: []),
    // Everything at once.
    EnergyAccelRow(slap: true, phase: .alarming, motionCues: true, slapTest: true, running: true, interval: 1250,
             reasons: [R.slap, R.slapTest, R.antiTheft(.alarming), R.motionCues]),
    EnergyAccelRow(phase: .armed, motionCues: true, running: true, interval: 10_000,
             reasons: [R.antiTheft(.armed), R.motionCues]),
]

@Suite("EnergyPolicy.accel")
struct EnergyAccelTests {
    @Test("the §5.1 table", arguments: energyAccelRows)
    func table(_ row: EnergyAccelRow) {
        #expect(row.evaluate() == AccelRequirement(running: row.running, intervalUS: row.interval, reasons: row.reasons))
    }

    @Test("every combination of slap × phase × motion cues × sleep × lid × low power × lock × slap test")
    func exhaustive() {
        var count = 0
        for slap in [false, true] { for phase in AntiTheftPhase.allCases { for mc in [false, true] {
            for asleep in [false, true] { for closed in [false, true] { for lpm in [false, true] {
                for locked in [false, true] { for test in [false, true] {
                    let row = EnergyAccelRow(slap: slap, phase: phase, motionCues: mc, asleep: asleep, lidClosed: closed,
                                       lowPower: lpm, locked: locked, slapTest: test, running: false, interval: 0, reasons: [])
                    let r = row.evaluate()
                    // The table, transcribed: who needs the sensor and how fast.
                    let wantSlap = slap && !asleep && !closed && !(monitoringPhases.contains(phase) && locked)
                    let wantTest = test && !asleep
                    let wantAntiTheft = monitoringPhases.contains(phase) && !asleep
                    let wantCues = mc && !asleep && !locked && !lpm && !closed
                    #expect(r.running == (wantSlap || wantTest || wantAntiTheft || wantCues), "\(row)")
                    #expect(r.intervalUS == ((wantSlap || wantTest || !r.running) ? 1250 : 10_000), "\(row)")
                    #expect(r.running == !r.reasons.isEmpty, "\(row)")
                    #expect(r.reasons.contains(R.slap) == wantSlap && r.reasons.contains(R.slapTest) == wantTest
                            && r.reasons.contains(R.motionCues) == wantCues, "\(row)")
                    #expect(r.reasons.contains(R.antiTheft(phase)) == wantAntiTheft, "\(row)")
                    if asleep { #expect(!r.running) }
                    count += 1
                }}
            }}}
        }}}
        #expect(count == 2 * 5 * 2 * 2 * 2 * 2 * 2 * 2)
    }

    @Test("the slap interval is advanced.reportIntervalUS (clamped); the lowest interval wins")
    func intervals() {
        func accel(_ us: Int, _ phase: AntiTheftPhase = .disabled, slap: Bool = true) -> Int32 {
            EnergyPolicy.accel(settings { $0.slap.enabled = slap; $0.advanced.reportIntervalUS = us },
                               context { $0.antiTheft = phase }).intervalUS
        }
        #expect(accel(2500) == 2500)
        #expect(accel(2500, .armed) == 2500)
        #expect(accel(20_000) == 20_000)
        #expect(accel(20_000, .armed) == 10_000)                         // anti-theft needs at least 100 Hz
        #expect(accel(100) == 1250)
        #expect(accel(99_999) == 20_000)
        #expect(accel(5000, slap: false) == 5000)                        // off: the rate a start would use
        #expect(accel(5000, .armed, slap: false) == 10_000)
        #expect(EnergyPolicy.accel(SlapperSettings(), SystemContext()) ==
                AccelRequirement(running: true, intervalUS: 1250, reasons: [R.slap]))   // fresh install
    }
}

/// One lid table row.
struct EnergyLidRow: CustomTestStringConvertible, Sendable {
    var label: String
    var settings: SlapperSettings
    var context: SystemContext
    var running: Bool, hz: Double, reasons: [String]
    var testDescription: String { label }
}

private func lidRow(_ label: String, _ s: (inout SlapperSettings) -> Void, _ c: (inout SystemContext) -> Void = { _ in },
                    running: Bool, hz: Double, _ reasons: [String]) -> EnergyLidRow {
    EnergyLidRow(label: label, settings: settings(s), context: context(c), running: running, hz: hz, reasons: reasons)
}

let energyLidRows: [EnergyLidRow] = [
    lidRow("nothing", { _ in }, running: false, hz: 10, []),
    // Each reason on its own.
    lidRow("creak", { $0.lid.creakEnabled = true }, running: true, hz: 30, [R.creak]),
    lidRow("open/close at rest", { $0.lid.openCloseEnabled = true }, running: true, hz: 10, [R.openClose]),
    lidRow("menu bar angle", { $0.general.menuBarDisplay = .lidAngle }, running: true, hz: 10, [R.menuBarAngle]),
    lidRow("menu bar angle, locked", { $0.general.menuBarDisplay = .lidAngle }, { $0.screenLocked = true },
           running: false, hz: 10, []),
    lidRow("lid effects", { $0.lidEffects.enabled = true }, running: true, hz: 30, [R.lidEffects]),
    lidRow("lid effects, style none", { $0.lidEffects.enabled = true; $0.lidEffects.style = .none },
           running: false, hz: 10, []),
    lidRow("lid effects paused by motion cues", { $0.lidEffects.enabled = true; $0.motionCues.enabled = true },
           running: false, hz: 10, []),
    lidRow("lid effects, locked", { $0.lidEffects.enabled = true }, { $0.screenLocked = true }, running: false, hz: 10, []),
    lidRow("lid effects, low power", { $0.lidEffects.enabled = true }, { $0.lowPowerMode = true },
           running: false, hz: 10, []),
    lidRow("anti-theft lid trigger, armed", { _ in }, { $0.antiTheft = .armed }, running: true, hz: 10, [R.antiTheftLid]),
    lidRow("anti-theft lid trigger, alarming", { _ in }, { $0.antiTheft = .alarming }, running: true, hz: 10,
           [R.antiTheftLid]),
    lidRow("anti-theft lid trigger, arming", { _ in }, { $0.antiTheft = .arming }, running: false, hz: 10, []),
    lidRow("anti-theft lid trigger off", { $0.antiTheft.lidTriggers = false }, { $0.antiTheft = .armed },
           running: false, hz: 10, []),
    lidRow("slap lid guard", { $0.slap.enabled = true }, running: true, hz: 10, [R.slapLidGuard]),
    lidRow("slap without lid guard", { $0.slap.enabled = true; $0.advanced.lidMotionGuard = false },
           running: false, hz: 10, []),
    lidRow("slap, lid closed (detector off)", { $0.slap.enabled = true }, { $0.lidClosed = true },
           running: false, hz: 10, []),
    lidRow("slap, lid closed, armed", { $0.slap.enabled = true }, { $0.lidClosed = true; $0.antiTheft = .armed },
           running: true, hz: 10, [R.antiTheftLid]),
    lidRow("slap, armed and locked (detector paused)", { $0.slap.enabled = true },
           { $0.screenLocked = true; $0.antiTheft = .armed }, running: true, hz: 10, [R.antiTheftLid]),
    lidRow("lid effects, low power, run in Low Power Mode", { $0.lidEffects.enabled = true; $0.lidEffects.runInLowPowerMode = true },
           { $0.lowPowerMode = true }, running: true, hz: 30, [R.lidEffects]),
    // Poll rate.
    lidRow("open/close moving", { $0.lid.openCloseEnabled = true }, { $0.lidMoving = true }, running: true, hz: 30,
           [R.openClose]),
    lidRow("open/close at 69.9°", { $0.lid.openCloseEnabled = true }, { $0.lidAngle = 69.9 }, running: true, hz: 30,
           [R.openClose]),
    lidRow("open/close at 70°", { $0.lid.openCloseEnabled = true }, { $0.lidAngle = 70 }, running: true, hz: 10,
           [R.openClose]),
    lidRow("open/close at 110°", { $0.lid.openCloseEnabled = true }, { $0.lidAngle = 110 }, running: true, hz: 10,
           [R.openClose]),
    lidRow("open/close, angle NaN", { $0.lid.openCloseEnabled = true }, { $0.lidAngle = .nan }, running: true, hz: 10,
           [R.openClose]),
    lidRow("open/close, lid closed at 0°", { $0.lid.openCloseEnabled = true }, { $0.lidClosed = true; $0.lidAngle = 0 },
           running: true, hz: 10, [R.openClose]),
    lidRow("open/close, lid closed, starts moving", { $0.lid.openCloseEnabled = true },
           { $0.lidClosed = true; $0.lidAngle = 2; $0.lidMoving = true }, running: true, hz: 30, [R.openClose]),
    lidRow("creak with the lid closed", { $0.lid.creakEnabled = true }, { $0.lidClosed = true; $0.lidAngle = 0 },
           running: true, hz: 30, [R.creak]),
    // Low Power Mode caps at 10 Hz unless creak / effects are on.
    lidRow("low power, open/close moving", { $0.lid.openCloseEnabled = true },
           { $0.lowPowerMode = true; $0.lidMoving = true; $0.lidAngle = 40 }, running: true, hz: 10, [R.openClose]),
    lidRow("low power, creak", { $0.lid.creakEnabled = true; $0.lid.openCloseEnabled = true }, { $0.lowPowerMode = true },
           running: true, hz: 30, [R.creak, R.openClose]),
    // Asleep: off whatever is on.
    lidRow("asleep", {
        $0.lid.creakEnabled = true; $0.lid.openCloseEnabled = true; $0.general.menuBarDisplay = .lidAngle
        $0.lidEffects.enabled = true; $0.slap.enabled = true
    }, { $0.asleep = true; $0.antiTheft = .armed; $0.lidMoving = true }, running: false, hz: 10, []),
    lidRow("everything", {
        $0.lid.creakEnabled = true; $0.lid.openCloseEnabled = true; $0.general.menuBarDisplay = .lidAngle
        $0.lidEffects.enabled = true; $0.slap.enabled = true
    }, { $0.antiTheft = .alarming }, running: true, hz: 30,
       [R.creak, R.openClose, R.menuBarAngle, R.lidEffects, R.antiTheftLid, R.slapLidGuard]),
]

@Suite("EnergyPolicy.lid")
struct EnergyLidTests {
    @Test("the §12 table", arguments: energyLidRows)
    func table(_ row: EnergyLidRow) {
        #expect(EnergyPolicy.lid(row.settings, row.context) ==
                LidRequirement(running: row.running, pollHz: row.hz, reasons: row.reasons))
    }

    @Test("every combination of the lid consumers × sleep × lid × motion × angle × low power × lock × phase")
    func exhaustive() {
        var count = 0
        for creak in [false, true] { for openClose in [false, true] { for angleBar in [false, true] {
            for effects in [false, true] { for slap in [false, true] { for phase in AntiTheftPhase.allCases {
                for asleep in [false, true] { for closed in [false, true] { for moving in [false, true] {
                    for angle in [nil, 30, 100] as [Double?] { for lpm in [false, true] { for locked in [false, true] {
                        let s = settings {
                            $0.lid.creakEnabled = creak; $0.lid.openCloseEnabled = openClose
                            $0.general.menuBarDisplay = angleBar ? .lidAngle : .slapCount
                            $0.lidEffects.enabled = effects; $0.slap.enabled = slap
                        }
                        let c = context {
                            $0.antiTheft = phase; $0.asleep = asleep; $0.lidClosed = closed; $0.lidMoving = moving
                            $0.lidAngle = angle; $0.lowPowerMode = lpm; $0.screenLocked = locked
                        }
                        let r = EnergyPolicy.lid(s, c)
                        let overlays = !lpm && !locked && !asleep && !closed
                        let fx = effects && overlays
                        let guardOn = slap && !asleep && !closed && !(monitoringPhases.contains(phase) && locked)
                        let needed = !asleep && (creak || openClose || (angleBar && !locked) || fx
                                                 || phase == .armed || phase == .alarming || guardOn)
                        #expect(r.running == needed)
                        #expect(r.running == !r.reasons.isEmpty)
                        var hz = 10.0
                        if needed {
                            let low = !closed && (angle ?? 1000) < 70
                            hz = (moving || low || creak || fx) ? 30 : 10
                            if lpm && !(creak || fx) { hz = 10 }
                        }
                        #expect(r.pollHz == hz)
                        count += 1
                    }}}
                }}}
            }}}
        }}}
        #expect(count == 2 * 2 * 2 * 2 * 2 * 5 * 2 * 2 * 2 * 3 * 2 * 2)
    }
}

@Suite("EnergyPolicy: audio idle and overlays")
struct EnergyMiscTests {
    @Test("audio idle suspend follows the power source; out-of-range values are clamped")
    func audioIdle() {
        let d = SlapperSettings()
        #expect(EnergyPolicy.audioIdleSuspend(d, onExternalPower: false) == 30)
        #expect(EnergyPolicy.audioIdleSuspend(d, onExternalPower: true) == 300)
        var s = SlapperSettings()
        s.advanced.audioIdleSuspendOnBattery = 60
        s.advanced.audioIdleSuspendOnAC = 600
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: false) == 60)
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: true) == 600)
        s.advanced.audioIdleSuspendOnBattery = 1
        s.advanced.audioIdleSuspendOnAC = 99_999
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: false) == 5)
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: true) == 3600)
        s.advanced.audioIdleSuspendOnBattery = .nan
        s.advanced.audioIdleSuspendOnAC = .infinity
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: false) == 30)
        #expect(EnergyPolicy.audioIdleSuspend(s, onExternalPower: true) == 300)
    }

    @Test("overlays only with the lid open, unlocked, awake and without Low Power Mode")
    func overlays() {
        for lpm in [false, true] { for locked in [false, true] { for asleep in [false, true] { for closed in [false, true] {
            for power in [false, true] {
                let c = SystemContext(onExternalPower: power, lowPowerMode: lpm, screenLocked: locked, asleep: asleep,
                                      lidClosed: closed, antiTheft: .armed, slapTestActive: true, lidMoving: true,
                                      lidAngle: 50)
                #expect(EnergyPolicy.overlaysAllowed(c) == (!lpm && !locked && !asleep && !closed))
            }
        }}}}
    }

    @Test("Motion Cues and Lid Effects activity (the one mutual exclusion)")
    func activity() {
        let open = SystemContext()
        let both = settings { $0.motionCues.enabled = true; $0.lidEffects.enabled = true }
        #expect(EnergyPolicy.motionCuesActive(both, open))
        #expect(!EnergyPolicy.lidEffectsActive(both, open))
        let fx = settings { $0.lidEffects.enabled = true }
        #expect(EnergyPolicy.lidEffectsActive(fx, open))
        #expect(!EnergyPolicy.lidEffectsActive(fx, context { $0.lowPowerMode = true }))
        for style in LidEffectStyle.allCases {
            #expect(EnergyPolicy.lidEffectsActive(settings { $0.lidEffects.enabled = true; $0.lidEffects.style = style },
                                                  open) == (style != .none))
        }
        #expect(!EnergyPolicy.motionCuesActive(settings { $0.motionCues.enabled = true }, context { $0.screenLocked = true }))
    }

    @Test("Low Power Mode pauses Motion Cues and Lid Effects unless their own switch keeps them on (phase C fix)")
    func lowPowerSwitches() {
        let lpm = context { $0.lowPowerMode = true }
        #expect(!EnergyPolicy.motionCuesActive(settings { $0.motionCues.enabled = true }, lpm))
        #expect(EnergyPolicy.motionCuesActive(settings { $0.motionCues.enabled = true; $0.motionCues.runInLowPowerMode = true }, lpm))
        #expect(!EnergyPolicy.lidEffectsActive(settings { $0.lidEffects.enabled = true }, lpm))
        #expect(EnergyPolicy.lidEffectsActive(settings { $0.lidEffects.enabled = true; $0.lidEffects.runInLowPowerMode = true }, lpm))
        // The switch only lifts Low Power Mode: still not while locked, asleep or with the lid closed.
        for c in [context { $0.lowPowerMode = true; $0.screenLocked = true }, context { $0.lowPowerMode = true; $0.asleep = true },
                  context { $0.lowPowerMode = true; $0.lidClosed = true }] {
            #expect(!EnergyPolicy.motionCuesActive(settings { $0.motionCues.enabled = true; $0.motionCues.runInLowPowerMode = true }, c))
            #expect(!EnergyPolicy.lidEffectsActive(settings { $0.lidEffects.enabled = true; $0.lidEffects.runInLowPowerMode = true }, c))
        }
        // Motion Cues kept on in Low Power Mode keeps its 100 Hz accelerometer.
        let a = EnergyPolicy.accel(settings { $0.motionCues.enabled = true; $0.motionCues.runInLowPowerMode = true }, lpm)
        #expect(a == AccelRequirement(running: true, intervalUS: 10_000, reasons: [R.motionCues]))
        // Defaults: both switches off (ARCHITECTURE §12: paused, with a note).
        #expect(!SlapperSettings().motionCues.runInLowPowerMode && !SlapperSettings().lidEffects.runInLowPowerMode)
    }

    @Test("slap detector: armed / arming / alarming with the screen locked pauses it; unlocked keeps it (phase C fix)")
    func detectorWhileArmed() {
        let s = settings { $0.slap.enabled = true }
        for phase in AntiTheftPhase.allCases {
            let locked = EnergyPolicy.slapDetectorRuns(s, context { $0.antiTheft = phase; $0.screenLocked = true })
            #expect(locked == !monitoringPhases.contains(phase), "\(phase)")
            #expect(EnergyPolicy.slapDetectorRuns(s, context { $0.antiTheft = phase }), "\(phase)")
            #expect(!EnergyPolicy.slapDetectorRuns(s, context { $0.antiTheft = phase; $0.lidClosed = true }), "\(phase)")
        }
    }

    @Test("reason strings are distinct and non-empty")
    func reasons() {
        let all = [R.slap, R.slapTest, R.motionCues, R.creak, R.openClose, R.menuBarAngle, R.lidEffects, R.antiTheftLid,
                   R.slapLidGuard] + AntiTheftPhase.allCases.map(R.antiTheft)
        #expect(Set(all).count == all.count)
        #expect(all.allSatisfy { !$0.isEmpty })
    }
}
