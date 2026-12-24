// SystemWatchers.swift - power source, volumes (NSWorkspace + DiskArbitration), sleep/wake, screen lock.
import AppKit
import DiskArbitration
import Foundation
import IOKit
import IOKit.ps
import notify

// MARK: - Power

final class PowerWatcher {
    private var token: Int32 = NOTIFY_TOKEN_INVALID
    private var lastType = ""
    private let ports: PortWatcher
    init(ports: PortWatcher) { self.ports = ports }

    static func providingType() -> String {
        guard let snap = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "nil" }
        return IOPSGetProvidingPowerSourceType(snap)?.takeUnretainedValue() as String? ?? "nil"
    }
    static func adapter() -> [String: Any]? {
        IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any]
    }
    static func describe(_ a: [String: Any]?) -> String {
        guard let a else { return "nil" }
        return a.keys.sorted().map { "\($0)=\(a[$0]!)" }.joined(separator: " ")
    }

    func start() {   // on Core.q
        lastType = Self.providingType()
        let st = notify_register_dispatch(kIOPSNotifyPowerSource, &token, Core.q) { [weak self] _ in self?.changed() }
        Log.event("power.arm", "notify_register_dispatch(\(kIOPSNotifyPowerSource)) status=\(st) token=\(token);"
                  + " now \"\(lastType)\" adapter=\(Self.describe(Self.adapter()))",
                  ["status": Int(st), "providing": lastType, "adapter": nn(Self.adapter())])
    }

    private func changed() {
        let t = Self.providingType(), a = Self.adapter()
        let edge = t != lastType
        Log.event("power.change", "\"\(lastType)\" -> \"\(t)\"\(edge ? "" : " (no AC/battery edge)") adapter=\(Self.describe(a))"
                  + " PowerIn.Active(poll)=\(ports.powerInActivePorts())",
                  ["from": lastType, "to": t, "edge": edge, "adapter": nn(a), "powerInPorts": ports.powerInActivePorts()])
        lastType = t
        // The port poll may lag the notification; report which port carries power once it has caught up.
        Core.q.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            Log.event("power.port", "+500 ms PowerIn.Active ports: \(self.ports.powerInActivePorts())",
                      ["powerInPorts": self.ports.powerInActivePorts()])
        }
    }

    func stop() { if token != NOTIFY_TOKEN_INVALID { notify_cancel(token); token = NOTIFY_TOKEN_INVALID } }
}

// MARK: - Volumes, sleep/wake, lock

final class WorkspaceWatcher {
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var session: DASession?
    private var daReadyMs = Double.infinity
    private var volumeInfo: [String: [String: Any]] = [:]       // path -> attributes captured at mount
    private let usb: USBWatcher
    init(usb: USBWatcher) { self.usb = usb }

