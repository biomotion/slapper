// AntiTheftMachineTests.swift — the full transition table (every phase × every input, with the exact action
// lists), plus the timing rules: arming delay (unlock inside it), the 2 s settle window, level escalation
// (1 s spacing, capped at 4), the alarm timeout back to armed, enable(false) restoring everything, late timers,
// config-conditional actions, trigger-source filters, sanitised configs and the checkpoint-C script
// (lock@2, tamper@15, tamper@16.5, unlock@20 with a 10 s delay).
import Foundation
import Testing
@testable import SlapCore

private let restores = AntiTheftMachine.restoreActions
private let disarmed = restores + [.playCue(EventKey.alarmDisarmed)]
/// A disarm during the countdown (never armed): every restore, but no disarm cue.
private let countdownDisarmed = restores
private let armedActions: [AntiTheftAction] = [.monitorTamper(true), .swapWallpaper, .keepAwake(true),
                                                .playCue(EventKey.alarmArmed)]
private let alarmActions: [AntiTheftAction] = [.overrideSystemVolume, .startSiren(level: 1),
                                                .takeSelfies(count: 3, interval: 1.5)]
private let motion = TamperReason.motion(peakG: 0.3, tiltDegrees: 0.5)
private let lid = TamperReason.lidMoved(degrees: 6)

/// One row of the transition table.
private struct Row {
    var input: AntiTheftInput
    var at: Double? = nil
    var phase: AntiTheftPhase
    var effects: [AntiTheftAction]
    var level: Int? = nil
    var deadline: Double?? = .none
}

