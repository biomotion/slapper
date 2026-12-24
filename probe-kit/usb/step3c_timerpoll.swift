// step3c_timerpoll.swift - cost of one port-poll tick under a real 20 Hz timer (cold CPU between
// ticks), for several read strategies, with and without our own interest notifications armed.
// Read-only. Usage: step3c [secondsPerMode=2]
import Foundation
import IOKit

@main
enum Step3c {
    static func main() {
        let secs = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 2 : 2
        armHardExit(after: secs * 8 + 5, code: 3)
        let q = DispatchQueue(label: "probe.poll", qos: .userInitiated)
        var ports: [io_service_t] = []
        var it: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it)
        log("IOServiceGetMatchingServices kr=\(hex(kr))")
        while case let p = IOIteratorNext(it), p != IO_OBJECT_NULL { ports.append(p) }
        IOObjectRelease(it)

        let keys2 = ["ConnectionActive", "Plug Event Count"]
        let keys15 = ["ConnectionActive", "ConnectionCount", "Plug Event Count", "TransportsActive", "TransportsProvisioned",
                      "TransportsUnauthorized", "AuthorizationRequired", "UserAuthorizationStatus",
                      "UserAuthorizationStatusDescription", "IOAccessoryDetect", "ActiveCable", "PlugOrientation",
                      "AccessoryMode", "IOAccessoryUSBConnectString", "IOAccessoryUSBSuperSpeedActive"]
        let modes: [(String, () -> Void)] = [
            ("2 keys/port, per-key IPC", { for p in ports { for k in keys2 { _ = prop(p, k) } } }),
            ("15 keys/port, per-key IPC", { for p in ports { for k in keys15 { _ = prop(p, k) } } }),
            ("whole table/port (NSDictionary)", { for p in ports {
                var d: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(p, &d, kCFAllocatorDefault, 0) == KERN_SUCCESS { _ = d!.takeRetainedValue() }
            } }),
        ]

        func runModes(_ label: String, _ done: @escaping () -> Void) {
            var i = 0
            func next() {
                guard i < modes.count else { done(); return }
                let (name, body) = modes[i]; i += 1
                var n = 0, total: UInt64 = 0, worst: UInt64 = 0
                let t = DispatchSource.makeTimerSource(queue: q)
                t.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
                t.setEventHandler {
                    let a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); body(); let d = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a
                    n += 1; total += d; worst = max(worst, d)
                }
                t.resume()
                q.asyncAfter(deadline: .now() + secs) {
                    t.cancel()
                    log(String(format: "[%@] %@: %d ticks, mean %.1f us, worst %.1f us", label, name, n,
                               Double(total) / Double(max(n, 1)) / 1000, Double(worst) / 1000))
                    next()
                }
            }
            q.async { next() }
        }

        runModes("no interest") {
            // Arm the same 14 interest notifications usb-watch uses, then repeat.
            guard let np = IONotificationPortCreate(kIOMainPortDefault) else { log("port create failed"); exit(2) }
            IONotificationPortSetDispatchQueue(np, q)
            var notes: [io_object_t] = []
            let cb: IOServiceInterestCallback = { _, _, msg, _ in log("interest message \(hex(msg))") }
            for p in ports {
                for type in [kIOGeneralInterest, kIOBusyInterest] {
                    var n: io_object_t = 0
                    if IOServiceAddInterestNotification(np, p, type, cb, nil, &n) == KERN_SUCCESS { notes.append(n) }
                }
                var kids: io_iterator_t = 0
                if IORegistryEntryGetChildIterator(p, kIOServicePlane, &kids) == KERN_SUCCESS {
                    _ = drain(kids) { c in
                        var n: io_object_t = 0
                        if IOServiceAddInterestNotification(np, c, kIOGeneralInterest, cb, nil, &n) == KERN_SUCCESS { notes.append(n) }
                    }
                    IOObjectRelease(kids)
                }
            }
            log("armed \(notes.count) interest notifications")
            runModes("14 interest armed") {
                notes.forEach { IOObjectRelease($0) }
                IONotificationPortDestroy(np)
                ports.forEach { IOObjectRelease($0) }
                log("clean exit"); exit(0)
            }
        }
        dispatchMain()
    }
}
