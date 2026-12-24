// step1_usbnotify.swift - arm IOKit matching notifications for IOUSBHostDevice and dump the baseline.
// Usage: step1 [seconds=5] [controlClass]
//   controlClass (optional) is registered with the *same* code path, e.g. "IOMedia" while a DMG is
//   attached/detached from another shell, to prove live publish/match/terminate delivery on this OS.
// Read-only: no IORegistry writes, no device opens (no user clients).
import Foundation
import IOKit

// MARK: identity dump (same field set as usb-watch)

func describeUSBDevice(_ s: io_service_t) -> String {
    var parts: [String] = []
    parts.append("entryID=0x" + String(entryID(s), radix: 16))
    parts.append("class=\(className(s)) name=\"\(entryName(s))\"")
    let vid = propInt(s, "idVendor"), pid = propInt(s, "idProduct")
    parts.append(String(format: "vid=0x%04X pid=0x%04X", vid ?? -1, pid ?? -1))
    parts.append("product=\(firstString(s, "kUSBProductString", "USB Product Name").map { "\"\($0)\"" } ?? "nil")")
    parts.append("vendor=\(firstString(s, "kUSBVendorString", "USB Vendor Name").map { "\"\($0)\"" } ?? "nil")")
    parts.append("serial=\(firstString(s, "kUSBSerialNumberString", "USB Serial Number").map { "\"\($0)\"" } ?? "nil")")
    if let loc = propInt(s, "locationID") { parts.append(String(format: "locationID=0x%08X", UInt32(truncatingIfNeeded: loc))) }
    else { parts.append("locationID=nil") }
    parts.append("USBPortType=\(propInt(s, "USBPortType").map(String.init) ?? "nil")")
    parts.append("bDeviceClass=\(propInt(s, "bDeviceClass").map { String(format: "0x%02X", $0) } ?? "nil")")
    parts.append("USBSpeed=\(propInt(s, "USBSpeed").map(String.init) ?? "nil")")
    parts.append("sessionID=\(propInt(s, "sessionID").map(String.init) ?? "nil")")
    parts.append("UsbTunnel=\(propBool(s, "UsbTunnel").map { $0 ? "Yes" : "No" } ?? "nil")")
    return parts.joined(separator: " ")
}

// MARK: notification plumbing

let q = DispatchQueue(label: "probe.usb.notify")          // serial; all IOKit callbacks land here
var tags: [String] = []                                   // refCon index -> label
var counts: [String: Int] = [:]

let callback: IOServiceMatchingCallback = { refCon, iterator in
    let idx = Int(bitPattern: refCon) - 1
    let tag = tags[idx]
    let n = drain(iterator) { s in log("EVENT \(tag): " + describeUSBDevice(s)) }
    counts[tag, default: 0] += n
    log("EVENT \(tag): drained \(n) object(s) (iterator re-armed)")
}

func register(_ port: IONotificationPortRef, _ cls: String, _ type: String) -> io_iterator_t {
    tags.append("\(cls)/\(type)")
    let refCon = UnsafeMutableRawPointer(bitPattern: tags.count)   // 1-based so it is never nil
    var it: io_iterator_t = 0
    let kr = IOServiceAddMatchingNotification(port, type, IOServiceMatching(cls), callback, refCon, &it)
    log("IOServiceAddMatchingNotification(\(cls), \(type)) kr=\(hex(kr)) iterator=\(it)")
    guard kr == KERN_SUCCESS else { return 0 }
    // Initial drain: returns already-present matches (= baseline) and ARMS the notification.
    let n = drain(it) { s in log("BASELINE \(cls)/\(type): " + describeUSBDevice(s)) }
    log("BASELINE \(cls)/\(type): \(n) object(s) present at registration")
    return it
}

// MARK: port map (locationID top byte -> physical port), all read-only

