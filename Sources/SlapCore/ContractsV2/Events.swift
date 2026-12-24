// Events.swift — v2 contract: the unified event model (docs/ARCHITECTURE.md §3).
//
// Every hardware/system source turns its raw callbacks into these value types on its own queue; the app's
// EventHub (serial queue "slapper.events") routes them to the enabled modes through the EventArbiter.
// All times are MonotonicClock seconds (the IOHID timestamp clock). Pure data: no behaviour here.
import Foundation

// MARK: - Envelope

/// Where an event came from (logging, arbitration and the debug injector).
public enum EventSource: String, Codable, Sendable, CaseIterable {
    case accelerometer, lidAngle, clamshell, usb, power, systemPower, screenLock, user, debug
}

/// One routed event. `id` is unique per process run (monotonic counter assigned by the EventHub).
public struct SlapEvent: Sendable, Equatable {
    public var id: UInt64
    /// MonotonicClock seconds when the event happened (for impacts: the trigger time, not the emit time).
    public var time: Double
    public var source: EventSource
    public var kind: SlapEventKind

    public init(id: UInt64, time: Double, source: EventSource, kind: SlapEventKind) {
        self.id = id; self.time = time; self.source = source; self.kind = kind
    }
}

public enum SlapEventKind: Sendable, Equatable {
    /// An impact the detector emitted and the gate accepted (cooldown/arbiter not yet applied).
    case impact(ImpactEvent)
    /// A discrete lid transition (user extra: separate open/close sounds).
    case lid(LidTransition, angle: Double?, via: LidTriggerSource)
    /// A coalesced USB burst (one per plug/unplug, a dock counts once).
    case usb(USBBurst)
    /// Charger connected/disconnected (AC ↔ battery edge).
    case power(PowerEdge, PowerAdapterInfo?)
    /// Screen locked (true) / unlocked (false) — arms/disarms Anti-Theft.
    case screenLock(locked: Bool)
    case sleep(SleepEdge)
    /// Anti-Theft: something touched the Mac while armed.
    case tamper(TamperReason)
}

// MARK: - Lid

/// One lid-angle reading after motion estimation. Angle in degrees (0 = closed, ~110–130 = open),
/// velocity in °/s (negative = closing).
public struct LidReading: Sendable, Equatable {
    public var t: Double
    public var angle: Double
    public var velocity: Double

    public init(t: Double, angle: Double, velocity: Double) {
        self.t = t; self.angle = angle; self.velocity = velocity
    }
}

public enum LidTransition: String, Codable, Sendable, CaseIterable {
    case opened, closed
}

/// How a lid transition was detected: the hinge sensor while moving (preferred, early enough for the close
/// sound) or the IOPMrootDomain clamshell message (fallback, often too late to be heard).
public enum LidTriggerSource: String, Codable, Sendable {
    case angle, clamshell
}

// MARK: - USB

public enum USBEdge: String, Codable, Sendable, CaseIterable {
    case attached, detached
}

/// bInterfaceClass / SubClass / Protocol of one IOUSBHostInterface.
public struct USBInterfaceTriple: Codable, Sendable, Hashable {
    public var cls: Int
    public var sub: Int
    public var proto: Int
    public init(_ cls: Int, _ sub: Int, _ proto: Int) { self.cls = cls; self.sub = sub; self.proto = proto }
}

/// HID PrimaryUsagePage / PrimaryUsage found below a USB device.
public struct USBHIDUsage: Codable, Sendable, Hashable {
    public var page: Int
    public var usage: Int
    public init(_ page: Int, _ usage: Int) { self.page = page; self.usage = usage }
}

public enum USBDeviceCategory: String, Codable, Sendable, CaseIterable {
    case storage, keyboard, mouse, gamepad, audio, camera, iPhone, android, hub, dock, printer, network, serial, other
}

