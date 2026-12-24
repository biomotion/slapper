import Foundation
import Testing
@testable import SlapCore

private let magSafe = PowerAdapterInfo(watts: 70, name: "70W USB-C Power Adapter", manufacturer: "Apple Inc.",
                                       familyCode: -536_854_528, adapterID: 0x7016, serial: "C4H1234567")
private let usbC = PowerAdapterInfo(watts: 30, name: "USB-C PD", familyCode: -536_854_520)
private let tiny = PowerAdapterInfo(watts: 5)

private func ac(_ adapter: PowerAdapterInfo? = nil, percent: Int? = 50) -> PowerSourceSnapshot {
    PowerSourceSnapshot(onExternalPower: true, isCharging: true, batteryPercent: percent, adapter: adapter)
}

private func battery(percent: Int? = 50) -> PowerSourceSnapshot {
    PowerSourceSnapshot(onExternalPower: false, isCharging: false, batteryPercent: percent, adapter: nil)
}

/// (edge, watts) per ingest, nil where no edge — compact expectations for sequences (hold disabled).
private func feed(_ d: inout PowerEdgeDetector, _ steps: [(Double, PowerSourceSnapshot)]) -> [String?] {
    steps.map { t, s in
        d.ingest(s, at: t).map { edge, adapter in "\(edge.rawValue)\(adapter?.watts.map { ":\($0)" } ?? "")" }
    }
}

/// Drives the detector as PowerCoordinator does: snapshots at their times, `settle(at:)` at each pending
/// deadline (the timer), finally up to `end`. Returns "edge[:watts]@time" for every edge.
private func drive(_ d: inout PowerEdgeDetector, _ steps: [(Double, PowerSourceSnapshot)],
                   until end: Double = .infinity) -> [String] {
    var out: [String] = []
    func note(_ e: (PowerEdge, PowerAdapterInfo?)?, _ t: Double) {
        guard let (edge, adapter) = e else { return }
        out.append("\(edge.rawValue)\(adapter?.watts.map { ":\($0)" } ?? "")@\(String(format: "%g", t))")
    }
    func flush(upTo t: Double) {
        guard let due = d.pendingDeadline, due <= t else { return }
        note(d.settle(at: due), due)
    }
    for (t, s) in steps {
        flush(upTo: t)
        note(d.ingest(s, at: t), t)
    }
    flush(upTo: end)
    return out
}

private func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } ?? false }

@Suite("PowerEdgeDetector")
struct PowerEdgeDetectorTests {
    @Test("the first snapshot is only the baseline (on AC or on battery)")
    func baseline() {
        var onAC = PowerEdgeDetector()
        #expect(onAC.onExternalPower == nil)
        #expect(onAC.ingest(ac(magSafe), at: 0) == nil)
        #expect(onAC.onExternalPower == true && onAC.pendingDeadline == nil)
        var onBattery = PowerEdgeDetector()
        #expect(onBattery.ingest(battery(), at: 0) == nil)
        #expect(onBattery.onExternalPower == false)
        // Baseline on AC: the first unplug reports the baseline's adapter.
        #expect(onAC.ingest(battery(), at: 10) == nil)
        let edge = onAC.settle(at: 10.3)
        #expect(edge?.0 == .disconnected && edge?.1 == magSafe)
    }

    @Test("clean plug and unplug: reported once the state has held 0.3 s, adapter of the plug, then of the unplug")
    func cleanEdges() {
        var d = PowerEdgeDetector()
        _ = d.ingest(battery(), at: 0)
        #expect(d.ingest(ac(magSafe), at: 5) == nil)
        #expect(near(d.pendingSince, 5) && near(d.pendingDeadline, 5.3))
        #expect(d.settle(at: 5.2) == nil)
        let plug = d.settle(at: 5.3)
        #expect(plug?.0 == .connected && plug?.1 == magSafe)
        #expect(d.pendingDeadline == nil && d.settle(at: 6) == nil)
        #expect(d.ingest(battery(), at: 60) == nil)
        let unplug = d.settle(at: 60.3)
        #expect(unplug?.0 == .disconnected && unplug?.1 == magSafe)
        #expect(d.onExternalPower == false)
        // A snapshot that arrives after the hold reports the edge itself (no timer needed).
        _ = d.ingest(ac(usbC), at: 70)
        #expect(d.ingest(ac(usbC, percent: 51), at: 70.5)?.0 == .connected)
    }

