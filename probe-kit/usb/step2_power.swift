// step2_power.swift - power-source notification registration + current adapter state (read-only).
// Usage: step2 [seconds=3]
// Positive control: a private notify name ("local.slapprobe.selftest") is registered with the same
// dispatch path and posted once, proving notify_register_dispatch delivery works in this process.
// The system name com.apple.system.powersources.source is never posted by this probe.
import Foundation
import IOKit
import IOKit.ps
import notify

let q = DispatchQueue(label: "probe.power")

func providingType() -> String {
    guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "IOPSCopyPowerSourcesInfo=nil" }
    return IOPSGetProvidingPowerSourceType(snap)?.takeUnretainedValue() as String? ?? "nil"
}

func adapterDetails() -> String {
    guard let d = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] else { return "nil" }
    return d.keys.sorted().map { "\($0)=\(d[$0]!)" }.joined(separator: " ")
}

func batterySummary() -> String {
    guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(snap)?.takeRetainedValue() as? [CFTypeRef] else { return "nil" }
    return list.compactMap { ps -> String? in
        guard let d = IOPSGetPowerSourceDescription(snap, ps)?.takeUnretainedValue() as? [String: Any] else { return nil }
        let keys = [kIOPSNameKey, kIOPSPowerSourceStateKey, kIOPSCurrentCapacityKey, kIOPSIsChargingKey, kIOPSTypeKey]
        return keys.map { "\($0)=\(d[$0].map { "\($0)" } ?? "nil")" }.joined(separator: " ")
    }.joined(separator: " | ")
}

func smartBattery() -> String {
    let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    guard s != IO_OBJECT_NULL else { return "AppleSmartBattery not found" }
    defer { IOObjectRelease(s) }
    return "ExternalConnected=\(propBool(s, "ExternalConnected").map { "\($0)" } ?? "nil")"
        + " IsCharging=\(propBool(s, "IsCharging").map { "\($0)" } ?? "nil")"
        + " AdapterDetails=\(prop(s, "AdapterDetails").map { "\($0)" }?.replacingOccurrences(of: "\n", with: " ") ?? "nil")"
}

func reg(_ name: String, _ handler: @escaping (Int32) -> Void) -> Int32 {
    var token: Int32 = NOTIFY_TOKEN_INVALID
    let st = notify_register_dispatch(name, &token, q, handler)
    log("notify_register_dispatch(\"\(name)\") status=\(st) (NOTIFY_STATUS_OK=\(NOTIFY_STATUS_OK)) token=\(token) valid=\(notify_is_valid_token(token))")
    return st == NOTIFY_STATUS_OK ? token : NOTIFY_TOKEN_INVALID
}

@main
enum Step2 {
    static func main() {
        let seconds = CommandLine.arguments.count > 1 ? Double(CommandLine.arguments[1]) ?? 3 : 3
        armHardExit(after: seconds + 2, code: 3)

        log("IOPSGetProvidingPowerSourceType = \"\(providingType())\" (kIOPSACPowerValue=\"\(kIOPSACPowerValue)\", kIOPSBatteryPowerValue=\"\(kIOPSBatteryPowerValue)\")")
        log("IOPSCopyExternalPowerAdapterDetails = \(adapterDetails())")
        log("power sources: \(batterySummary())")
        log("AppleSmartBattery: \(smartBattery())")

        var lastType = providingType()
        var tokens: [Int32] = []
        tokens.append(reg(kIOPSNotifyPowerSource) { _ in
            let t = providingType()
            log("EVENT \(kIOPSNotifyPowerSource): providing=\"\(t)\" edge=\(t != lastType) adapter=\(adapterDetails())")
            lastType = t
        })
        tokens.append(reg(kIOPSNotifyAttach) { _ in log("EVENT \(kIOPSNotifyAttach)") })

        var selftest = 0
        let selfName = "local.slapprobe.selftest.\(getpid())"
        tokens.append(reg(selfName) { _ in selftest += 1; log("EVENT \(selfName) (self-test delivery #\(selftest))") })
        let postSt = notify_post(selfName)
        log("notify_post(\"\(selfName)\") status=\(postSt)")

        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            q.sync {
                log("SUMMARY self-test deliveries=\(selftest) (expect 1); providing now=\"\(providingType())\"")
                for t in tokens where t != NOTIFY_TOKEN_INVALID { log("notify_cancel(\(t)) status=\(notify_cancel(t))") }
            }
            log("clean exit"); exit(0)
        }
        dispatchMain()
    }
}