private func check(_ start: AntiTheftPhase, _ rows: [Row], config: AntiTheftConfig = secFullConfig()) {
    for row in rows {
        var m = secMachine(in: start, config: config)
        #expect(m.phase == start)
        let t = row.at ?? SecTimeline.probe(start)
        let actions = m.handle(row.input, at: t)
        let label = "\(start) + \(row.input) @\(t)"
        #expect(m.phase == row.phase, "\(label): phase \(m.phase)")
        #expect(secEffects(actions) == row.effects, "\(label): \(secEffects(actions))")
        if let level = row.level { #expect(m.level == level, "\(label): level \(m.level)") }
        if case .some(let d) = row.deadline { #expect(m.nextDeadline == d, "\(label): deadline \(String(describing: m.nextDeadline))") }
        // A phase change is always logged, and the log line comes first.
        if m.phase != start {
            #expect(actions.first.map { if case .log = $0 { true } else { false } } == true, "\(label): \(actions)")
        }
        if m.phase != .alarming { #expect(m.level == 0, "\(label)") }
    }
}

private let everyTamper: [TamperReason] = [motion, lid, .powerUnplugged, .usbChanged]

@Suite("AntiTheftMachine transition table")
struct AntiTheftMachineTableTests {
    @Test("disabled: only enable(true) leaves; enable(false) still sends every restore")
    func disabled() {
        var rows: [Row] = [
            Row(input: .enable(true), phase: .idle, effects: [], deadline: .some(nil)),
            Row(input: .enable(false), phase: .disabled, effects: restores),
            Row(input: .screenLocked, phase: .disabled, effects: [], deadline: .some(nil)),
            Row(input: .screenUnlocked, phase: .disabled, effects: []),
            Row(input: .armNow, phase: .disabled, effects: [], deadline: .some(nil)),
            Row(input: .ownerAuthenticated, phase: .disabled, effects: []),
            Row(input: .tick, phase: .disabled, effects: []),
        ]
        rows += everyTamper.map { Row(input: .tamper($0), phase: .disabled, effects: []) }
        check(.disabled, rows)
    }

    @Test("idle: lock (armOnLock) and Arm now start arming with deadline now + armingDelay")
    func idle() {
        var rows: [Row] = [
            Row(input: .enable(true), phase: .idle, effects: []),
            Row(input: .enable(false), phase: .disabled, effects: restores),
            Row(input: .screenLocked, phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .screenUnlocked, phase: .idle, effects: []),
            Row(input: .armNow, phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .ownerAuthenticated, phase: .idle, effects: []),
            Row(input: .tick, phase: .idle, effects: [], deadline: .some(nil)),
        ]
        rows += everyTamper.map { Row(input: .tamper($0), phase: .idle, effects: []) }
        check(.idle, rows)
        // armOnLock off: locking does nothing, Arm now still arms.
        let noAuto = secFullConfig { $0.armOnLock = false }
        check(.idle, [Row(input: .screenLocked, phase: .idle, effects: [], deadline: .some(nil)),
                      Row(input: .armNow, phase: .arming, effects: [], deadline: .some(110))], config: noAuto)
    }

    @Test("arming: unlock or owner auth disarm (restores, no cue: it never armed); the deadline tick arms; tampers are ignored")
    func arming() {
        var rows: [Row] = [
            Row(input: .enable(true), phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .enable(false), phase: .disabled, effects: restores, deadline: .some(nil)),
            Row(input: .screenLocked, phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .screenUnlocked, phase: .idle, effects: countdownDisarmed, deadline: .some(nil)),
            Row(input: .armNow, phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .ownerAuthenticated, phase: .idle, effects: countdownDisarmed),
            Row(input: .tick, phase: .arming, effects: [], deadline: .some(110)),
            Row(input: .tick, at: 109.999, phase: .arming, effects: []),
            Row(input: .tick, at: 110, phase: .armed, effects: armedActions, level: 0, deadline: .some(nil)),
            Row(input: .tick, at: 500, phase: .armed, effects: armedActions),
        ]
        rows += everyTamper.map { Row(input: .tamper($0), phase: .arming, effects: [], deadline: .some(110)) }
        check(.arming, rows)
    }

    @Test("armed: a tamper (after settling) alarms at level 1; charger/USB need their switches; unlock disarms")
    func armed() {
        let rows: [Row] = [
            Row(input: .enable(true), phase: .armed, effects: []),
            Row(input: .enable(false), phase: .disabled, effects: restores),
            Row(input: .screenLocked, phase: .armed, effects: [], deadline: .some(nil)),
            Row(input: .screenUnlocked, phase: .idle, effects: disarmed),
            Row(input: .armNow, phase: .armed, effects: []),
            Row(input: .ownerAuthenticated, phase: .idle, effects: disarmed),
            Row(input: .tick, phase: .armed, effects: [], deadline: .some(nil)),
            Row(input: .tamper(motion), phase: .alarming, effects: alarmActions, level: 1, deadline: .some(125 + 120)),
            Row(input: .tamper(lid), phase: .alarming, effects: alarmActions, level: 1),
            Row(input: .tamper(.powerUnplugged), phase: .armed, effects: []),
            Row(input: .tamper(.usbChanged), phase: .armed, effects: []),
            // Settling: 2 s after the armed actions (110).
            Row(input: .tamper(motion), at: 111.99, phase: .armed, effects: []),
            Row(input: .tamper(motion), at: 112, phase: .alarming, effects: alarmActions, level: 1),
        ]
        check(.armed, rows)
    }

    @Test("alarming: touches step the siren, the timeout returns to armed, unlock/owner auth/disable restore all")
    func alarming() {
        let rows: [Row] = [
            Row(input: .enable(true), phase: .alarming, effects: [], level: 1),
            Row(input: .enable(false), phase: .disabled, effects: restores, deadline: .some(nil)),
            Row(input: .screenLocked, phase: .alarming, effects: [], level: 1),
            Row(input: .screenUnlocked, phase: .idle, effects: disarmed, deadline: .some(nil)),
            Row(input: .armNow, phase: .alarming, effects: [], level: 1),
            Row(input: .ownerAuthenticated, phase: .idle, effects: disarmed),
            Row(input: .tick, phase: .alarming, effects: [], level: 1, deadline: .some(240)),
            Row(input: .tamper(motion), phase: .alarming, effects: [.setSirenLevel(2)], level: 2, deadline: .some(245)),
            Row(input: .tamper(lid), phase: .alarming, effects: [.setSirenLevel(2)], level: 2),
            Row(input: .tamper(.powerUnplugged), phase: .alarming, effects: [], level: 1, deadline: .some(240)),
            Row(input: .tamper(.usbChanged), phase: .alarming, effects: [], level: 1, deadline: .some(240)),
            // Spacing: < 1 s after the alarm start (120) does not step but restarts the timeout.
            Row(input: .tamper(motion), at: 120.5, phase: .alarming, effects: [], level: 1, deadline: .some(240.5)),
            Row(input: .tick, at: 239.99, phase: .alarming, effects: [], level: 1),
            Row(input: .tick, at: 240, phase: .armed, effects: [.stopSiren, .restoreSystemVolume], level: 0,
                deadline: .some(nil)),
        ]
        check(.alarming, rows)
    }
}

@Suite("AntiTheftMachine timing")
struct AntiTheftMachineTimingTests {
    @Test("unlocking inside the arming delay never arms; the stale deadline tick does nothing")
    func unlockInsideTheDelay() {
        var m = AntiTheftMachine(config: secFullConfig(), enabled: true)
        let lock = m.handle(.screenLocked, at: 0)
        #expect(secEffects(lock).isEmpty && m.phase == .arming && m.nextDeadline == 10)
        #expect(secLogs(lock).first?.contains("armed in 10.0 s") == true, "\(lock)")
        let unlock = m.handle(.screenUnlocked, at: 9.9)
        #expect(m.phase == .idle && secEffects(unlock) == countdownDisarmed && m.nextDeadline == nil)
        #expect(!unlock.contains(.playCue(EventKey.alarmDisarmed)), "no disarm cue during the countdown")
        #expect(m.handle(.tick, at: 10).isEmpty && m.phase == .idle)
        #expect(m.handle(.tamper(motion), at: 11).isEmpty && m.phase == .idle)
    }

    @Test("settle window: tampers in the first 2 s after arming are logged and ignored")
    func settling() {
        var m = secMachine(in: .armed)                               // armed at 110
        for t in [110.0, 110.5, 111.0, 111.999] {
            let a = m.handle(.tamper(motion), at: t)
            #expect(m.phase == .armed && secEffects(a).isEmpty, "t=\(t)")
            #expect(secLogs(a).first?.contains("settling") == true, "t=\(t): \(a)")
        }
        _ = m.handle(.tamper(motion), at: 112)
        #expect(m.phase == .alarming && m.level == 1)
        // The window is configurable (0 = no settling).
        var quick = secMachine(in: .armed, config: secFullConfig { $0.settleSeconds = 0 })
        _ = quick.handle(.tamper(motion), at: 110)
        #expect(quick.phase == .alarming)
    }

    @Test("levels 1→4 with ≥ 1 s spacing, capped at 4; each step sends setSirenLevel once")
    func escalationCaps() {
        var m = secMachine(in: .alarming)                            // level 1 at 120
        var levels: [Int] = [m.level], sent: [AntiTheftAction] = []
        for t in [121.0, 122.0, 123.0, 124.0, 125.0, 130.0] {
            sent += secEffects(m.handle(.tamper(motion), at: t))
            levels.append(m.level)
        }
        #expect(levels == [1, 2, 3, 4, 4, 4, 4], "\(levels)")
        #expect(sent == [.setSirenLevel(2), .setSirenLevel(3), .setSirenLevel(4)], "\(sent)")
        #expect(m.nextDeadline == 250)                               // last touch 130 + 120 s
        // A different cap.
        var two = secMachine(in: .alarming, config: secFullConfig { $0.maxLevel = 2 })
        for t in [121.0, 122.0, 123.0] { _ = two.handle(.tamper(motion), at: t) }
        #expect(two.level == 2)
    }

    @Test("spacing is measured from the last step: < 1 s apart does not step, a 0.5 s stream climbs 1 level/s")
    func spacing() {
        var m = secMachine(in: .alarming)                            // step at 120
        var levels: [Int] = []
        for t in [120.5, 120.99, 121.0, 121.6, 121.99, 122.0] {
            _ = m.handle(.tamper(motion), at: t)
            levels.append(m.level)
        }
        #expect(levels == [1, 1, 2, 2, 2, 3], "\(levels)")
        // TamperDetector reports at most every 0.5 s: continuous handling reaches level 4 in 3 s.
        var stream = secMachine(in: .alarming)
        var reached4: Double?
        for k in 1...12 {
            let t = 120 + 0.5 * Double(k)
            _ = stream.handle(.tamper(motion), at: t)
            if stream.level == 4, reached4 == nil { reached4 = t }
        }
        #expect(reached4 == 123, "\(String(describing: reached4))")
        // Custom spacing.
        var slow = secMachine(in: .alarming, config: secFullConfig { $0.retriggerSpacing = 3 })
        _ = slow.handle(.tamper(motion), at: 122)
        #expect(slow.level == 1)
        _ = slow.handle(.tamper(motion), at: 123)
        #expect(slow.level == 2)
    }

    @Test("escalateOnTouch off: the level stays 1, but every touch still restarts the timeout")
    func noEscalation() {
        var m = secMachine(in: .alarming, config: secFullConfig { $0.escalateOnTouch = false })
        for t in [121.0, 125.0, 200.0] {
            #expect(secEffects(m.handle(.tamper(motion), at: t)).isEmpty)
        }
        #expect(m.level == 1 && m.nextDeadline == 320)
    }

    @Test("alarm timeout: maxAlarmSeconds after the LAST tamper → armed (siren off, volume back); re-alarms later")
    func timeout() {
        var m = secMachine(in: .alarming, config: secFullConfig { $0.maxAlarmSeconds = 30 })
        #expect(m.nextDeadline == 150)
        _ = m.handle(.tamper(motion), at: 140)                       // extends to 170
        #expect(m.nextDeadline == 170 && m.level == 2)
        #expect(m.handle(.tick, at: 169.9).isEmpty && m.phase == .alarming)
        let off = m.handle(.tick, at: 170)
        #expect(secEffects(off) == [.stopSiren, .restoreSystemVolume] && m.phase == .armed && m.level == 0)
        #expect(m.nextDeadline == nil)
        #expect(secLogs(off).first?.contains("no trigger for 30 s") == true, "\(off)")
        // Still armed (wallpaper and tamper pipeline stay); a new touch starts a fresh alarm without settling.
        let again = m.handle(.tamper(motion), at: 171)
        #expect(secEffects(again) == alarmActions && m.phase == .alarming && m.level == 1 && m.nextDeadline == 201)
    }

    @Test("armingDelay 0 arms inside the same call")
    func zeroDelay() {
        var m = AntiTheftMachine(config: secFullConfig { $0.armingDelay = 0 }, enabled: true)
        let a = m.handle(.screenLocked, at: 50)
        #expect(m.phase == .armed && secEffects(a) == armedActions && m.nextDeadline == nil)
        #expect(secLogs(a).count == 2, "\(a)")                     // idle -> arming, arming -> armed
        _ = m.handle(.tamper(motion), at: 51.9)
        #expect(m.phase == .armed)                                   // settling counts from 50
        _ = m.handle(.tamper(motion), at: 52)
        #expect(m.phase == .alarming)
    }

    @Test("a late timer never leaves a stale phase: deadlines run before every input")
    func lateTimer() {
        // Tamper after the arming deadline, no tick: arms now, then the tamper is settling.
        var m = secMachine(in: .arming)                              // deadline 110
        let a = m.handle(.tamper(motion), at: 113)
        #expect(m.phase == .armed && secEffects(a) == armedActions, "\(a)")
        _ = m.handle(.tamper(motion), at: 115)
        #expect(m.phase == .alarming)
        // Unlock after the alarm timeout, no tick: back to armed first, then disarmed.
        var n = secMachine(in: .alarming)                            // timeout 240
        let u = n.handle(.screenUnlocked, at: 300)
        #expect(secEffects(u) == [.stopSiren, .restoreSystemVolume] + disarmed && n.phase == .idle, "\(u)")
        // A tamper after the timeout starts a new alarm (level 1) instead of escalating the old one.
        var o = secMachine(in: .alarming)
        _ = o.handle(.tamper(motion), at: 121)                       // level 2, timeout 241
        let late = o.handle(.tamper(motion), at: 250)
        #expect(secEffects(late) == [.stopSiren, .restoreSystemVolume] + alarmActions && o.level == 1, "\(late)")
    }

    @Test("Arm now (unlocked): the delay applies, owner authentication disarms, a later lock changes nothing")
    func armNowFlow() {
        var m = AntiTheftMachine(config: secFullConfig { $0.armingDelay = 5 }, enabled: true)
        let steps = secRun(&m, [(0, .armNow), (2, .screenLocked), (8, .tamper(motion)), (9, .tamper(motion)),
                                (20, .ownerAuthenticated)])
        #expect(steps.map(\.phase) == [.arming, .arming, .armed, .alarming, .alarming, .idle], "\(steps.map(\.phase))")
        #expect(steps.map(\.input) == [.armNow, .screenLocked, .tick, .tamper(motion), .tamper(motion), .ownerAuthenticated])
        #expect(steps[2].t == 5 && secEffects(steps[2].actions) == armedActions)
        #expect(secEffects(steps[5].actions) == disarmed)
    }
}

@Suite("AntiTheftMachine config and robustness")
struct AntiTheftMachineConfigTests {
    @Test("changes follow the config; stopping and restoring never do")
    func conditionalActions() {
        var bare = AntiTheftSettings()
        bare.swapWallpaper = false; bare.selfieEnabled = false; bare.overrideSystemVolume = false
        bare.keepAwakeLidClosed = false
        let c = AntiTheftConfig(settings: bare)
        var m = AntiTheftMachine(config: c, enabled: true)
        let steps = secRun(&m, [(0, .screenLocked), (13, .tamper(motion)), (14, .tamper(motion)), (20, .screenUnlocked)])
        #expect(steps.map(\.phase) == [.arming, .armed, .alarming, .alarming, .idle])
        #expect(secEffects(steps[1].actions) == [.monitorTamper(true), .playCue(EventKey.alarmArmed)])
        #expect(secEffects(steps[2].actions) == [.startSiren(level: 1)])
        #expect(secEffects(steps[4].actions) == disarmed)
        // Defaults (settings as shipped): wallpaper and volume on, selfies and keep-awake off.
        let d = AntiTheftConfig(settings: AntiTheftSettings())
        var n = AntiTheftMachine(config: d, enabled: true)
        let s2 = secRun(&n, [(0, .screenLocked), (13, .tamper(motion))])
        #expect(secEffects(s2[1].actions) == [.monitorTamper(true), .swapWallpaper, .playCue(EventKey.alarmArmed)])
        #expect(secEffects(s2[2].actions) == [.overrideSystemVolume, .startSiren(level: 1)])
    }

    @Test("a config changed while armed never drops a restore (keep-awake switched off before the disarm)")
    func configChangeKeepsRestores() {
        var m = secMachine(in: .armed)                               // keepAwake(true) was sent
        m.config.keepAwake = false
        m.config.swapWallpaper = false
        m.config.overrideVolume = false
        let a = m.handle(.screenUnlocked, at: 130)
        #expect(secEffects(a) == disarmed)
        var n = secMachine(in: .alarming)
        n.config.overrideVolume = false
        n.config.maxAlarmSeconds = 10                                // the timeout uses the current value
        #expect(n.nextDeadline == 130)
        #expect(secEffects(n.handle(.tick, at: 130)) == [.stopSiren, .restoreSystemVolume])
    }

    @Test("trigger sources: charger and USB need their switches, the lid switch can turn lid triggers off")
    func triggerSources() {
        let all = secFullConfig { $0.powerUnplugTriggers = true; $0.usbTriggers = true }
        for reason in [TamperReason.powerUnplugged, .usbChanged, lid, motion] {
            var m = secMachine(in: .armed, config: all)
            _ = m.handle(.tamper(reason), at: 125)
            #expect(m.phase == .alarming, "\(reason)")
        }
        let noLid = secFullConfig { $0.lidTriggers = false }
        var m = secMachine(in: .armed, config: noLid)
        let a = m.handle(.tamper(lid), at: 125)
        #expect(m.phase == .armed && secEffects(a).isEmpty && secLogs(a).first?.contains("source off") == true)
        _ = m.handle(.tamper(motion), at: 126)
        #expect(m.phase == .alarming)
        let before = m.nextDeadline
        _ = m.handle(.tamper(lid), at: 130)                          // filtered while alarming too
        #expect(m.level == 1 && m.nextDeadline == before)
        // AntiTheftConfig(settings:) maps the four switches.
        var s = AntiTheftSettings()
        s.lidTriggers = false; s.powerUnplugTriggers = true; s.usbTriggers = true
        let c = AntiTheftConfig(settings: s)
        #expect(!c.lidTriggers && c.powerUnplugTriggers && c.usbTriggers && c.motionTriggers)
        #expect(!c.accepts(lid) && c.accepts(.powerUnplugged) && c.accepts(.usbChanged) && c.accepts(motion))
        s.motionTriggers = false
        #expect(!AntiTheftConfig(settings: s).accepts(motion) && AntiTheftConfig(settings: s).accepts(.usbChanged))
    }

    @Test("移動電腦時觸發 off: motion is ignored (armed and alarming), the lid still triggers")
    func motionTriggersOff() {
        var s = AntiTheftSettings()
        s.motionTriggers = false
        let config = AntiTheftConfig(settings: s)
        #expect(!config.motionTriggers && config.lidTriggers)
        var m = secMachine(in: .armed, config: config)
        let ignored = m.handle(.tamper(motion), at: 125)
        #expect(m.phase == .armed && secEffects(ignored).isEmpty)
        #expect(secLogs(ignored).first?.contains("source off") == true, "\(ignored)")
        let opened = m.handle(.tamper(lid), at: 126)
        #expect(m.phase == .alarming && m.level == 1 && secEffects(opened).contains(.startSiren(level: 1)))
        // While alarming, motion neither steps the siren nor extends the timeout.
        let deadline = m.nextDeadline
        _ = m.handle(.tamper(motion), at: 128)
        #expect(m.level == 1 && m.nextDeadline == deadline)
        _ = m.handle(.tamper(lid), at: 128)
        #expect(m.level == 2)
        // The shipped default keeps motion on.
        #expect(AntiTheftConfig(settings: AntiTheftSettings()).accepts(motion))
    }

    @Test("the disarm cue plays only after a real watch: armed or alarming, never from the countdown")
    func disarmCueOnlyAfterArmed() {
        for (phase, cue) in [(AntiTheftPhase.arming, false), (.armed, true), (.alarming, true)] {
            for input in [AntiTheftInput.screenUnlocked, .ownerAuthenticated] {
                var m = secMachine(in: phase)
                let a = m.handle(input, at: SecTimeline.probe(phase))
                #expect(m.phase == .idle, "\(phase) \(input)")
                #expect(a.contains(.playCue(EventKey.alarmDisarmed)) == cue, "\(phase) \(input): \(a)")
                #expect(Array(secEffects(a).prefix(AntiTheftMachine.restoreActions.count)) == AntiTheftMachine.restoreActions,
                        "\(phase) \(input): every restore still comes first")
            }
        }
        // enable(false) never plays a cue.
        var m = secMachine(in: .armed)
        #expect(!m.handle(.enable(false), at: 130).contains(.playCue(EventKey.alarmDisarmed)))
    }

    @Test("AntiTheftConfig(settings:) copies every field; the defaults match AntiTheftSettings")
    func configMapping() {
        var s = AntiTheftSettings()
        s.armOnLock = false; s.armingDelay = 30; s.escalateOnTouch = false; s.maxAlarmSeconds = 60
        s.swapWallpaper = false; s.selfieEnabled = true; s.selfieCount = 5; s.selfieInterval = 2
        s.overrideSystemVolume = false; s.keepAwakeLidClosed = true; s.motionTriggers = false
        let c = AntiTheftConfig(settings: s)
        #expect(!c.armOnLock && c.armingDelay == 30 && !c.escalateOnTouch && c.maxAlarmSeconds == 60 && !c.motionTriggers)
        #expect(!c.swapWallpaper && c.selfie && c.selfieCount == 5 && c.selfieInterval == 2)
        #expect(!c.overrideVolume && c.keepAwake)
        let d = AntiTheftConfig(settings: AntiTheftSettings())
        #expect(d.maxLevel == 4 && d.retriggerSpacing == 1 && d.settleSeconds == 2)
        #expect(d.armOnLock && d.armingDelay == 10 && d.maxAlarmSeconds == 120 && d.escalateOnTouch && d.motionTriggers)
    }

    @Test("hand-built configs are sanitised: no endless alarm, no NaN deadline, selfie count/interval in range")
    func sanitised() {
        var m = AntiTheftMachine(config: secFullConfig { $0.armingDelay = .nan }, enabled: true)
        _ = m.handle(.screenLocked, at: 0)
        #expect(m.nextDeadline == 10)
        m = AntiTheftMachine(config: secFullConfig { $0.armingDelay = 1e9 }, enabled: true)
        _ = m.handle(.armNow, at: 0)
        #expect(m.nextDeadline == 300)
        m = AntiTheftMachine(config: secFullConfig { $0.armingDelay = -5 }, enabled: true)
        _ = m.handle(.armNow, at: 0)
        #expect(m.phase == .armed)
        for (value, expected) in [(Double.infinity, 120.0), (.nan, 120), (1, 10), (1e6, 600)] {
            var a = secMachine(in: .alarming, config: secFullConfig { $0.maxAlarmSeconds = value })
            #expect(a.nextDeadline == 120 + expected, "maxAlarmSeconds \(value)")
            _ = a.handle(.tick, at: 120 + expected)
            #expect(a.phase == .armed, "maxAlarmSeconds \(value)")
        }
        for (count, interval, expected) in [(0, Double.nan, AntiTheftAction.takeSelfies(count: 1, interval: 1.5)),
                                            (99, 0.01, .takeSelfies(count: 10, interval: 0.5)),
                                            (2, 99, .takeSelfies(count: 2, interval: 10))] {
            var a = secMachine(in: .armed, config: secFullConfig { $0.selfieCount = count; $0.selfieInterval = interval })
            #expect(secEffects(a.handle(.tamper(motion), at: 125)).last == expected)
        }
        var flat = secMachine(in: .alarming, config: secFullConfig { $0.maxLevel = 0; $0.retriggerSpacing = .nan })
        _ = flat.handle(.tamper(motion), at: 125)
        #expect(flat.level == 1)
        var bad = secMachine(in: .armed, config: secFullConfig { $0.settleSeconds = .nan })
        _ = bad.handle(.tamper(motion), at: 111.9)
        #expect(bad.phase == .armed)
    }

    @Test("a non-finite clock: disarm and disable still work, scheduling inputs are dropped")
    func nonFiniteClock() {
        var m = AntiTheftMachine(config: secFullConfig(), enabled: true)
        #expect(m.handle(.screenLocked, at: .nan).isEmpty && m.phase == .idle)
        var a = secMachine(in: .alarming)
        #expect(a.handle(.tamper(motion), at: .infinity).isEmpty && a.level == 1)
        #expect(secEffects(a.handle(.screenUnlocked, at: .nan)) == disarmed && a.phase == .idle)
        var b = secMachine(in: .armed)
        #expect(secEffects(b.handle(.enable(false), at: .nan)) == restores && b.phase == .disabled)
    }

    @Test("a clock step backwards never steps the level or shortens the timeout")
    func clockBackwards() {
        var m = secMachine(in: .alarming)                            // step and tamper at 120
        _ = m.handle(.tamper(motion), at: 110)
        #expect(m.level == 1 && m.nextDeadline == 240)
    }

    @Test("value semantics: a copy replays identically")
    func valueSemantics() {
        let script: [(Double, AntiTheftInput)] = [(0, .screenLocked), (12, .tamper(motion)), (13, .tamper(lid)),
                                                  (14, .tamper(motion)), (30, .screenUnlocked)]
        var a = AntiTheftMachine(config: secFullConfig(), enabled: true)
        var b = a
        let ra = secRun(&a, script).map { $0.actions }
        #expect(b == AntiTheftMachine(config: secFullConfig(), enabled: true))
        let rb = secRun(&b, script).map { $0.actions }
        #expect(ra == rb && a == b)
    }

    @Test("describe(): short log forms")
    func describeReasons() {
        #expect(AntiTheftMachine.describe(.motion(peakG: 0.1234, tiltDegrees: 1.26)) == "motion 0.123 g tilt 1.3°")
        #expect(AntiTheftMachine.describe(.lidMoved(degrees: 6)) == "lid +6.0°")
        #expect(AntiTheftMachine.describe(.lidMoved(degrees: -7.26)) == "lid -7.3°")
        #expect(AntiTheftMachine.describe(.powerUnplugged) == "charger unplugged")
        #expect(AntiTheftMachine.describe(.usbChanged) == "usb changed")
    }
}

@Suite("AntiTheftMachine scripts")
struct AntiTheftMachineScriptTests {
    @Test("checkpoint C: lock@2, tamper@15, tamper@16.5, unlock@20 (delay 10) → arming, armed, alarming 1→2, idle")
    func checkpointScript() {
        var m = AntiTheftMachine(config: AntiTheftConfig(settings: AntiTheftSettings()), enabled: true)
        let steps = secRun(&m, [(2, .screenLocked), (15, .tamper(motion)), (16.5, .tamper(motion)),
                                (20, .screenUnlocked)])
        #expect(steps.map(\.t) == [2, 12, 15, 16.5, 20])
        #expect(steps.map(\.phase) == [.arming, .armed, .alarming, .alarming, .idle])
        #expect(steps.map(\.level) == [0, 0, 1, 2, 0])
        let logs = steps.flatMap { secLogs($0.actions) }
        let expected = ["idle -> arming", "arming -> armed", "armed -> alarming level 1", "siren level 1 -> 2",
                        "alarming -> idle (screen unlocked)"]
        #expect(logs.count == expected.count, "\(logs)")
        for (line, want) in zip(logs, expected) { #expect(line.contains(want), "\(line) ∌ \(want)") }
        #expect(secEffects(steps[4].actions) == disarmed)
    }

    @Test("checkpoint C (charger): lock@1, power.disconnect@15 with the charger trigger on → alarming")
    func chargerScript() {
        var s = AntiTheftSettings()
        s.powerUnplugTriggers = true
        var m = AntiTheftMachine(config: AntiTheftConfig(settings: s), enabled: true)
        let steps = secRun(&m, [(1, .screenLocked), (15, .tamper(.powerUnplugged))])
        #expect(steps.map(\.phase) == [.arming, .armed, .alarming])
    }

    @Test("a whole night: lock, two alarms with timeouts, toggle off while armed")
    func longScript() {
        var m = AntiTheftMachine(config: secFullConfig { $0.maxAlarmSeconds = 60 }, enabled: true)
        let steps = secRun(&m, [(0, .screenLocked), (100, .tamper(motion)), (101, .tamper(motion)),
                                (3000, .tamper(lid)), (5000, .enable(false)), (5001, .screenLocked)])
        #expect(steps.map(\.phase) == [.arming, .armed, .alarming, .alarming, .armed, .alarming, .armed, .disabled,
                                       .disabled], "\(steps.map(\.phase))")
        #expect(steps[4].t == 161 && steps[6].t == 3060)
        #expect(secEffects(steps[7].actions) == restores)
        #expect(steps[8].actions.isEmpty)
    }
}