    @Test("snapshots without an AC change are not edges and never extend the hold; adapter details arriving late are kept")
    func nonEdges() {
        var d = PowerEdgeDetector()
        #expect(drive(&d, [(0, battery(percent: 60)), (1, battery(percent: 59)), (2, battery(percent: nil))]) == [])
        // Details published 0.1 s after the plug, before the edge settles: the edge carries them.
        #expect(drive(&d, [(3, ac(nil)), (3.1, ac(usbC, percent: 51))]) == ["connected:30@3.3"])
        #expect(d.ingest(ac(usbC, percent: 52), at: 30) == nil)
        #expect(drive(&d, [(40, battery())]) == ["disconnected:30@40.3"])
        // Details only after the edge: the disconnect still reports them.
        #expect(drive(&d, [(50, ac(nil))]) == ["connected@50.3"])
        _ = d.ingest(ac(magSafe), at: 51)
        #expect(drive(&d, [(60, battery())]) == ["disconnected:70@60.3"])
    }

    @Test("bounce right after a plug or unplug yields exactly one edge, after the bouncing stops")
    func bounce() {
        var d = PowerEdgeDetector()
        #expect(drive(&d, [(0, battery()), (1.0, ac(magSafe)), (1.1, battery()), (1.2, ac(magSafe))], until: 2)
                == ["connected:70@1.5"])
        #expect(d.onExternalPower == true)
        #expect(drive(&d, [(5.0, battery()), (5.05, ac(magSafe)), (5.1, battery())], until: 6) == ["disconnected:70@5.4"])
        #expect(d.onExternalPower == false)
    }

    @Test("a train of flaps each < debounce apart is one edge, 0.3 s after the last change")
    func flapTrain() {
        var d = PowerEdgeDetector()
        let steps: [(Double, PowerSourceSnapshot)] = [
            (0, battery()), (1.0, ac(tiny)), (1.25, battery()), (1.5, ac(tiny)), (1.75, battery()), (2.0, ac(tiny)),
        ]
        #expect(drive(&d, steps, until: 2.29) == [])
        #expect(drive(&d, [], until: 2.3) == ["connected:5@2.3"])
        // Out and back in within 0.3 s is nothing; a real unplug counts.
        #expect(drive(&d, [(2.5, battery()), (2.6, ac(tiny)), (3.0, battery())], until: 4) == ["disconnected:5@3.3"])
    }

    @Test("exactly debounce after the last change settles")
    func boundary() {
        var d = PowerEdgeDetector()
        _ = d.ingest(battery(), at: 0)
        _ = d.ingest(ac(magSafe), at: 1)
        #expect(d.settle(at: 1.29) == nil)
        #expect(d.settle(at: 1.3)?.0 == .connected)
    }

    /// Review finding (phase B): the leading-edge debounce reported the first change at once, so a dropout while
    /// charging played "disconnected" and a plug pulled out at once played "connected" with no disconnect after it.
    @Test("net-zero flaps report nothing and leave no stuck state: a dropout while charging, a plug pulled out at once")
    func noStuckState() {
        var d = PowerEdgeDetector()
        _ = d.ingest(ac(magSafe), at: 0)
        #expect(drive(&d, [(10, battery()), (10.1, ac(magSafe))], until: 20) == [])
        #expect(d.onExternalPower == true && d.pendingDeadline == nil)
        #expect(drive(&d, [(30, battery())], until: 31) == ["disconnected:70@30.3"])
        var e = PowerEdgeDetector()
        _ = e.ingest(battery(), at: 0)
        #expect(drive(&e, [(1, ac(magSafe)), (1.1, battery()), (100, battery(percent: 49))], until: 150) == [])
        #expect(e.onExternalPower == false)
        #expect(drive(&e, [(200, ac(magSafe))], until: 201) == ["connected:70@200.3"])
    }

    @Test("a new connection never reuses a previous charger's details")
    func freshAdapterPerConnection() {
        var d = PowerEdgeDetector()
        _ = d.ingest(ac(magSafe), at: 0)
        #expect(drive(&d, [(10, battery())]) == ["disconnected:70@10.3"])
        #expect(drive(&d, [(20, ac(nil))]) == ["connected@20.3"])              // another charger, details unknown
        #expect(drive(&d, [(30, battery())]) == ["disconnected@30.3"])
    }

    @Test("reset makes the next snapshot a baseline again (a pending change is dropped, the debounce kept)")
    func reset() {
        var d = PowerEdgeDetector()
        d.debounce = 0.5
        _ = d.ingest(battery(), at: 0)
        _ = d.ingest(ac(magSafe), at: 1)
        d.reset()
        #expect(d.onExternalPower == nil && d.pendingDeadline == nil && d.debounce == 0.5)
        #expect(d.ingest(ac(magSafe), at: 1) == nil)
        #expect(drive(&d, [(5, battery())]) == ["disconnected:70@5.5"])
    }

    @Test("debounce 0, negative or non-finite disables the hold", arguments: [0.0, -1.0, Double.nan, Double.infinity])
    func noHold(_ debounce: Double) {
        var d = PowerEdgeDetector()
        d.debounce = debounce
        #expect(feed(&d, [(0, battery()), (1.0, ac(tiny)), (1.01, battery()), (1.02, ac(tiny))])
                == [nil, "connected:5", "disconnected:5", "connected:5"])
        #expect(d.pendingDeadline == nil)
    }

    @Test("a longer debounce holds longer; time going backwards ends the hold")
    func customDebounce() {
        var d = PowerEdgeDetector()
        d.debounce = 1.0
        #expect(drive(&d, [(0, battery()), (1.0, ac(tiny)), (1.9, battery()), (3.0, ac(tiny))], until: 5)
                == ["connected:5@4"])
        _ = d.ingest(battery(), at: 10)
        #expect(d.settle(at: 9)?.0 == .disconnected)                  // clock jumped back: not inside the hold
    }
}

