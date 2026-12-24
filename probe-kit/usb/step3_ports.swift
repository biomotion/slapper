// step3_ports.swift - read AppleHPMInterface (physical port) state, arm interest notifications on the
// ports and their IOPort children, arm publish/terminate on the dynamic IOPortTransportState* nubs,
// and measure the cost of a 20 Hz poll. Read-only (no property writes, no user clients).
// Usage: step3 [seconds=3]
import Foundation
import IOKit

let q = DispatchQueue(label: "probe.ports")
let watchedKeys = ["ConnectionActive", "ConnectionCount", "Plug Event Count", "TransportsActive",
                   "TransportsProvisioned", "IOAccessoryDetect", "UserAuthorizationStatus", "TransportsUnauthorized"]

struct PortSnap: Equatable, CustomStringConvertible {
    let active: Bool?
    let connCount: Int?
    let plugCount: Int?
    let transports: [String]
    var description: String {
        "ConnectionActive=\(active.map { "\($0)" } ?? "nil") ConnectionCount=\(connCount ?? -1) PlugEventCount=\(plugCount ?? -1) TransportsActive=\(transports)"
    }
}
func snap(_ p: io_service_t) -> PortSnap {
    PortSnap(active: propBool(p, "ConnectionActive"), connCount: propInt(p, "ConnectionCount"),
             plugCount: propInt(p, "Plug Event Count"), transports: prop(p, "TransportsActive") as? [String] ?? [])
}

var labels: [String] = []
func refCon(_ label: String) -> UnsafeMutableRawPointer? {
    labels.append(label); return UnsafeMutableRawPointer(bitPattern: labels.count)
}
let interestCB: IOServiceInterestCallback = { ref, service, msgType, msgArg in
    let label = labels[Int(bitPattern: ref) - 1]
    log("INTEREST \(label): messageType=\(hex(msgType)) arg=\(String(describing: msgArg)) now: \(snap(service))")
}
var publishCounts: [String: Int] = [:]
let matchCB: IOServiceMatchingCallback = { ref, it in
    let label = labels[Int(bitPattern: ref) - 1]
    let n = drain(it) { s in log("PUBLISH/TERM \(label): \(className(s)) \"\(entryName(s))\" desc=\(propString(s, "TransportDescription") ?? propString(s, "Description") ?? "?")") }
    publishCounts[label, default: 0] += n
}

@main
enum Step3 {
    static func main() {
        let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 3 : 3
        armHardExit(after: seconds + 2, code: 3)

        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { log("IONotificationPortCreate NULL"); exit(2) }
        IONotificationPortSetDispatchQueue(port, q)

        var ports: [(name: String, svc: io_service_t)] = []
        var notes: [io_object_t] = []
        var iters: [io_iterator_t] = []

        q.sync {
            var it: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it)
            log("IOServiceGetMatchingServices(AppleHPMInterface) kr=\(hex(kr))")
            while case let p = IOIteratorNext(it), p != IO_OBJECT_NULL {   // keep these retained for polling
                let name = propString(p, "PortDescription") ?? entryName(p)
                ports.append((name, p))
                log("PORT \(name) class=\(className(p)) id=0x\(String(entryID(p), radix: 16)) "
                    + watchedKeys.map { k in "\(k)=\(prop(p, k).map { "\($0)".replacingOccurrences(of: "\n", with: "") } ?? "nil")" }.joined(separator: " "))
                for type in [kIOGeneralInterest, kIOBusyInterest] {
                    var n: io_object_t = 0
                    let kr2 = IOServiceAddInterestNotification(port, p, type, interestCB, refCon("\(name)/\(type)"), &n)
                    log("  IOServiceAddInterestNotification(\(name), \(type)) kr=\(hex(kr2)) notification=\(n)")
                    if kr2 == KERN_SUCCESS { notes.append(n) }
                }
                // children: CC transport state, Power In feature, LDCM ...
                var kids: io_iterator_t = 0
                let kr3 = IORegistryEntryGetChildIterator(p, kIOServicePlane, &kids)
                if kr3 == KERN_SUCCESS {
                    _ = drain(kids) { c in
                        let cname = "\(name)/\(entryName(c))"
                        log("  CHILD \(cname) class=\(className(c)) Active=\(propBool(c, "Active").map { "\($0)" } ?? "nil")")
                        var n: io_object_t = 0
                        let kr4 = IOServiceAddInterestNotification(port, c, kIOGeneralInterest, interestCB, refCon(cname), &n)
                        log("    IOServiceAddInterestNotification(\(cname), IOGeneralInterest) kr=\(hex(kr4))")
                        if kr4 == KERN_SUCCESS { notes.append(n) }
                    }
                    IOObjectRelease(kids)
                } else { log("  child iterator kr=\(hex(kr3))") }
            }
            IOObjectRelease(it)

            // Dynamic transport/feature nubs: publish = something negotiated on a port, terminate = gone.
            for cls in ["IOPortTransportState", "IOPortFeature"] {
                for type in [kIOFirstPublishNotification, kIOTerminatedNotification] {
                    var mi: io_iterator_t = 0
                    let kr5 = IOServiceAddMatchingNotification(port, type, IOServiceMatching(cls), matchCB, refCon("\(cls)/\(type)"), &mi)
                    let n = kr5 == KERN_SUCCESS ? drain(mi) { s in log("  BASELINE \(cls)/\(type): \(className(s)) \(propString(s, "TransportDescription") ?? propString(s, "Description") ?? "?")") } : -1
                    log("IOServiceAddMatchingNotification(\(cls), \(type)) kr=\(hex(kr5)) baseline=\(n)")
                    if kr5 == KERN_SUCCESS { iters.append(mi) }
                }
            }
        }
        log("armed \(notes.count) interest + \(iters.count) matching notifications")

        // 20 Hz poll cost measurement
        var polls = 0, changes = 0, totalNs: UInt64 = 0
        var last = ports.map { snap($0.svc) }
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
        timer.setEventHandler {
            let a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let now = ports.map { snap($0.svc) }
            totalNs += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a
            polls += 1
            for (i, s) in now.enumerated() where s != last[i] { changes += 1; log("POLL DELTA \(ports[i].name): \(last[i]) -> \(s)") }
            last = now
        }
        timer.resume()

        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            q.sync {
                timer.cancel()
                log(String(format: "SUMMARY polls=%d changes=%d mean poll cost=%.1f us (3 ports x 4 props)",
                           polls, changes, polls > 0 ? Double(totalNs) / Double(polls) / 1000 : 0))
                log("SUMMARY live publish/terminate: \(publishCounts)")
                for n in notes { IOObjectRelease(n) }
                for i in iters { IOObjectRelease(i) }
                for p in ports { IOObjectRelease(p.svc) }
                IONotificationPortDestroy(port)
            }
            log("clean exit"); exit(0)
        }
        dispatchMain()
    }
}
