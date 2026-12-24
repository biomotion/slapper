// USBDeviceInfoTests.swift — USBDeviceMonitor.deviceInfo(entryID:properties:) on recorded IOUSBHostDevice
// property dictionaries (ioreg -p IOUSB -l on this Mac, 2026-10-18; serial numbers replaced by fakes), plus the
// enrichment merge rule and the USBPortType filter. Pure: no IOKit calls.
import Foundation
import Testing
@testable import SlapHardware
import SlapCore

/// Recorded fixtures (subset of the keys IORegistryEntryCreateCFProperties returns).
enum USBFixtures {
    /// Ducky One 3 Mini RGB keyboard behind the dock's USB 2 hub (bus 1). New + legacy keys present.
    static var keyboard: [String: Any] { [
        "idVendor": 12851, "idProduct": 25361, "bDeviceClass": 0, "bDeviceSubClass": 0, "bDeviceProtocol": 0,
        "USB Product Name": "Ducky One 3 Mini RGB", "kUSBProductString": "Ducky One 3 Mini RGB",
        "USB Vendor Name": "Ducky", "kUSBVendorString": "Ducky",
        "kUSBSerialNumberString": "FAKE-SERIAL-001", "USB Serial Number": "FAKE-SERIAL-001",
        "locationID": 17_891_328, "USBPortType": 0, "USBSpeed": 1, "USB Address": 4, "iSerialNumber": 3,
        "sessionID": 7_473_189_178_700,
    ] }
    /// GenesysLogic USB3.1 hub (the dock's root hub): class 09, no serial, USBPortType 5.
    static var hub: [String: Any] { [
        "idVendor": 1507, "idProduct": 1574, "bDeviceClass": 9, "bDeviceProtocol": 3,
        "kUSBProductString": "USB3.1 Hub", "USB Product Name": "USB3.1 Hub",
        "kUSBVendorString": "GenesysLogic", "USB Vendor Name": "GenesysLogic",
        "locationID": 18_874_368, "USBPortType": 5, "iSerialNumber": 0,
        "kUSBContainerID": "f0564b9f-f61d-e011-ac64-0800200c9a66",
    ] }
    /// Legacy key names only (older IOUSBHostFamily / some devices).
    static var legacyOnly: [String: Any] { [
        "idVendor": 0x0781, "idProduct": 0x5581, "bDeviceClass": 0,
        "USB Product Name": "Ultra", "USB Vendor Name": "SanDisk", "USB Serial Number": "FAKE4C530001",
        "locationID": 0x0010_0000,
    ] }
}

