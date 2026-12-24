// step3b_pollcost.swift - per-key read cost on AppleHPMInterface services (read-only micro-benchmark).
// Tells the app which port keys are cheap enough to poll. Usage: step3b [reps=40]
import Foundation
import IOKit

@main
enum Step3b {
    static func main() {
        let reps = CommandLine.arguments.count > 1 ? Int(CommandLine.arguments[1]) ?? 40 : 40
        armHardExit(after: 30, code: 3)
        let keys = ["ConnectionActive", "ConnectionCount", "Plug Event Count", "TransportsActive", "TransportsProvisioned",
                    "TransportsUnauthorized", "AuthorizationRequired", "UserAuthorizationStatus",
                    "UserAuthorizationStatusDescription", "IOAccessoryDetect", "ActiveCable", "PlugOrientation",
                    "AccessoryMode", "IOAccessoryUSBConnectString", "IOAccessoryUSBSuperSpeedActive", "NoSuchKey"]
        var it: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it)
        log("IOServiceGetMatchingServices kr=\(hex(kr))")
        _ = drain(it) { p in
            let name = propString(p, "PortDescription") ?? "?"
            var rows: [String] = []
            for k in keys {
                let a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                var present = false
                for _ in 0..<reps { present = prop(p, k) != nil }
                let us = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a) / Double(reps) / 1000
                rows.append(String(format: "%@=%.1fus%@", k, us, present ? "" : "(absent)"))
            }
            let a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            var n = 0
            for _ in 0..<reps {
                var d: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(p, &d, kCFAllocatorDefault, 0) == KERN_SUCCESS {
                    n = (d!.takeRetainedValue() as NSDictionary).count
                }
            }
            let allUs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a) / Double(reps) / 1000
            log("\(name): " + rows.joined(separator: " "))
            log(String(format: "%@: IORegistryEntryCreateCFProperties (all %d keys) = %.1f us", name, n, allUs))
            var kids: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(p, kIOServicePlane, &kids) == KERN_SUCCESS {
                _ = drain(kids) { c in
                    guard IOObjectConformsTo(c, "IOPortFeaturePowerIn") != 0 else { return }
                    let b = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    for _ in 0..<reps { _ = prop(c, "Active") }
                    log(String(format: "%@/Power In Active = %.1f us", name,
                               Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - b) / Double(reps) / 1000))
                }
                IOObjectRelease(kids)
            }
        }
        IOObjectRelease(it)
        log("clean exit")
        exit(0)
    }
}