@Suite("ChargerRuleEngine")
struct ChargerRuleEngineTests {
    private func match(min: Int? = nil, max: Int? = nil, name: String? = nil, family: Int? = nil) -> ChargerMatch {
        var m = ChargerMatch()
        m.minWatts = min; m.maxWatts = max; m.nameContains = name; m.familyCode = family
        return m
    }

    private func rule(_ label: String, _ m: ChargerMatch, connect: SoundRef? = nil, disconnect: SoundRef? = nil,
                      volume: Double = 1, enabled: Bool = true) -> ChargerRule {
        var r = ChargerRule()
        r.name = label
        r.match = m
        r.connect = connect ?? .file(packID: "test", file: "\(label)-in.wav")
        r.disconnect = disconnect ?? .file(packID: "test", file: "\(label)-out.wav")
        r.volume = volume
        r.enabled = enabled
        return r
    }

    private func settings(_ rules: [ChargerRule], volume: Double = 1) -> PowerModeSettings {
        var s = PowerModeSettings()
        s.enabled = true
        s.chargerRules = rules
        s.volume = volume
        return s
    }

    @Test("every set field must match; watts bounds are inclusive")
    func matching() {
        #expect(ChargerRuleEngine.matches(match(), magSafe))
        #expect(ChargerRuleEngine.matches(match(min: 70), magSafe))
        #expect(!ChargerRuleEngine.matches(match(min: 71), magSafe))
        #expect(ChargerRuleEngine.matches(match(max: 70), magSafe))
        #expect(!ChargerRuleEngine.matches(match(max: 69), magSafe))
        #expect(ChargerRuleEngine.matches(match(min: 60, max: 100), magSafe))
        #expect(!ChargerRuleEngine.matches(match(min: 60, max: 100), usbC))
        #expect(!ChargerRuleEngine.matches(match(min: 100, max: 60), magSafe))        // empty range
        #expect(ChargerRuleEngine.matches(match(name: "usb-c power"), magSafe))
        #expect(ChargerRuleEngine.matches(match(name: " 70W "), magSafe))
        #expect(ChargerRuleEngine.matches(match(name: "７０Ｗ"), magSafe))              // full-width input
        #expect(!ChargerRuleEngine.matches(match(name: "MagSafe 3"), magSafe))
        #expect(ChargerRuleEngine.matches(match(family: -536_854_528), magSafe))
        #expect(!ChargerRuleEngine.matches(match(family: -536_854_520), magSafe))
        #expect(ChargerRuleEngine.matches(match(min: 65, name: "70W", family: -536_854_528), magSafe))
        #expect(!ChargerRuleEngine.matches(match(min: 65, name: "70W", family: 1), magSafe))
    }

    @Test("missing adapter fields never satisfy a condition on them")
    func missingFields() {
        #expect(!ChargerRuleEngine.matches(match(min: 1), PowerAdapterInfo()))
        #expect(!ChargerRuleEngine.matches(match(max: 200), PowerAdapterInfo()))
        #expect(!ChargerRuleEngine.matches(match(name: "x"), PowerAdapterInfo(watts: 30)))
        #expect(!ChargerRuleEngine.matches(match(family: 0), PowerAdapterInfo(watts: 30)))
        #expect(ChargerRuleEngine.matches(match(), PowerAdapterInfo()))
    }