func dumpControllersAndPortMap() {
    // xHCI controllers are the root's children in the IOUSB plane.
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    var kids: io_iterator_t = 0
    var kr = IORegistryEntryGetChildIterator(root, "IOUSB", &kids)
    log("IORegistryEntryGetChildIterator(root, IOUSB) kr=\(hex(kr))")
    IOObjectRelease(root)
    guard kr == KERN_SUCCESS else { return }
    _ = drain(kids) { ctl in
        let loc = propInt(ctl, "locationID") ?? -1
        var parent: io_registry_entry_t = 0
        kr = IORegistryEntryGetParentEntry(ctl, kIOServicePlane, &parent)
        var drd = "parent kr=\(hex(kr))"
        if kr == KERN_SUCCESS {
            drd = "parent=\(entryName(parent)) port-number=\(propDataU32(parent, "port-number").map(String.init) ?? "nil")"
                + " bus-number=\(propDataU32(parent, "bus-number").map(String.init) ?? "nil")"
                + " function-dock_parent=0x\(String(propDataU32(parent, "function-dock_parent") ?? 0, radix: 16))"
            IOObjectRelease(parent)
        }
        log(String(format: "CONTROLLER %@ class=%@ locationID=0x%08X %@", entryName(ctl), className(ctl),
                   UInt32(truncatingIfNeeded: loc), drd))
    }
    IOObjectRelease(kids)

    var it: io_iterator_t = 0
    kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleHPMInterface"), &it)
    log("IOServiceGetMatchingServices(AppleHPMInterface) kr=\(hex(kr))")
    guard kr == KERN_SUCCESS else { return }
    _ = drain(it) { p in
        // "IOFunctionParent<phandle>" links the HPM port to the device-tree "dock" node; usb-drdN carries
        // the same phandle in "function-dock_parent", which joins locationID's bus byte to a physical port.
        var fp: [String] = []
        var dict: Unmanaged<CFMutableDictionary>?
        let kr2 = IORegistryEntryCreateCFProperties(p, &dict, kCFAllocatorDefault, 0)
        if kr2 == KERN_SUCCESS, let d = dict?.takeRetainedValue() as? [String: Any] {
            fp = d.keys.filter { $0.hasPrefix("IOFunctionParent") }.sorted()
        }
        let portLoc = (searchUp(p, "port-location") as? Data).map { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } ?? "nil"
        log("HPM \(propString(p, "PortDescription") ?? "?") class=\(className(p)) PortNumber=\(propInt(p, "PortNumber") ?? -1)"
            + " PortType=\(propInt(p, "PortType") ?? -1) \(fp.joined(separator: ",")) port-location(DT)=\(portLoc) propsKr=\(hex(kr2))")
    }
    IOObjectRelease(it)
}

@main
enum Step1 {
    static func main() {
        let args = CommandLine.arguments
        let seconds = args.count > 1 ? Double(args[1]) ?? 5 : 5
        let control = args.count > 2 ? args[2] : nil
        armHardExit(after: seconds + 2, code: 3)   // safety net; normal exit is below

        // 0. Class instance counts (same source as `ioclasscount`) vs. registered matches.
        let cc = ioClassCounts()
        log("IOKitDiagnostics class counts: " + ["IOUSBHostDevice", "IOUSBDevice", "IOUSBHostInterface",
            "AppleUSBHostCompositeDevice", "AppleUSBDescriptorCache", "AppleUSBHostRequestCompleter",
            "AppleUSBHostDeviceUserClient", "IOUSBHostInterfaceIterator", "AppleUSB20Hub", "AppleUSB30Hub",
            "AppleUSBCDCCompositeDevice", "IOUSBDeviceController", "IOUSBDeviceInterface"]
            .map { "\($0)=\(cc[$0].map(String.init) ?? "n/a")" }.joined(separator: " "))
        for cls in ["IOUSBHostDevice", "IOUSBDevice", "IOUSBHostInterface"] {
            var it: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &it)
            let n = kr == KERN_SUCCESS ? drain(it) { s in log("  registered \(cls): " + describeUSBDevice(s)) } : -1
            if kr == KERN_SUCCESS { IOObjectRelease(it) }
            log("IOServiceGetMatchingServices(\(cls)) kr=\(hex(kr)) registered=\(n)")
        }

        dumpControllersAndPortMap()

        // 1. Notification port on a private serial queue.
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            log("IONotificationPortCreate returned NULL"); exit(2)
        }
        IONotificationPortSetDispatchQueue(port, q)   // returns void
        log("IONotificationPortCreate ok, machPort=\(IONotificationPortGetMachPort(port)), dispatch queue set")

        var iterators: [io_iterator_t] = []
        q.sync {   // register + initial drain on the delivery queue: no race with the first callback
            for cls in ["IOUSBHostDevice"] + (control.map { [$0] } ?? []) {
                for type in [kIOFirstPublishNotification, kIOFirstMatchNotification, kIOTerminatedNotification] {
                    iterators.append(register(port, cls, type))
                }
            }
        }
        log("armed \(iterators.filter { $0 != 0 }.count)/\(iterators.count) notifications; listening \(seconds)s")

        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            q.sync {
                log("SUMMARY live events per registration: " + tags.map { "\($0)=\(counts[$0] ?? 0)" }.joined(separator: " "))
                for it in iterators where it != 0 { IOObjectRelease(it) }
                IONotificationPortDestroy(port)
            }
            log("clean exit")
            exit(0)
        }
        dispatchMain()
    }
}
