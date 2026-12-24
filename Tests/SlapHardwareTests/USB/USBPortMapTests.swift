// USBPortMapTests.swift — the xHCI bus → physical port label join, with the values recorded by probe:usb and
// confirmed by verify:usb (usb-drd0 function-dock_parent 0x1a8 = Port-USB-C@1 "left-front", usb-drd1 0x1a9 =
// Port-USB-C@2 "left-rear", MagSafe 0x1aa without a controller). Pure.
import Foundation
import Testing
@testable import SlapHardware

@Suite("USB port labels")
struct USBPortMapTests {
    static let controllers = [
        USBPortMap.Controller(bus: 0, phandle: 0x1A8, portNumber: 1),
        USBPortMap.Controller(bus: 1, phandle: 0x1A9, portNumber: 2),
    ]
    static let ports = [
        USBPortMap.Port(phandles: [0x1A8], portType: 2, portNumber: 1, location: "left-front", description: "Port-USB-C@1"),
        USBPortMap.Port(phandles: [0x1A9], portType: 2, portNumber: 2, location: "left-rear", description: "Port-USB-C@2"),
        USBPortMap.Port(phandles: [0x1AA], portType: 17, portNumber: 1, location: "left-rear", description: "Port-MagSafe 3@1"),
    ]

    @Test("this Mac: bus 0 = 左前 USB-C, bus 1 = 左後 USB-C; MagSafe has no bus")
    func thisMac() {
        #expect(USBPortMap.labels(controllers: Self.controllers, ports: Self.ports) == [0: "左前 USB-C", 1: "左後 USB-C"])
    }

    @Test("the phandle join does not depend on listing order")
    func orderIndependent() {
        let labels = USBPortMap.labels(controllers: Self.controllers.reversed(), ports: Self.ports.reversed())
        #expect(labels == [0: "左前 USB-C", 1: "左後 USB-C"])
    }

    @Test("without phandles, drd port-number joins USB-C ports (PortType 2) only")
    func portNumberFallback() {
        let ctl = [USBPortMap.Controller(bus: 0, phandle: nil, portNumber: 1),
                   USBPortMap.Controller(bus: 1, phandle: nil, portNumber: 2)]
        var ports = Self.ports.map { p -> USBPortMap.Port in var q = p; q.phandles = []; return q }
        #expect(USBPortMap.labels(controllers: ctl, ports: ports) == [0: "左前 USB-C", 1: "左後 USB-C"])
        ports = [ports[2]]                                     // only MagSafe (PortType 17, PortNumber 1)
        #expect(USBPortMap.labels(controllers: ctl, ports: ports).isEmpty)
    }

    @Test("unknown phandle and port number → no label (empty map, nothing hard-coded)")
    func unknown() {
        let ctl = [USBPortMap.Controller(bus: 3, phandle: 0x999, portNumber: 9)]
        #expect(USBPortMap.labels(controllers: ctl, ports: Self.ports).isEmpty)
        #expect(USBPortMap.labels(controllers: [], ports: Self.ports).isEmpty)
        #expect(USBPortMap.labels(controllers: Self.controllers, ports: []).isEmpty)
    }

    @Test("a port without a device-tree location is named by its number")
    func noLocation() {
        let p = USBPortMap.Port(phandles: [1], portType: 2, portNumber: 1, location: nil, description: "Port-USB-C@1")
        #expect(USBPortMap.label(for: p) == "USB-C 連接埠 1")
        let bare = USBPortMap.Port(phandles: [1], portType: nil, portNumber: nil, location: nil, description: nil)
        #expect(USBPortMap.label(for: bare) == nil)
    }

    @Test("location words", arguments: [
        ("left-front", "左前"), ("left-rear", "左後"), ("right-front", "右前"), ("right-rear", "右後"),
        ("Left-Back", "左後"), ("left", "左側"), ("rear", "背面"), ("front", "前方"), ("top-hinge", "top-hinge"),
    ])
    func locations(_ raw: String, _ want: String) {
        #expect(USBPortMap.locationName(raw) == want)
    }

    @Test("an empty location is no location")
    func emptyLocation() {
        #expect(USBPortMap.locationName("  ") == nil)
    }

    @Test("connector names from PortDescription, PortType fallback")
    func connectors() {
        #expect(USBPortMap.connectorName(description: "Port-USB-C@1", portType: 2) == "USB-C")
        #expect(USBPortMap.connectorName(description: "Port-MagSafe 3@1", portType: 17) == "MagSafe 3")
        #expect(USBPortMap.connectorName(description: "Port-USB-A", portType: nil) == "USB-A")
        #expect(USBPortMap.connectorName(description: nil, portType: 2) == "USB-C")
        #expect(USBPortMap.connectorName(description: "Port-@1", portType: nil) == "USB")
    }
}
