// HardwareLog.swift — one log path for SlapHardware: unified logging (subsystem com.biomotion.slapper,
// category hardware) plus an optional handler (e.g. the hwcheck CLI prints every line).
import Foundation
import os

public enum HardwareLog {
    private static let lock = NSLock()
    private static var _handler: ((String) -> Void)?
    static let logger = Logger(subsystem: "com.biomotion.slapper", category: "hardware")

    /// Receives every SlapHardware log line, on whatever thread logged it.
    public static var handler: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    static func log(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        handler?(message)
    }
}
