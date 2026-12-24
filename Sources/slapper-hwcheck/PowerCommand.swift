// PowerCommand.swift — `slapper-hwcheck power [seconds]`:
// prints PowerSourceMonitor.snapshot(), clamshell state, System Capabilities and SleepDisabled, then (if
// seconds > 0) every power-source notification and IOPMrootDomain message; acks sleep messages immediately;
// exits within seconds + 2. Read-only (no power settings, no assertions).
import Foundation
import SlapCore
import SlapHardware

func cmdPower() -> Never {
    guard args.count <= 1, args.isEmpty || Double(args[0]) != nil else {
        fputs("usage: slapper-hwcheck power [seconds]\n", stderr)
        exit(64)
    }
    let duration = min(max(args.first.flatMap(Double.init) ?? 0, 0), 600)
    let t0 = MonotonicClock.now()
    func stamp() -> String { String(format: "%7.3fs", MonotonicClock.now() - t0) }

    // Hard timeout: whatever happens, exit within seconds + 2.
    let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
    watchdog.schedule(deadline: .now() + duration + 2)
    watchdog.setEventHandler { fputs("slapper-hwcheck power: watchdog timeout\n", stderr); exit(3) }
    watchdog.resume()
    keepAlive.append(watchdog)

    func describe(_ s: PowerSourceSnapshot) -> String {
        var out = "source=\(s.onExternalPower ? "AC" : "battery")"
        out += " charging=" + (s.isCharging.map { "\($0)" } ?? "nil")
        out += " battery=" + (s.batteryPercent.map { "\($0)%" } ?? "nil")
        out += " lowPowerMode=\(s.lowPowerMode)"
        if let a = s.adapter {
            out += " adapter{watts=" + (a.watts.map(String.init) ?? "nil")
            out += " name=" + (a.name.map { "\"\($0)\"" } ?? "nil")
            out += " manufacturer=" + (a.manufacturer.map { "\"\($0)\"" } ?? "nil")
            out += " family=" + (a.familyCode.map { String(format: "0x%lX", $0) } ?? "nil")
            out += " adapterID=" + (a.adapterID.map(String.init) ?? "nil")
            out += " serial=" + (a.serial == nil ? "nil" : "<present>") + "}"
        } else {
            out += " adapter=nil"
        }
        return out
    }
    func caps(_ c: UInt32?) -> String {
        guard let c else { return "nil" }
        let names = [(0x01, "CPU"), (0x02, "Graphics"), (0x04, "Audio"), (0x08, "Network"), (0x10, "AOT")]
            .filter { c & UInt32($0.0) != 0 }.map(\.1)
        return "\(c) [\(names.joined(separator: "|"))] fullWake=\(SystemPowerMonitor.isFullWake(c))"
    }

    print("snapshot: " + describe(PowerSourceMonitor.snapshot()))
    let clam = SystemPowerMonitor.clamshellState()
    print("clamshell: " + (clam.map { "closed=\($0.closed) causesSleep=\($0.causesSleep)" } ?? "nil (no clamshell)"))
    print("System Capabilities: " + caps(SystemPowerMonitor.systemCapabilities()))
    print("SleepDisabled: " + (SystemPowerMonitor.sleepDisabled().map { "\($0)" } ?? "nil"))

    guard duration > 0 else { exit(0) }

    HardwareLog.handler = { print("\(stamp())   [hw] \($0)") }
    let queue = DispatchQueue(label: "com.biomotion.slapper.hwcheck.power")
    let sources = PowerSourceMonitor(queue: queue)
    let system = SystemPowerMonitor(queue: queue)
    keepAlive.append(sources)
    keepAlive.append(system)
    sources.onChange = { s in print("\(stamp()) POWER   " + describe(s)) }
    system.willSleepHold = { 0 }                       // ack immediately
    system.onEvent = { e in
        switch e {
        case .clamshell(let closed, let sleeps): print("\(stamp()) EVENT   clamshell closed=\(closed) causesSleep=\(sleeps)")
        case .willSleep: print("\(stamp()) EVENT   willSleep (acked at once)")
        case .willNotSleep: print("\(stamp()) EVENT   willNotSleep")
        case .hasPoweredOn: print("\(stamp()) EVENT   hasPoweredOn")
        case .capabilities(let c): print("\(stamp()) EVENT   capabilities " + caps(c))
        }
    }
    print("PowerSourceMonitor.start() -> \(sources.start())")
    print("SystemPowerMonitor.start() -> \(system.start())")
    print("listening \(duration) s (read-only) …")
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
        system.stop()
        sources.stop()
        print("\(stamp()) done: monitors stopped")
        exit(0)
    }
    dispatchMain()
}