@Suite("USBDeviceMonitor.deviceInfo (recorded dictionaries)")
struct USBDeviceInfoTests {
    @Test("keyboard: identity, location → bus 1, class 0, port type 0")
    func keyboard() throws {
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 0x1_0045_9F57, properties: USBFixtures.keyboard))
        #expect(d.entryID == 0x1_0045_9F57 && d.id == 0x1_0045_9F57)
        #expect(d.vendorID == 0x3233 && d.productID == 0x6311)
        #expect(d.serial == "FAKE-SERIAL-001")
        #expect(d.productName == "Ducky One 3 Mini RGB" && d.vendorName == "Ducky")
        #expect(d.locationID == 0x0111_0000 && d.portGroup == 1)
        #expect(d.deviceClass == 0 && d.portType == 0)
        #expect(d.interfaces.isEmpty && d.hidUsages.isEmpty && d.category == nil)   // filled by enrichment
        #expect(USBDeviceMonitor.isReported(d))
    }

    @Test("hub: class 09, no serial, USBPortType 5 is reported")
    func hub() throws {
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 1, properties: USBFixtures.hub))
        #expect(d.vendorID == 0x05E3 && d.productID == 0x0626 && d.deviceClass == 9)
        #expect(d.serial == nil && d.portType == 5 && d.locationID == 0x0120_0000 && d.portGroup == 1)
        #expect(USBDeviceMonitor.isReported(d))
    }

    @Test("legacy key names only")
    func legacyKeys() throws {
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 2, properties: USBFixtures.legacyOnly))
        #expect(d.productName == "Ultra" && d.vendorName == "SanDisk" && d.serial == "FAKE4C530001")
        #expect(d.portType == nil && d.portGroup == 0)
        #expect(USBDeviceMonitor.isReported(d))
    }

    @Test("new keys win over legacy ones when both exist and differ")
    func newKeysWin() throws {
        var p = USBFixtures.keyboard
        p["USB Product Name"] = "Legacy Name"
        p["USB Serial Number"] = "LEGACY"
        p["USB Vendor Name"] = "LegacyVendor"
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 3, properties: p))
        #expect(d.productName == "Ducky One 3 Mini RGB" && d.serial == "FAKE-SERIAL-001" && d.vendorName == "Ducky")
    }

    @Test("an empty new key falls back to the legacy key")
    func emptyNewKeyFallsBack() throws {
        var p = USBFixtures.keyboard
        p["kUSBSerialNumberString"] = ""
        p["kUSBProductString"] = "   "
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 4, properties: p))
        #expect(d.serial == "FAKE-SERIAL-001" && d.productName == "Ducky One 3 Mini RGB")
    }

    @Test("missing / empty serial → nil")
    func missingSerial() throws {
        var p = USBFixtures.keyboard
        p["kUSBSerialNumberString"] = nil
        p["USB Serial Number"] = nil
        #expect(try #require(USBDeviceMonitor.deviceInfo(entryID: 5, properties: p)).serial == nil)
        p["kUSBSerialNumberString"] = ""
        p["USB Serial Number"] = " \0"
        #expect(try #require(USBDeviceMonitor.deviceInfo(entryID: 5, properties: p)).serial == nil)
    }

    @Test("junk serials are kept verbatim (USBIdentity decides plausibility)")
    func junkSerialKept() throws {
        var p = USBFixtures.hub
        p["kUSBSerialNumberString"] = "000000000000"
        #expect(try #require(USBDeviceMonitor.deviceInfo(entryID: 6, properties: p)).serial == "000000000000")
    }

    @Test("missing locationID is nil, never 0 (verify:usb correction); a real 0 stays 0")
    func missingLocation() throws {
        var p = USBFixtures.keyboard
        p["locationID"] = nil
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 7, properties: p))
        #expect(d.locationID == nil && d.portGroup == nil)
        p["locationID"] = 0
        let z = try #require(USBDeviceMonitor.deviceInfo(entryID: 7, properties: p))
        #expect(z.locationID == 0 && z.portGroup == 0)
    }

    @Test("a locationID stored as a negative 32-bit CFNumber keeps its unsigned bits")
    func signedLocation() throws {
        var p = USBFixtures.keyboard
        p["locationID"] = NSNumber(value: Int32(bitPattern: 0x8112_0000))
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 8, properties: p))
        #expect(d.locationID == 0x8112_0000 && d.portGroup == 0x81)
    }

    @Test("USBPortType 1 (captive) and 2 (internal) are not reported; 0, 5 and missing are",
          arguments: [(1, false), (2, false), (0, true), (3, true), (5, true)])
    func portTypeFilter(_ type: Int, _ reported: Bool) throws {
        var p = USBFixtures.keyboard
        p["USBPortType"] = type
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 9, properties: p))
        #expect(d.portType == type)
        #expect(USBDeviceMonitor.isReported(d) == reported)
    }

    @Test("not a USB device dictionary: missing idVendor or idProduct → nil")
    func notADevice() {
        var p = USBFixtures.keyboard
        p["idVendor"] = nil
        #expect(USBDeviceMonitor.deviceInfo(entryID: 10, properties: p) == nil)
        p = USBFixtures.keyboard
        p["idProduct"] = nil
        #expect(USBDeviceMonitor.deviceInfo(entryID: 10, properties: p) == nil)
        #expect(USBDeviceMonitor.deviceInfo(entryID: 10, properties: [:]) == nil)
    }

    @Test("missing bDeviceClass → 0 (per-interface); billboard 0x11 is parsed")
    func deviceClass() throws {
        var p = USBFixtures.keyboard
        p["bDeviceClass"] = nil
        #expect(try #require(USBDeviceMonitor.deviceInfo(entryID: 11, properties: p)).deviceClass == 0)
        p["bDeviceClass"] = 0x11
        #expect(try #require(USBDeviceMonitor.deviceInfo(entryID: 11, properties: p)).deviceClass == 0x11)
    }

    @Test("NSNumber, hex-string and NUL-terminated Data values")
    func valueShapes() throws {
        let p: [String: Any] = [
            "idVendor": NSNumber(value: 0x05AC), "idProduct": "0x12A8", "bDeviceClass": "0",
            "kUSBProductString": Data("iPhone\0\0".utf8), "kUSBSerialNumberString": Data("FAKEUDID01234567\0".utf8),
            "locationID": NSNumber(value: UInt32(0x0010_0000)),
        ]
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 12, properties: p))
        #expect(d.vendorID == 0x05AC && d.productID == 0x12A8 && d.deviceClass == 0)
        #expect(d.productName == "iPhone" && d.serial == "FAKEUDID01234567" && d.locationID == 0x0010_0000)
    }

    @Test("IDs are masked to 16 bits")
    func idMasking() throws {
        var p = USBFixtures.keyboard
        p["idVendor"] = NSNumber(value: Int16(bitPattern: 0x8086))      // signed artifact
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 13, properties: p))
        #expect(d.vendorID == 0x8086)
    }

    @Test("the decision log line never contains the serial number")
    func briefHasNoSerial() throws {
        let d = try #require(USBDeviceMonitor.deviceInfo(entryID: 14, properties: USBFixtures.keyboard))
        let line = USBDeviceMonitor.brief(d)
        #expect(line.contains("3233:6311") && line.contains("Ducky One 3 Mini RGB") && line.contains("0x01110000"))
        #expect(!line.contains("FAKE-SERIAL-001"))
        var p = USBFixtures.keyboard
        p["locationID"] = nil
        #expect(USBDeviceMonitor.brief(try #require(USBDeviceMonitor.deviceInfo(entryID: 14, properties: p))).contains("loc=nil"))
    }
}