    @Test("a nil adapter matches only an empty match (empty strings count as unset)")
    func nilAdapter() {
        #expect(ChargerRuleEngine.matches(match(), nil))
        #expect(ChargerRuleEngine.matches(match(name: "  "), nil))
        #expect(!ChargerRuleEngine.matches(match(min: 0), nil))
        #expect(!ChargerRuleEngine.matches(match(name: "Apple"), nil))
        #expect(!ChargerRuleEngine.matches(match(family: 0), nil))
    }

    @Test("family codes compare as 32-bit values (IOKit's negative Int32 vs its unsigned spelling)")
    func familyCode32() {
        let unsigned = Int(UInt32(bitPattern: -536_854_528))
        #expect(ChargerRuleEngine.matches(match(family: unsigned), magSafe))
    }

    @Test("no rule → the mode's sound and volume")
    func modeDefault() {
        let defaults = PowerModeSettings()
        let connect = ChargerRuleEngine.sound(for: .connected, adapter: magSafe, settings: defaults)
        #expect(connect.0 == .pack(id: "usb", key: EventKey.powerConnect) && connect.1 == 1)
        let disconnect = ChargerRuleEngine.sound(for: .disconnected, adapter: nil, settings: settings([], volume: 0.6))
        #expect(disconnect.0 == .pack(id: "usb", key: EventKey.powerDisconnect) && disconnect.1 == 0.6)
    }

    @Test("first enabled matching rule in list order; the edge picks its slot; volume = rule × mode")
    func ruleOrder() {
        let rules = [
            rule("off", match(), enabled: false),
            rule("big", match(min: 60), volume: 0.5),
            rule("apple", match(name: "USB-C Power Adapter")),        // also matches magSafe, but later
            rule("any", match()),
        ]
        let s = settings(rules, volume: 0.8)
        let inBig = ChargerRuleEngine.sound(for: .connected, adapter: magSafe, settings: s)
        #expect(inBig.0 == .file(packID: "test", file: "big-in.wav"))
        #expect(abs(inBig.1 - 0.4) < 1e-12)
        #expect(ChargerRuleEngine.sound(for: .disconnected, adapter: magSafe, settings: s).0
                == .file(packID: "test", file: "big-out.wav"))
        // The small charger skips "big" and falls to the catch-all; a nil adapter too.
        #expect(ChargerRuleEngine.sound(for: .connected, adapter: usbC, settings: s).0 == .file(packID: "test", file: "any-in.wav"))
        #expect(ChargerRuleEngine.sound(for: .disconnected, adapter: nil, settings: s).0
                == .file(packID: "test", file: "any-out.wav"))
        // Without the catch-all, a nil adapter gets the mode's sound.
        let noCatchAll = settings(Array(rules.prefix(3)), volume: 0.8)
        let fallback = ChargerRuleEngine.sound(for: .disconnected, adapter: nil, settings: noCatchAll)
        #expect(fallback.0 == noCatchAll.disconnectSound && fallback.1 == 0.8)
    }

    @Test("a rule slot left at .packDefault plays the mode's sound; .none stays silent")
    func slots() {
        var s = settings([rule("r", match(min: 60), connect: .packDefault, disconnect: SoundRef.none, volume: 0.5)])
        s.connectSound = .file(packID: "custom-mine", file: "ding.caf")
        let connect = ChargerRuleEngine.sound(for: .connected, adapter: magSafe, settings: s)
        #expect(connect.0 == .file(packID: "custom-mine", file: "ding.caf") && connect.1 == 0.5)
        let disconnect = ChargerRuleEngine.sound(for: .disconnected, adapter: magSafe, settings: s)
        #expect(disconnect.0 == SoundRef.none && disconnect.1 == 0.5)
    }

    @Test("volumes are clamped to 0…1")
    func volumes() {
        let loud = settings([rule("loud", match(), volume: 4)], volume: 0.5)
        #expect(ChargerRuleEngine.sound(for: .connected, adapter: nil, settings: loud).1 == 0.5)
        let broken = settings([rule("nan", match(), volume: .nan)], volume: 1)
        #expect(ChargerRuleEngine.sound(for: .connected, adapter: nil, settings: broken).1 == 0)
        #expect(ChargerRuleEngine.sound(for: .connected, adapter: nil, settings: settings([], volume: 7)).1 == 1)
    }
}
