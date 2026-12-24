// power_probe.swift - confirms clamshell / system-power notification plumbing (no sleep is triggered).
//
// Build:  swiftc -O -swift-version 5 -parse-as-library LASCommon.swift power_probe.swift -o power_probe
// Usage:  ./power_probe [seconds]      (default 5, max 50) - registers, listens, deregisters, exits.
//
// (a) IOServiceAddInterestNotification(kIOGeneralInterest) on IOPMrootDomain -> kIOPMMessageClamshellStateChange
// (b) IORegisterForSystemPower -> CanSystemSleep / WillSleep / WillNotSleep / WillPowerOn / HasPoweredOn
// Both on ONE IONotificationPort that is bound to a dispatch queue. WillSleep/CanSystemSleep are acked at once.

import Foundation
import IOKit
import IOKit.pwr_mgt

final class PowerProbe {
    let queue = DispatchQueue(label: "power.notify")
    var port: IONotificationPortRef?
    var rootPort: io_connect_t = 0
    var sleepNotifier: io_object_t = 0
    var clamNotifier: io_object_t = 0
    var events = 0
    let t0 = monoNow()

    func log(_ s: String) { print(String(format: "[%8.3f] ", monoNow() - t0) + s) }

    func start() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // (b) system power. Returns the root-domain connect used for IOAllowPowerChange; creates `port`.
        rootPort = IORegisterForSystemPower(refcon, &port, { ref, _, msg, arg in
            Unmanaged<PowerProbe>.fromOpaque(ref!).takeUnretainedValue().onPower(msg, arg)
        }, &sleepNotifier)
        log(String(format: "IORegisterForSystemPower -> rootPort=0x%x (0 = failure) notifier=0x%x port=%@",
                   rootPort, sleepNotifier, port == nil ? "nil" : "ok"))
        guard rootPort != 0, let port else { return }
        IONotificationPortSetDispatchQueue(port, queue)
        log("IONotificationPortSetDispatchQueue(port, power.notify) done (void)")

        // (a) general interest on IOPMrootDomain, same port.
        let root = rootDomain()
        log(String(format: "IOPMrootDomain service=0x%x", root))
        let kr = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { ref, _, msg, arg in
            Unmanaged<PowerProbe>.fromOpaque(ref!).takeUnretainedValue().onInterest(msg, arg)
        }, refcon, &clamNotifier)
        log("IOServiceAddInterestNotification(IOPMrootDomain, kIOGeneralInterest) kr=\(hexKern(kr)) notifier=\(String(format: "0x%x", clamNotifier))")
        IOObjectRelease(root)
    }

    func onPower(_ msg: natural_t, _ arg: UnsafeMutableRawPointer?) {
        events += 1
        let id = Int(bitPattern: arg)
        log(String(format: "POWER %@ (0x%08X) arg=0x%lx caps=%@ clamshell=%@", PMMsg.name(msg), msg, id,
                   capsString(systemCapabilities()), "\(clamshellClosed().map { "\($0)" } ?? "nil")"))
        switch msg {
        case PMMsg.canSystemSleep, PMMsg.systemWillSleep:
            let r = IOAllowPowerChange(rootPort, id)       // never delay in this probe
            log("  IOAllowPowerChange -> \(hexKern(r))")
        default: break                                     // WillPowerOn / HasPoweredOn / WillNotSleep: no ack
        }
    }

    func onInterest(_ msg: natural_t, _ arg: UnsafeMutableRawPointer?) {
        events += 1
        let bits = UInt(bitPattern: arg)
        if msg == PMMsg.clamshellChange {
            log(String(format: "INTEREST ClamshellStateChange bits=0x%lx closed=%d causesSleep=%d", bits, bits & 1, (bits >> 1) & 1))
        } else {
            log(String(format: "INTEREST %@ (0x%08X) arg=0x%lx", PMMsg.name(msg), msg, bits))
        }
    }

    func stop() {
        if clamNotifier != 0 { log("IOObjectRelease(clamNotifier) kr=\(hexKern(IOObjectRelease(clamNotifier)))") }
        if sleepNotifier != 0 { log("IODeregisterForSystemPower kr=\(hexKern(IODeregisterForSystemPower(&sleepNotifier)))") }
        if rootPort != 0 { log("IOServiceClose(rootPort) kr=\(hexKern(IOServiceClose(rootPort)))") }
        if let port { IONotificationPortDestroy(port); log("IONotificationPortDestroy done") }
    }
}

@main
enum PowerProbeMain {
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let secs = min(50, CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 5 : 5)
        installWatchdog(seconds: secs + 8, code: 3, "(power_probe)")
        print("== power_probe pid=\(getpid()) listen=\(secs)s date=\(Date()) ==")
        print("Message constants handled (Swift does not import iokit_common_msg/iokit_family_msg):")
        for m in [PMMsg.canSystemSleep, PMMsg.systemWillSleep, PMMsg.systemWillNotSleep, PMMsg.systemHasPoweredOn,
                  PMMsg.systemWillPowerOn, PMMsg.capabilityChange, PMMsg.clamshellChange] {
            print(String(format: "  0x%08X  %@", m, PMMsg.name(m)))
        }
        print("Root domain now: AppleClamshellState=\(clamshellClosed().map { "\($0)" } ?? "nil") " +
              "AppleClamshellCausesSleep=\(clamshellCausesSleep().map { "\($0)" } ?? "nil") " +
              "System Capabilities=\(capsString(systemCapabilities())) " +
              "fullWake(Graphics|Audio)=\((systemCapabilities() ?? 0) & 0x06 == 0x06)")
        let p = PowerProbe()
        p.start()
        p.log("listening \(secs) s (no events expected; nothing here sleeps the Mac) ...")
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
            p.queue.sync { p.log("events received: \(p.events)") }
            p.stop()
            print("Root domain at end: System Capabilities=\(capsString(systemCapabilities())) AppleClamshellState=\(clamshellClosed().map { "\($0)" } ?? "nil")")
            print("== done ==")
            exit(0)
        }
        dispatchMain()
    }
}
