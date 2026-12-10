import Foundation

import CUSBTransport

/// The MTP interface of a real phone, opened through IOKit.
public final class IOKitUSBTransport: MTPTransport, @unchecked Sendable {
    private var handle: OpaquePointer?
    public let maxPacketSize: Int
    private let lock = NSLock()

    /// Opens the phone's MTP interface exclusively.
    public init(device: USBDevice) throws {
        guard let interface = device.mtpInterface else {
            throw MTPError.unsupported("this device has no file-transfer interface")
        }
        var opened: OpaquePointer?
        let status = cusbx_open(&opened, device.registryID, Int32(interface.number))
        guard status == CUSBX_OK, let opened else {
            throw MTPTransportError.from(status)
        }
        handle = opened
        maxPacketSize = max(Int(cusbx_max_packet_size_in(opened)), 64)
    }

    deinit {
        close()
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        let handle = try usableHandle()
        var size = UInt32(buffer.count)
        let status = cusbx_bulk_read(handle, buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &size, Self.milliseconds(timeout), 0)
        guard status == CUSBX_OK else { throw MTPTransportError.from(status) }
        return Int(size)
    }

    public func write(_ buffer: UnsafeRawBufferPointer, timeout: TimeInterval) throws {
        let handle = try usableHandle()
        let status = cusbx_bulk_write(handle, buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), UInt32(buffer.count), Self.milliseconds(timeout))
        guard status == CUSBX_OK else { throw MTPTransportError.from(status) }
    }

    public func readEvent(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        let handle = try usableHandle()
        var size = UInt32(buffer.count)
        let status = cusbx_interrupt_read(handle, buffer.baseAddress?.assumingMemoryBound(to: UInt8.self), &size, Self.milliseconds(timeout))
        // No interrupt pipe simply means the phone doesn't report changes.
        if status == CUSBX_ERR_INVALID { return 0 }
        guard status == CUSBX_OK else { throw MTPTransportError.from(status) }
        return Int(size)
    }

    public func abort() {
        lock.lock()
        let current = handle
        lock.unlock()
        guard let current else { return }
        _ = cusbx_abort(current)
    }

    public func resetDevice() {
        lock.lock()
        let current = handle
        lock.unlock()
        guard let current else { return }
        _ = cusbx_reset_device(current)
    }

    public func close() {
        lock.lock()
        let current = handle
        handle = nil
        lock.unlock()
        guard let current else { return }
        cusbx_close(current)
    }

    private func usableHandle() throws -> OpaquePointer {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw MTPTransportError.closed }
        return handle
    }

    private static func milliseconds(_ seconds: TimeInterval) -> UInt32 {
        UInt32(max(1, (seconds * 1000).rounded()))
    }
}