/// Identity and classification of one IOUSBHostDevice, cached at attach (a detached device cannot be read).
/// Never holds an io_service_t: `entryID` is the registry entry ID (unique per object per boot).
public struct USBDeviceInfo: Codable, Sendable, Hashable, Identifiable {
    public var entryID: UInt64
    public var vendorID: Int
    public var productID: Int
    /// "kUSBSerialNumberString", falling back to "USB Serial Number". May be absent or junk ("0", all zeros…).
    public var serial: String?
    public var productName: String?
    public var vendorName: String?
    /// IOKit locationID; `>> 24` is the xHCI bus = physical port on this Mac (bus 0 left-front, bus 1 left-rear).
    public var locationID: UInt32?
    /// bDeviceClass (0x09 hub, 0x11 billboard, 0 = per-interface).
    public var deviceClass: Int
    /// USBPortType (1 captive, 2 internal are ignored by the monitor).
    public var portType: Int?
    public var interfaces: [USBInterfaceTriple]
    public var hidUsages: [USBHIDUsage]
    /// Filled by USBCategorizer after the burst's quiet window (interfaces enumerate late).
    public var category: USBDeviceCategory?

    public var id: UInt64 { entryID }
    /// xHCI bus (physical port group) or nil when locationID is unknown.
    public var portGroup: Int? { locationID.map { Int($0 >> 24) } }

    public init(entryID: UInt64, vendorID: Int, productID: Int, serial: String? = nil, productName: String? = nil,
                vendorName: String? = nil, locationID: UInt32? = nil, deviceClass: Int = 0, portType: Int? = nil,
                interfaces: [USBInterfaceTriple] = [], hidUsages: [USBHIDUsage] = [], category: USBDeviceCategory? = nil) {
        self.entryID = entryID; self.vendorID = vendorID; self.productID = productID; self.serial = serial
        self.productName = productName; self.vendorName = vendorName; self.locationID = locationID
        self.deviceClass = deviceClass; self.portType = portType; self.interfaces = interfaces
        self.hidUsages = hidUsages; self.category = category
    }
}

/// All devices that attached (or detached) on one port group within the coalescer's quiet window.
public struct USBBurst: Sendable, Equatable {
    public var edge: USBEdge
    /// In arrival order. Billboard devices are already removed.
    public var devices: [USBDeviceInfo]
    public var portGroup: Int?
    public var start: Double
    public var end: Double

    public init(edge: USBEdge, devices: [USBDeviceInfo], portGroup: Int?, start: Double, end: Double) {
        self.edge = edge; self.devices = devices; self.portGroup = portGroup; self.start = start; self.end = end
    }
}

// MARK: - Power

public enum PowerEdge: String, Codable, Sendable, CaseIterable {
    case connected, disconnected
}

/// IOPSCopyExternalPowerAdapterDetails, every key optional (MagSafe vs USB-C chargers differ).
public struct PowerAdapterInfo: Codable, Sendable, Hashable {
    public var watts: Int?
    public var name: String?
    public var manufacturer: String?
    public var familyCode: Int?
    public var adapterID: Int?
    public var serial: String?

    public init(watts: Int? = nil, name: String? = nil, manufacturer: String? = nil, familyCode: Int? = nil,
                adapterID: Int? = nil, serial: String? = nil) {
        self.watts = watts; self.name = name; self.manufacturer = manufacturer; self.familyCode = familyCode
        self.adapterID = adapterID; self.serial = serial
    }
}

/// The power state at one moment (PowerSourceMonitor).
public struct PowerSourceSnapshot: Codable, Sendable, Equatable {
    public var onExternalPower: Bool
    public var isCharging: Bool?
    public var batteryPercent: Int?
    public var adapter: PowerAdapterInfo?
    /// ProcessInfo.isLowPowerModeEnabled.
    public var lowPowerMode: Bool

    public init(onExternalPower: Bool, isCharging: Bool? = nil, batteryPercent: Int? = nil,
                adapter: PowerAdapterInfo? = nil, lowPowerMode: Bool = false) {
        self.onExternalPower = onExternalPower; self.isCharging = isCharging; self.batteryPercent = batteryPercent
        self.adapter = adapter; self.lowPowerMode = lowPowerMode
    }
}

// MARK: - System

public enum SleepEdge: String, Codable, Sendable {
    case willSleep, didWake
}

public enum TamperReason: Sendable, Equatable {
    /// Accelerometer motion while armed: peak linear g, or tilt change in degrees.
    case motion(peakG: Double, tiltDegrees: Double)
    case lidMoved(degrees: Double)
    case powerUnplugged
    case usbChanged
}
