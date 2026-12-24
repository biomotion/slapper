// HardwareContractTests.swift — compile-time signatures of the phase-B SlapHardware API (closures never run:
// the bodies are stubs) plus the real constants. Live, read-only device checks belong in opt-in tests gated by
// SLAPHW_LIVE=1 (added by B-lid-hw / B-usb-hw / B-power-hw), never in the default `make test`.
import Foundation
import Testing
import SlapCore
import SlapHardware

@Suite("SlapHardware v2 contract")
struct HardwareContractTests {
    @Test("stubbed hardware APIs keep their signatures")
    func signatures() {
        let _: ([UInt8], Int) -> Double? = LidAngleReport.decodeFine(_:length:)
        let _: ([UInt8], Int) -> Double? = LidAngleReport.decodeCoarse(_:length:)
        let _: () -> LidAngleService = LidAngleService.init
        let _: () -> Bool = LidAngleService.isPresent
        _ = { (s: LidAngleService) -> (DispatchQueue, LidServiceState, LidRawReading?) in
            s.onReading = { _ in }; s.onStateChange = { _ in }
            s.start(pollHz: 10); s.setPollRate(30); s.stop()
            return (s.queue, s.state, s.readOnce())
        }

        let _: (DispatchQueue) -> SystemPowerMonitor = SystemPowerMonitor.init(queue:)
        let _: () -> ClamshellState? = SystemPowerMonitor.clamshellState
        let _: () -> UInt32? = SystemPowerMonitor.systemCapabilities
        let _: () -> Bool? = SystemPowerMonitor.sleepDisabled
        _ = { (m: SystemPowerMonitor) -> Bool in
            m.onEvent = { _ in }; m.willSleepHold = { 0 }; m.stop(); return m.start()
        }

        let _: (DispatchQueue) -> PowerSourceMonitor = PowerSourceMonitor.init(queue:)
        let _: () -> PowerSourceSnapshot = PowerSourceMonitor.snapshot
        let _: ([String: Any]) -> PowerAdapterInfo = PowerSourceMonitor.adapterInfo(from:)
        _ = { (m: PowerSourceMonitor) -> Bool in m.onChange = { _ in }; m.stop(); return m.start() }

        let _: () -> USBDeviceMonitor = USBDeviceMonitor.init
        let _: () -> [Int: String] = USBDeviceMonitor.portLabels
        let _: (UInt64, [String: Any]) -> USBDeviceInfo? = USBDeviceMonitor.deviceInfo(entryID:properties:)
        _ = { (m: USBDeviceMonitor, d: USBDeviceInfo) -> ([USBDeviceInfo], USBDeviceInfo, [USBDeviceInfo], DispatchQueue) in
            m.onEvent = { _ in }; m.stop()
            return (m.start(), m.enrich(d), m.present, m.queue)
        }
    }

    @Test("verified constants (probe-kit/lid)")
    func constants() {
        #expect(LidAngleReport.vendorID == 0x05AC && LidAngleReport.productID == 0x8104)
        #expect(LidAngleReport.usagePage == 0x20 && LidAngleReport.usage == 0x8A)
        #expect(LidAngleReport.fineReportID == 7 && LidAngleReport.coarseReportID == 1 && LidAngleReport.bufferSize >= 3)
        #expect(SystemPowerMonitor.msgClamshellStateChange == 0xE003_4100)
        #expect(SystemPowerMonitor.msgSystemWillSleep == 0xE000_0280 && SystemPowerMonitor.msgCanSystemSleep == 0xE000_0270)
        #expect(SystemPowerMonitor.msgSystemHasPoweredOn == 0xE000_0300)
        #expect(SystemPowerMonitor.clamshellClosedBit == 1 && SystemPowerMonitor.clamshellCausesSleepBit == 2)
        #expect(SystemPowerMonitor.maxSleepHold <= 2)
    }
}
