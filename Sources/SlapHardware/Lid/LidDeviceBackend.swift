// LidDeviceBackend.swift — the las device access behind LidAngleService (IOKit), plus the seam tests fake.
//
// READ-ONLY (docs/ARCHITECTURE.md §11, enforced by ReadOnlyGuardTests): matching through an IOHIDManager that is
// never opened or scheduled, IOHIDDeviceOpen(kIOHIDOptionsTypeNone), synchronous Feature GetReport, an input-report
// and a removal callback on the service queue, close. No registry property writes, no output/feature reports, no
// exclusive access, no other SPU device.
//
// Lifetime of an activated device (same pattern as the M1 accelerometer connection): the callback context holds +1
// on the IOKitLidDevice until IOHID runs the cancel handler on the service queue, which closes the device, frees the
// input buffer and signals `waitClosed`. A device that was never activated (readOnce) is closed directly.
import Foundation
import IOKit
import IOKit.hid
import SlapCore

/// Result of matching + opening the las device.
enum LidOpenResult {
    case opened(LidDevice)
    /// No las device matched (this Mac has no lid angle sensor, or it is gone from the registry).
    case notFound
    /// Matched but could not be opened (user-facing text).
    case failed(String)
}

/// What LidAngleService needs from the system (real IOKit, or a fake in SlapHardwareTests).
protocol LidBackend: AnyObject {
    /// Registry match only (no IOHIDDevice is created or opened).
    func isPresent() -> Bool
    /// Matches and opens the las device (not scheduled: no callbacks until `activate`).
    func openDevice() -> LidOpenResult
}

/// One opened las device. Every member except `waitClosed` is called on the service queue.
protocol LidDevice: AnyObject {
    /// Synchronous GetReport(Feature, id) into `buffer` (≈1 ms IPC). Returns the IOReturn and the report length.
    func getFeatureReport(_ id: UInt8, _ buffer: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> (IOReturn, Int)
    /// Starts delivering input reports and removal on `queue` (both handlers run there). At most once.
    func activate(queue: DispatchQueue,
                  onInputReport: @escaping (_ result: IOReturn, _ bytes: UnsafePointer<UInt8>, _ length: Int) -> Void,
                  onRemoved: @escaping () -> Void)
    /// Ends delivery and closes the device: activated → cancel (the close runs in the cancel handler on the queue),
    /// otherwise closed right away. Idempotent.
    func invalidate()
    /// Waits (off the service queue) until the device is closed after `invalidate`. Call at most once.
    func waitClosed(timeout: Double) -> Bool
    /// Closes now if the cancel handler has not (stop() after a cancel-handler timeout).
    func forceClose(_ why: String)
}

// MARK: - IOReturn text

/// "0xe00002db (kIOReturnNoSpace)": describeIOReturn plus the codes GetReport/open return on las.
func lidIOReturnText(_ r: IOReturn) -> String {
    let extra: [UInt32: String] = [
        0xE000_02DB: "kIOReturnNoSpace", 0xE000_02ED: "kIOReturnNotResponding", 0xE000_02D9: "kIOReturnNotAttached",
        0xE000_02C0: "kIOReturnNoDevice", 0xE000_02D6: "kIOReturnTimeout", 0xE000_02D7: "kIOReturnOffline",
        0xE000_02CA: "kIOReturnIOError", 0xE000_02E3: "kIOReturnNoPower", 0xE000_02E7: "kIOReturnUnderrun",
        0xE000_02D5: "kIOReturnBusy",
    ]
    if let name = extra[UInt32(bitPattern: r)] { return String(format: "0x%08x (%@)", UInt32(bitPattern: r), name) }
    return describeIOReturn(r)
}

// MARK: - IOKit backend

final class IOKitLidBackend: LidBackend {
    /// {VendorID, ProductID, PrimaryUsagePage, PrimaryUsage}: matches only las (probe:lid exp 3). The literal
    /// "UsagePage"/"Usage" keys are ignored by matching and would also match accel, gyro and als.
    static var matching: [String: Any] {
        [kIOHIDVendorIDKey: LidAngleReport.vendorID, kIOHIDProductIDKey: LidAngleReport.productID,
         kIOHIDPrimaryUsagePageKey: LidAngleReport.usagePage, kIOHIDPrimaryUsageKey: LidAngleReport.usage]
    }

    func isPresent() -> Bool {
        guard let base = IOServiceMatching(kIOHIDDeviceKey) else { return false }
        let dict = base as NSMutableDictionary
        for (k, v) in Self.matching { dict[k] = v }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, dict as CFDictionary)
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }

    func openDevice() -> LidOpenResult {
        let none = IOOptionBits(kIOHIDOptionsTypeNone)
        // Used only as a matcher: never opened, scheduled or activated (the device is opened on its own).
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, none)
        IOHIDManagerSetDeviceMatching(manager, Self.matching as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !devices.isEmpty else {
            return .notFound
        }
        var lastError: IOReturn = kIOReturnSuccess
        for device in devices {
            let r = IOHIDDeviceOpen(device, none)
            if r == kIOReturnSuccess { return .opened(IOKitLidDevice(manager: manager, device: device)) }
            lastError = r
            HardwareLog.log("las IOHIDDeviceOpen -> \(lidIOReturnText(r))")
        }
        return .failed("無法開啟開合角度感測器（\(lidIOReturnText(lastError))）")
    }
}

private let lidInputCallback: IOHIDReportCallback = { ctx, result, _, _, _, report, length in
    guard let ctx else { return }
    Unmanaged<IOKitLidDevice>.fromOpaque(ctx).takeUnretainedValue().deliverInput(result, report, length)
}

private let lidRemovalCallback: IOHIDCallback = { ctx, _, _ in
    guard let ctx else { return }
    Unmanaged<IOKitLidDevice>.fromOpaque(ctx).takeUnretainedValue().deliverRemoval()
}

final class IOKitLidDevice: LidDevice {
    static let inputBufferSize = 64

    /// Kept alive with the device it matched (released with this object).
    private let manager: IOHIDManager
    let device: IOHIDDevice
    // Touched on the service queue only.
    private var inputBuffer: UnsafeMutablePointer<UInt8>?
    private var activated = false
    private var invalidated = false
    private var closed = false
    private var onInput: ((IOReturn, UnsafePointer<UInt8>, Int) -> Void)?
    private var onRemoved: (() -> Void)?
    private let closedSignal = DispatchSemaphore(value: 0)

    init(manager: IOHIDManager, device: IOHIDDevice) {
        self.manager = manager
        self.device = device
    }

    func getFeatureReport(_ id: UInt8, _ buffer: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> (IOReturn, Int) {
        var length = CFIndex(capacity)
        let r = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, CFIndex(id), buffer, &length)
        return (r, Int(length))
    }

    func activate(queue: DispatchQueue, onInputReport: @escaping (IOReturn, UnsafePointer<UInt8>, Int) -> Void,
                  onRemoved: @escaping () -> Void) {
        guard !activated, !invalidated else { return }
        activated = true
        onInput = onInputReport
        self.onRemoved = onRemoved
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.inputBufferSize)
        buffer.initialize(repeating: 0, count: Self.inputBufferSize)
        inputBuffer = buffer
        let ctx = Unmanaged.passRetained(self)               // released by the cancel handler
        IOHIDDeviceRegisterInputReportCallback(device, buffer, Self.inputBufferSize, lidInputCallback, ctx.toOpaque())
        IOHIDDeviceRegisterRemovalCallback(device, lidRemovalCallback, ctx.toOpaque())
        IOHIDDeviceSetDispatchQueue(device, queue)
        IOHIDDeviceSetCancelHandler(device) { ctx.takeRetainedValue().didCancel() }
        IOHIDDeviceActivate(device)
    }

    fileprivate func deliverInput(_ result: IOReturn, _ report: UnsafeMutablePointer<UInt8>, _ length: Int) {
        guard !invalidated else { return }
        onInput?(result, UnsafePointer(report), length)
    }

    fileprivate func deliverRemoval() {
        guard !invalidated else { return }
        onRemoved?()
    }

    func invalidate() {
        guard !invalidated else { return }
        invalidated = true
        if activated {
            IOHIDDeviceCancel(device)                        // the cancel handler closes it
        } else {
            closeIfNeeded("readOnce")
            closedSignal.signal()
        }
    }

    /// Runs on the service queue once IOHID has delivered its last callback for this device.
    private func didCancel() {
        closeIfNeeded("cancel handler")
        onInput = nil
        onRemoved = nil
        inputBuffer?.deallocate()
        inputBuffer = nil
        closedSignal.signal()
    }

    func waitClosed(timeout: Double) -> Bool {
        closedSignal.wait(timeout: .now() + timeout) == .success
    }

    func forceClose(_ why: String) { closeIfNeeded(why) }

    private func closeIfNeeded(_ why: String) {
        guard !closed else { return }
        closed = true
        let r = IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess || why != "readOnce" {
            HardwareLog.log("las IOHIDDeviceClose (\(why)) -> \(lidIOReturnText(r))")
        }
    }
}

// iokit_common_err(…) codes are function-like macros Swift does not import.
/// kIOReturnUnderrun: GetReport succeeded but the report was not a plausible angle.
let lidReturnUnderrun = IOReturn(bitPattern: 0xE000_02E7)
/// kIOReturnNotResponding: what simulated failures report.
let lidReturnNotResponding = IOReturn(bitPattern: 0xE000_02ED)
