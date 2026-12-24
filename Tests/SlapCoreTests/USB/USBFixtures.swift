import Foundation
@testable import SlapCore

/// Devices and rules shared by the USB tests (the prototype's fixtures on the SlapCore types).
/// locationID >> 24 is the port group: bus 0 = left-front, bus 1 = left-rear.
enum USBFix {
    static let stick = USBDeviceInfo(entryID: 11, vendorID: 0x0781, productID: 0x5581, serial: "4C530001230512116243",
                                     productName: "Ultra", locationID: 0x0110_0000,
                                     interfaces: [USBInterfaceTriple(8, 6, 0x50)], category: .storage)
    static let otherStickSameModel = USBDeviceInfo(entryID: 12, vendorID: 0x0781, productID: 0x5581,
                                                   serial: "4C530009999999999999", productName: "Ultra",
                                                   locationID: 0x0110_0000, category: .storage)
    static let junkSerialStick = USBDeviceInfo(entryID: 13, vendorID: 0x0781, productID: 0x5581, serial: "0123456789ABCDEF",
                                               locationID: 0x0020_0000, category: .storage)
    static let keyboard = USBDeviceInfo(entryID: 14, vendorID: 0x046D, productID: 0xC31C, productName: "USB Keyboard",
                                        locationID: 0x0010_0000, hidUsages: [USBHIDUsage(1, 6)], category: .keyboard)
    static let hub2 = USBDeviceInfo(entryID: 1, vendorID: 0x2109, productID: 0x2817, productName: "USB2.0 Hub",
                                    locationID: 0x0110_0000, deviceClass: 9, category: .hub)
    static let hub3 = USBDeviceInfo(entryID: 2, vendorID: 0x2109, productID: 0x0817, productName: "USB3.0 Hub",
                                    locationID: 0x0120_0000, deviceClass: 9, category: .hub)
    static let billboard = USBDeviceInfo(entryID: 3, vendorID: 0x2109, productID: 0x0103, productName: "Billboard",
                                         locationID: 0x0113_0000, deviceClass: 0x11)
    static let ethernet = USBDeviceInfo(entryID: 4, vendorID: 0x0BDA, productID: 0x8153, productName: "USB 10/100/1000 LAN",
                                        locationID: 0x0121_0000, interfaces: [USBInterfaceTriple(2, 6, 0)],
                                        category: .network)

    /// A recognisable sound per rule so a decision can be checked by its sound.
    static func sound(_ label: String) -> SoundRef { .file(packID: "test", file: label) }

    static func match(vid: Int? = nil, pid: Int? = nil, serial: String? = nil, name: String? = nil,
                      category: USBDeviceCategory? = nil) -> USBMatch {
        var m = USBMatch()
        m.vendorID = vid; m.productID = pid; m.serial = serial; m.productName = name; m.category = category
        return m
    }

    /// Attach and detach both play `label` unless given.
    static func rule(_ label: String, _ match: USBMatch, attach: SoundRef? = nil, detach: SoundRef? = nil,
                     volume: Double = 1, enabled: Bool = true) -> USBDeviceRule {
        var r = USBDeviceRule()
        r.name = label
        r.match = match
        r.attach = attach ?? sound(label)
        r.detach = detach ?? sound(label)
        r.volume = volume
        r.enabled = enabled
        return r
    }

    /// The prototype's rule table (its `on: [.attach]` keyboard rule is silent on detach here).
    static let rules: [USBDeviceRule] = [
        rule("default.wav", match()),
        rule("storage.wav", match(category: .storage)),
        rule("sandisk-any.wav", match(vid: 0x0781)),
        rule("ultra-model.wav", match(vid: 0x0781, pid: 0x5581)),
        rule("my-own-stick.wav", match(vid: 0x0781, pid: 0x5581, serial: "4C530001230512116243")),
        rule("dock.wav", match(category: .dock)),
        rule("keyboard-in.wav", match(category: .keyboard), detach: SoundRef.none),
    ]

    static func settings(_ rules: [USBDeviceRule] = USBFix.rules, playForUnlisted: Bool = true,
                         volume: Double = 1) -> USBModeSettings {
        var s = USBModeSettings()
        s.enabled = true
        s.rules = rules
        s.playForUnlistedDevices = playForUnlisted
        s.volume = volume
        return s
    }

    static func burst(_ edge: USBEdge = .attached, _ devices: [USBDeviceInfo], at t: Double = 0) -> USBBurst {
        USBBurst(edge: edge, devices: devices, portGroup: devices.first?.portGroup, start: t, end: t)
    }

    static func decide(_ device: USBDeviceInfo, _ edge: USBEdge = .attached,
                       settings: USBModeSettings = USBFix.settings()) -> USBRuleMatch? {
        USBRuleEngine.decide(burst(edge, [device]), settings: settings)
    }

    /// Same identity, new registry entry (what a re-enumeration looks like).
    static func reenumerated(_ device: USBDeviceInfo, entryID: UInt64) -> USBDeviceInfo {
        var d = device
        d.entryID = entryID
        return d
    }

    static func device(_ entryID: UInt64, vid: Int = 0x1234, pid: Int = 0x0001, serial: String? = nil,
                       name: String? = nil, location: UInt32? = 0x0110_0000, deviceClass: Int = 0,
                       interfaces: [USBInterfaceTriple] = [], hid: [USBHIDUsage] = [],
                       category: USBDeviceCategory? = nil) -> USBDeviceInfo {
        USBDeviceInfo(entryID: entryID, vendorID: vid, productID: pid, serial: serial, productName: name,
                      locationID: location, deviceClass: deviceClass, interfaces: interfaces, hidUsages: hid,
                      category: category)
    }
}