@Suite("USBDeviceMonitor enrichment merge")
struct USBEnrichMergeTests {
    private let cached = USBDeviceInfo(entryID: 1, vendorID: 0x046D, productID: 0xC547,
                                       interfaces: [USBInterfaceTriple(3, 1, 2), USBInterfaceTriple(3, 1, 1)],
                                       hidUsages: [USBHIDUsage(1, 2), USBHIDUsage(1, 6)], category: .keyboard)

    @Test("an empty read (device tearing down) keeps the cached interfaces and HID usages")
    func emptyKeepsCache() {
        let d = USBDeviceMonitor.merging(cached, interfaces: [], hidUsages: [])
        #expect(d.interfaces == cached.interfaces && d.hidUsages == cached.hidUsages && d.category == .keyboard)
    }

    @Test("a fresh non-empty read replaces the cache")
    func freshReplaces() {
        let d = USBDeviceMonitor.merging(cached, interfaces: [USBInterfaceTriple(8, 6, 0x50)], hidUsages: [USBHIDUsage(12, 1)])
        #expect(d.interfaces == [USBInterfaceTriple(8, 6, 0x50)] && d.hidUsages == [USBHIDUsage(12, 1)])
    }

    @Test("interfaces and usages merge independently")
    func independent() {
        let d = USBDeviceMonitor.merging(cached, interfaces: [USBInterfaceTriple(3, 0, 0)], hidUsages: [])
        #expect(d.interfaces == [USBInterfaceTriple(3, 0, 0)] && d.hidUsages == cached.hidUsages)
    }

    @Test("a device first seen without interfaces takes whatever the read finds")
    func firstRead() {
        let bare = USBDeviceInfo(entryID: 2, vendorID: 1, productID: 2)
        #expect(USBDeviceMonitor.merging(bare, interfaces: [], hidUsages: []) == bare)
        #expect(USBDeviceMonitor.merging(bare, interfaces: [USBInterfaceTriple(9, 0, 0)], hidUsages: []).interfaces
                == [USBInterfaceTriple(9, 0, 0)])
    }
}

@Suite("USBRegistry value parsing")
struct USBRegistryParsingTests {
    @Test("integers from NSNumber, Swift integers, decimal and hex strings")
    func integers() {
        #expect(USBRegistry.integer(NSNumber(value: 42)) == 42)
        #expect(USBRegistry.integer(42) == 42)
        #expect(USBRegistry.integer(UInt32(7)) == 7)
        #expect(USBRegistry.integer("0x05ac") == 0x05AC)
        #expect(USBRegistry.integer(" 17 ") == 17)
        #expect(USBRegistry.integer("zz") == nil && USBRegistry.integer(nil) == nil && USBRegistry.integer(Data()) == nil)
    }

    @Test("text trims whitespace and NULs; empty is nil")
    func text() {
        #expect(USBRegistry.text("  abc \n") == "abc")
        #expect(USBRegistry.text(Data("xyz\0junk".utf8)) == "xyz")
        #expect(USBRegistry.text("") == nil && USBRegistry.text(Data([0, 0])) == nil && USBRegistry.text(5) == nil)
    }

    @Test("device-tree OSData little-endian UInt32 (phandles)")
    func dataU32() {
        #expect(USBRegistry.dataU32(Data([0xA8, 0x01, 0x00, 0x00])) == 0x1A8)
        #expect(USBRegistry.dataU32(Data([0x02, 0x00, 0x00, 0x00, 0xFF])) == 2)
        #expect(USBRegistry.dataU32(Data([0xA8, 0x01])) == nil && USBRegistry.dataU32("x") == nil)
    }
}