    /// Call on the main thread (observers deliver on the main queue and hop to Core.q).
    func start() {
        let ws = NSWorkspace.shared.notificationCenter
        let wsNames: [Notification.Name] = [NSWorkspace.didMountNotification, NSWorkspace.willUnmountNotification,
                                            NSWorkspace.didUnmountNotification, NSWorkspace.willSleepNotification,
                                            NSWorkspace.didWakeNotification, NSWorkspace.screensDidSleepNotification,
                                            NSWorkspace.screensDidWakeNotification]
        for n in wsNames {
            observers.append((ws, ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                let info = note.userInfo
                Core.q.async { self?.workspace(note.name, info) }
            }))
        }
        let dnc = DistributedNotificationCenter.default()
        for n in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            observers.append((dnc, dnc.addObserver(forName: Notification.Name(n), object: nil, queue: .main) { note in
                Core.q.async { Log.event("session", "\(note.name.rawValue) consoleLocked=\(Reg.consoleLocked.map { "\($0)" } ?? "nil")",
                                         ["name": note.name.rawValue, "consoleLocked": nn(Reg.consoleLocked)]) }
            }))
        }
        Core.q.sync {
            Log.event("volume.arm", "\(observers.count) NSWorkspace/distributed observers registered (main run loop)")
            session = DASessionCreate(kCFAllocatorDefault)
            guard let session else { Log.event("volume.arm", "DASessionCreate returned NULL"); return }
            DASessionSetDispatchQueue(session, Core.q)
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            DARegisterDiskAppearedCallback(session, nil, { disk, ctx in
                Unmanaged<WorkspaceWatcher>.fromOpaque(ctx!).takeUnretainedValue().disk(disk, appeared: true)
            }, ctx)
            DARegisterDiskDisappearedCallback(session, nil, { disk, ctx in
                Unmanaged<WorkspaceWatcher>.fromOpaque(ctx!).takeUnretainedValue().disk(disk, appeared: false)
            }, ctx)
            // DA replays already-present disks right after registration; treat the first second as baseline.
            daReadyMs = Clock.ms() + 1000
            Log.event("volume.arm", "DiskArbitration appeared/disappeared callbacks on Core.q")
        }
    }

    private func workspace(_ name: Notification.Name, _ info: [AnyHashable: Any]?) {
        let url = info?[NSWorkspace.volumeURLUserInfoKey] as? URL
        let vname = info?[NSWorkspace.localizedVolumeNameUserInfoKey] as? String
        guard let url else {
            Log.event("session", name.rawValue, ["name": name.rawValue, "consoleLocked": nn(Reg.consoleLocked)])
            return
        }
        // Attributes must be read at mount time: after unmount the path resolves to the parent volume.
        if name == NSWorkspace.didMountNotification {
            let v = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
                                                      .volumeIsLocalKey, .volumeUUIDStringKey])
            volumeInfo[url.path] = ["internal": nn(v?.volumeIsInternal), "removable": nn(v?.volumeIsRemovable),
                                    "ejectable": nn(v?.volumeIsEjectable), "local": nn(v?.volumeIsLocal),
                                    "uuid": nn(v?.volumeUUIDString)]
        }
        let attrs = volumeInfo[url.path] ?? [:]
        if name == NSWorkspace.didUnmountNotification { volumeInfo[url.path] = nil }
        let short = name.rawValue.replacingOccurrences(of: "NSWorkspace", with: "").replacingOccurrences(of: "Notification", with: "")
        func show(_ k: String) -> String { attrs[k].flatMap { $0 is NSNull ? nil : "\($0)" } ?? "?" }
        Log.event("volume", "\(short) \"\(vname ?? "?")\" \(url.path) removable=\(show("removable")) internal=\(show("internal"))",
                  ["event": short, "name": nn(vname), "path": url.path, "attrs": attrs])
    }

    private func disk(_ disk: DADisk, appeared: Bool) {
        guard Clock.ms() >= daReadyMs else { return }       // initial replay of existing disks
        let d = (DADiskCopyDescription(disk) as? [String: Any]) ?? [:]
        let bsd = DADiskGetBSDName(disk).map { String(cString: $0) } ?? "?"
        let devPath = d[kDADiskDescriptionDevicePathKey as String] as? String
        let owner = devPath.flatMap { usb.owner(ofDevicePath: $0) }
        let proto = d[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let vol = d[kDADiskDescriptionVolumeNameKey as String] as? String
        Log.event(appeared ? "disk.appeared" : "disk.disappeared",
                  "\(bsd) vol=\(vol ?? "-") protocol=\(proto ?? "?") removable=\(d[kDADiskDescriptionMediaRemovableKey as String] ?? "?")"
                  + (owner.map { " usb=\(hexID($0.id)) \($0.device.identityKey)" } ?? ""),
                  ["bsd": bsd, "volumeName": nn(vol), "protocol": nn(proto), "devicePath": nn(devPath),
                   "usbEntryID": nn(owner.map { hexID($0.id) }), "usbIdentity": nn(owner?.device.identityKey)])
    }

    func stop() {
        for (c, o) in observers { c.removeObserver(o) }
        observers = []
        if let session { DASessionSetDispatchQueue(session, nil) }
        session = nil
    }
}
