// PowerSourceParsingTests.swift — PowerSourceMonitor.adapterInfo(from:) and snapshot assembly on recorded and
// representative IOPS dictionaries. Pure: no IOKit calls.
import Foundation
import Testing
@testable import SlapHardware
import SlapCore

enum PowerFixtures {
    /// IOPSCopyExternalPowerAdapterDetails on this Mac (2026-10-18): USB-C PD power through a dock (no Name,
    /// no Manufacturer, FamilyCode as a negative CFNumber).
    static var dockPD: [String: Any] { [
        "AdapterID": 0, "AdapterPowerTier": 2, "AdapterVoltage": 20000, "Current": 4250, "Description": "pd charger",
        "FamilyCode": -536_854_518, "IsWireless": false, "PMUConfiguration": 3600, "UsbHvcHvcIndex": 3,
        "UsbHvcMenu": [["Index": 0, "MaxCurrent": 2000, "MaxVoltage": 5000],
                       ["Index": 3, "MaxCurrent": 4250, "MaxVoltage": 20000]],
        "Watts": 85,
    ] }
    /// Representative Apple MagSafe 3 adapter (key set of IOPSCopyExternalPowerAdapterDetails; fake serial).
    static var magSafe: [String: Any] { [
        "AdapterID": 0, "AdapterVoltage": 28000, "Current": 5000, "Description": "pd charger",
        "FamilyCode": -536_854_518, "IsWireless": false, "Manufacturer": "Apple Inc.",
        "Name": "140W USB-C Power Adapter", "Model": "0x7019", "SerialString": "FAKEADAPTER0001", "Watts": 140,
    ] }
    /// Third-party USB-C charger reporting the SDK key names (kIOPSPowerAdapterSerialNumberKey).
    static var thirdParty: [String: Any] { [
        "Watts": 65, "Name": "GaN 65W", "Manufacturer": "Acme", "FamilyCode": 0xE000_400A, "AdapterID": 7,
        "SerialNumber": "FAKE-ACME-1", "SerialString": "IGNORED",
    ] }
    /// IOPSGetPowerSourceDescription of the internal battery on this Mac (serial removed).
    static var battery: [String: Any] { [
        "Battery Provides Time Remaining": true, "Current": 0, "Current Capacity": 80, "DesignCycleCount": 300,
        "Is Charged": false, "Is Charging": false, "Is Present": true, "LPM Active": false, "Max Capacity": 100,
        "Name": "InternalBattery-0", "Power Source ID": 24_379_491, "Power Source State": "AC Power",
        "Time to Empty": 0, "Time to Full Charge": 0, "Transport Type": "Internal", "Type": "InternalBattery",
    ] }
}

@Suite("PowerSourceMonitor.adapterInfo")
struct AdapterInfoTests {
    @Test("this Mac's dock PD power: 85 W, name from Description, family normalised to 0xE000400A")
    func dockPD() {
        let a = PowerSourceMonitor.adapterInfo(from: PowerFixtures.dockPD)
        #expect(a == PowerAdapterInfo(watts: 85, name: "pd charger", manufacturer: nil, familyCode: 0xE000_400A,
                                      adapterID: 0, serial: nil))
    }

    @Test("MagSafe: Name wins over Description, SerialString is the serial")
    func magSafe() {
        let a = PowerSourceMonitor.adapterInfo(from: PowerFixtures.magSafe)
        #expect(a.watts == 140 && a.name == "140W USB-C Power Adapter" && a.manufacturer == "Apple Inc.")
        #expect(a.familyCode == 0xE000_400A && a.adapterID == 0 && a.serial == "FAKEADAPTER0001")
    }

    @Test("SDK key SerialNumber wins over SerialString; a positive family code is kept")
    func thirdParty() {
        let a = PowerSourceMonitor.adapterInfo(from: PowerFixtures.thirdParty)
        #expect(a == PowerAdapterInfo(watts: 65, name: "GaN 65W", manufacturer: "Acme", familyCode: 0xE000_400A,
                                      adapterID: 7, serial: "FAKE-ACME-1"))
    }

    @Test("every key missing → every field nil")
    func empty() {
        #expect(PowerSourceMonitor.adapterInfo(from: [:]) == PowerAdapterInfo())
        #expect(PowerSourceMonitor.adapterInfo(from: ["UsbHvcMenu": [Any](), "IsWireless": false]) == PowerAdapterInfo())
    }

    @Test("Watts missing or 0 → Current × AdapterVoltage (or Voltage)")
    func wattsFallback() {
        var d = PowerFixtures.dockPD
        d["Watts"] = nil
        #expect(PowerSourceMonitor.adapterInfo(from: d).watts == 85)          // 4250 mA × 20 V
        d["Watts"] = 0
        #expect(PowerSourceMonitor.adapterInfo(from: d).watts == 85)
        d["AdapterVoltage"] = nil
        d["Voltage"] = 15000
        #expect(PowerSourceMonitor.adapterInfo(from: d).watts == 64)          // 63.75 rounds to 64
        d["Current"] = nil
        #expect(PowerSourceMonitor.adapterInfo(from: d).watts == nil)
        #expect(PowerSourceMonitor.adapterInfo(from: ["Watts": -5]).watts == nil)
    }

    @Test("family code shapes: negative CFNumber, hex string, decimal string, small values")
    func familyCodes() {
        let cases: [(Any, Int)] = [
            (NSNumber(value: Int32(-536_854_518)), 0xE000_400A), ("0xE000400A", 0xE000_400A),
            ("-536854518", 0xE000_400A), (0, 0), (NSNumber(value: 0x11), 0x11),
        ]
        for (raw, want) in cases {
            #expect(PowerSourceMonitor.adapterInfo(from: ["FamilyCode": raw]).familyCode == want, "\(raw)")
        }
    }

    @Test("blank strings are absent")
    func blanks() {
        let a = PowerSourceMonitor.adapterInfo(from: ["Name": "  ", "Description": "", "Manufacturer": "\0", "SerialString": " "])
        #expect(a.name == nil && a.manufacturer == nil && a.serial == nil)
    }
}

