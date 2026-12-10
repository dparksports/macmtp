import Foundation
import IOKit

import CUSBTransport

/// How errors from the USB layer surface to the MTP engine.
public enum MTPTransportError: Error, LocalizedError, Sendable {
    case timeout
    case busy
    case stalled
    case disconnected
    case aborted
    case closed
    case system(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .timeout: return "The phone did not respond in time."
        case .busy: return "Another app is using the phone."
        case .stalled: return "The phone stalled a USB transfer."
        case .disconnected: return "The phone was disconnected."
        case .aborted: return "The USB transfer was aborted."
        case .closed: return "The USB connection is closed."
        case .system(let code): return "USB error \(String(UInt32(bitPattern: code), radix: 16))."
        }
    }

    /// Whether the connection has to be reopened before it can be used again.
    public var isFatal: Bool {
        switch self {
        case .disconnected, .closed, .stalled, .system: return true
        case .timeout, .busy, .aborted: return false
        }
    }

    static func from(_ status: Int32) -> MTPTransportError {
        switch status {
        case Int32(CUSBX_ERR_TIMEOUT): return .timeout
        case Int32(CUSBX_ERR_BUSY): return .busy
        case Int32(CUSBX_ERR_ABORTED): return .aborted
        case Int32(CUSBX_ERR_CLOSED): return .closed
        case Int32(kIOReturnNoDevice), Int32(kIOReturnNotResponding), Int32(kIOReturnNotAttached):
            return .disconnected
        default: return .system(code: status)
        }
    }
}

/// One bulk pipe pair to an MTP device. Every call may block; `abort` and `close` never do.
public protocol MTPTransport: AnyObject {
    /// Largest single USB packet the device sends on the bulk-in pipe.
    var maxPacketSize: Int { get }
    /// Receives up to `buffer.count` bytes and returns how many arrived.
    func read(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int
    func write(_ buffer: UnsafeRawBufferPointer, timeout: TimeInterval) throws
    /// Waits for one event packet and returns its length, or 0 if none arrived before the
    /// timeout. Hardware that can't time out may simply wait until `abort` or `close`.
    func readEvent(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int
    /// Unblocks a pending transfer from another thread, exactly once.
    func abort()
    /// Makes the Mac re-enumerate the device, which to the phone looks like being unplugged and replugged.
    func resetDevice()
    func close()
}
