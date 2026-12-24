// HIDActivity.swift — time since the last keyboard/mouse/trackpad input, for typing gating.
// Reads IOHIDSystem "HIDIdleTime" (ns). One registry property read (~tens of µs): call it per detected
// impact, not per sample.
import Foundation
import IOKit

public enum HIDActivity {
    /// IOHIDSystem, looked up once and kept for the process lifetime (0 if absent).
    private static let hidSystem: io_service_t =
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))

    /// Seconds since the last keyboard/mouse/trackpad input (IOHIDSystem "HIDIdleTime"); nil if unreadable.
    public static func secondsSinceLastInput() -> Double? {
        guard hidSystem != 0,
              let n = IORegistryEntryCreateCFProperty(hidSystem, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber else { return nil }
        return Double(n.uint64Value) / 1e9
    }
}