@Suite("PowerSourceMonitor snapshot assembly")
struct PowerSnapshotTests {
    @Test("this Mac on dock power: AC, not charging (optimised), 80 %, adapter attached")
    func onAC() {
        let s = PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [PowerFixtures.battery],
                                            adapterDetails: PowerFixtures.dockPD, lowPowerMode: false)
        #expect(s.onExternalPower && s.isCharging == false && s.batteryPercent == 80 && !s.lowPowerMode)
        #expect(s.adapter == PowerSourceMonitor.adapterInfo(from: PowerFixtures.dockPD))
    }

    @Test("on battery the adapter is nil even if stale details exist ({FamilyCode = 0})")
    func onBattery() {
        var b = PowerFixtures.battery
        b["Power Source State"] = "Battery Power"
        b["Current Capacity"] = 63
        let s = PowerSourceMonitor.snapshot(providingType: "Battery Power", sources: [b],
                                            adapterDetails: ["FamilyCode": 0], lowPowerMode: true)
        #expect(!s.onExternalPower && s.adapter == nil && s.batteryPercent == 63 && s.lowPowerMode)
    }

    @Test("AC with no adapter details (nil or empty) → adapter nil")
    func noDetails() {
        for details in [nil, [String: Any]()] as [[String: Any]?] {
            let s = PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [PowerFixtures.battery],
                                                adapterDetails: details, lowPowerMode: false)
            #expect(s.onExternalPower && s.adapter == nil)
        }
    }

    @Test("no providing type: the battery's Power Source State decides")
    func stateFallback() {
        var b = PowerFixtures.battery
        b["Power Source State"] = "Battery Power"
        #expect(!PowerSourceMonitor.snapshot(providingType: nil, sources: [b], adapterDetails: nil, lowPowerMode: false)
            .onExternalPower)
        b["Power Source State"] = "AC Power"
        #expect(PowerSourceMonitor.snapshot(providingType: nil, sources: [b], adapterDetails: nil, lowPowerMode: false)
            .onExternalPower)
    }

    @Test("a desktop without a battery is on AC with no percentage")
    func desktop() {
        let s = PowerSourceMonitor.snapshot(providingType: nil, sources: [], adapterDetails: nil, lowPowerMode: false)
        #expect(s == PowerSourceSnapshot(onExternalPower: true))
    }

    @Test("percentage from mAh-style capacities, rounded and clamped; Max Capacity 0 → nil")
    func percent() {
        var b = PowerFixtures.battery
        b["Current Capacity"] = 4000
        b["Max Capacity"] = 5000
        #expect(PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [b], adapterDetails: nil, lowPowerMode: false)
            .batteryPercent == 80)
        b["Current Capacity"] = 101
        b["Max Capacity"] = 100
        #expect(PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [b], adapterDetails: nil, lowPowerMode: false)
            .batteryPercent == 100)
        b["Max Capacity"] = 0
        #expect(PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [b], adapterDetails: nil, lowPowerMode: false)
            .batteryPercent == nil)
        b["Max Capacity"] = nil
        b["Current Capacity"] = 55
        #expect(PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [b], adapterDetails: nil, lowPowerMode: false)
            .batteryPercent == 55)
    }

    @Test("only the InternalBattery source counts (a UPS entry is ignored)")
    func ignoresOtherSources() {
        let ups: [String: Any] = ["Type": "UPS", "Current Capacity": 10, "Max Capacity": 100, "Is Charging": true]
        let s = PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [ups, PowerFixtures.battery],
                                            adapterDetails: nil, lowPowerMode: false)
        #expect(s.batteryPercent == 80 && s.isCharging == false)
        let onlyUPS = PowerSourceMonitor.snapshot(providingType: "AC Power", sources: [ups], adapterDetails: nil,
                                                  lowPowerMode: false)
        #expect(onlyUPS.batteryPercent == nil && onlyUPS.isCharging == nil)
    }
}

@Suite("PowerRegistry value parsing")
struct PowerRegistryParsingTests {
    @Test("booleans from CFBoolean/NSNumber and Yes/No strings")
    func bools() {
        #expect(PowerRegistry.bool(kCFBooleanTrue) == true && PowerRegistry.bool(NSNumber(value: false)) == false)
        #expect(PowerRegistry.bool("Yes") == true && PowerRegistry.bool("no") == false && PowerRegistry.bool("maybe") == nil)
        #expect(PowerRegistry.bool(nil) == nil && PowerRegistry.bool(Data()) == nil)
    }

    @Test("UInt32 from NSNumber, hex and negative values")
    func uint32() {
        #expect(PowerRegistry.uint32(NSNumber(value: 15)) == 15)
        #expect(PowerRegistry.uint32("0x0F") == 15)
        #expect(PowerRegistry.uint32(NSNumber(value: Int32(-1))) == UInt32.max)
        #expect(PowerRegistry.uint32("x") == nil)
    }
}
