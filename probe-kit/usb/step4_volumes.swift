// step4_volumes.swift - NSWorkspace volume notifications from a plain CLI (needs a running main run
// loop) plus DiskArbitration on a dispatch queue (no run loop needed) for comparison.
// Usage: step4 [seconds=4] [runloop|nsapp] [both|ws|da]
//   runloop (default): RunLoop.main.run(until:)     nsapp: NSApplication with .prohibited policy
//   both (default) registers NSWorkspace + DiskArbitration; ws / da registers only one of them
// Read-only. Pair it with a DMG attach/detach from another shell to see live events.
import AppKit
import DiskArbitration

var counts: [String: Int] = [:]
var daSession: DASession?

func volInfo(_ n: Notification) -> String {
    let url = n.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
    let name = n.userInfo?[NSWorkspace.localizedVolumeNameUserInfoKey] as? String
    var extra = ""
    if let url, let v = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsLocalKey]) {
        extra = " internal=\(v.volumeIsInternal.map { "\($0)" } ?? "nil") removable=\(v.volumeIsRemovable.map { "\($0)" } ?? "nil")"
            + " ejectable=\(v.volumeIsEjectable.map { "\($0)" } ?? "nil") local=\(v.volumeIsLocal.map { "\($0)" } ?? "nil")"
    }
    return "name=\(name ?? "nil") url=\(url?.path ?? "nil")\(extra) thread=\(Thread.isMainThread ? "main" : "bg")"
}

func daDesc(_ disk: DADisk) -> String {
    guard let d = DADiskCopyDescription(disk) as? [String: Any] else {
        return DADiskGetBSDName(disk).map { String(cString: $0) } ?? "?"
    }
    let keys = [kDADiskDescriptionMediaBSDNameKey, kDADiskDescriptionVolumeNameKey, kDADiskDescriptionDeviceProtocolKey,
                kDADiskDescriptionMediaRemovableKey, kDADiskDescriptionDeviceInternalKey, kDADiskDescriptionDevicePathKey,
                kDADiskDescriptionVolumePathKey].map { $0 as String }
    return keys.compactMap { k in d[k].map { "\(k)=\($0)" } }.joined(separator: " ")
}

@main
enum Step4 {
    static func main() {
        let args = CommandLine.arguments
        let seconds = args.count > 1 ? Double(args[1]) ?? 4 : 4
        let mode = args.count > 2 ? args[2] : "runloop"
        let which = args.count > 3 ? args[3] : "both"
        armHardExit(after: seconds + 2, code: 3)

        let nc = NSWorkspace.shared.notificationCenter
        var tokens: [NSObjectProtocol] = []
        let names: [Notification.Name] = [NSWorkspace.didMountNotification, NSWorkspace.willUnmountNotification,
                                          NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification,
                                          NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                                          NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification]
        for name in names where which != "da" {
            tokens.append(nc.addObserver(forName: name, object: nil, queue: .main) { n in
                counts[n.name.rawValue, default: 0] += 1
                log("NSWorkspace \(n.name.rawValue): \(volInfo(n))")
            })
        }
        log("NSWorkspace.shared.notificationCenter observers registered: \(tokens.count) (mode=\(mode) which=\(which))")

        // DiskArbitration: dispatch-queue based, works without any run loop.
        let daq = DispatchQueue(label: "probe.da")
        daSession = which == "ws" ? nil : DASessionCreate(kCFAllocatorDefault)   // global: must stay alive while registered
        if let session = daSession {
            DASessionSetDispatchQueue(session, daq)
            DARegisterDiskAppearedCallback(session, nil, { disk, _ in
                counts["DA.appeared", default: 0] += 1
                log("DA appeared: \(daDesc(disk))")
            }, nil)
            DARegisterDiskDisappearedCallback(session, nil, { disk, _ in
                counts["DA.disappeared", default: 0] += 1
                log("DA disappeared: \(daDesc(disk))")
            }, nil)
            log("DASessionCreate ok; appeared/disappeared callbacks registered (appeared also replays existing disks)")
        } else {
            log(which == "ws" ? "DiskArbitration not registered (ws only)" : "DASessionCreate returned NULL")
        }

        let finish = {
            log("SUMMARY counts: \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
            for t in tokens { nc.removeObserver(t) }
            log("clean exit"); exit(0)
        }
        if mode == "nsapp" {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: finish)
            app.run()
        } else {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
            finish()
        }
    }
}
