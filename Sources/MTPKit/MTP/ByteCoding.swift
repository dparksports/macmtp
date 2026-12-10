import Foundation

public enum MTPDecodeError: Error, LocalizedError, Sendable {
    case truncated(needed: Int, remaining: Int)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .truncated(let needed, let remaining):
            return "the data ended early (\(needed) more bytes needed, \(remaining) available)"
        case .malformed(let detail):
            return "the data is malformed (\(detail))"
        }
    }
}

/// A little-endian cursor over received bytes. Every read throws instead of running past the
/// end, because a phone can send anything.
public struct MTPByteReader {
    private let bytes: [UInt8]
    public private(set) var offset = 0

    public init(_ bytes: [UInt8]) { self.bytes = bytes }
    public init(_ data: Data) { self.bytes = [UInt8](data) }

    public var remaining: Int { bytes.count - offset }
    public var isAtEnd: Bool { remaining == 0 }

    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count >= 0, remaining >= count else {
            throw MTPDecodeError.truncated(needed: count, remaining: remaining)
        }
        defer { offset += count }
        return bytes[offset..<offset + count]
    }

    public mutating func uint8() throws -> UInt8 {
        let start = offset
        return try take(1)[start]
    }

    public mutating func uint16() throws -> UInt16 {
        let start = offset
        let slice = try take(2)
        return UInt16(slice[start]) | UInt16(slice[start + 1]) << 8
    }

    public mutating func uint32() throws -> UInt32 {
        let start = offset
        let slice = try take(4)
        return UInt32(slice[start]) | UInt32(slice[start + 1]) << 8
            | UInt32(slice[start + 2]) << 16 | UInt32(slice[start + 3]) << 24
    }

    public mutating func uint64() throws -> UInt64 {
        let low = try uint32()
        let high = try uint32()
        return UInt64(low) | UInt64(high) << 32
    }

    /// A PTP string: one byte counting UTF-16 code units (terminator included), then the units.
    public mutating func string() throws -> String {
        let units = Int(try uint8())
        let raw = try take(units * 2)
        var decoded = [UInt16]()
        decoded.reserveCapacity(units)
        var index = raw.startIndex
        while index < raw.endIndex {
            decoded.append(UInt16(raw[index]) | UInt16(raw[index + 1]) << 8)
            index += 2
        }
        if decoded.last == 0 { decoded.removeLast() }
        return String(decoding: decoded, as: UTF16.self)
    }

    /// A PTP array: a 32-bit element count followed by the elements.
    public mutating func uint16Array() throws -> [UInt16] {
        let count = Int(try uint32())
        guard count <= remaining / 2 else {
            throw MTPDecodeError.malformed("array claims \(count) elements with \(remaining) bytes left")
        }
        return try (0..<count).map { _ in try uint16() }
    }

    public mutating func uint32Array() throws -> [UInt32] {
        let count = Int(try uint32())
        guard count <= remaining / 4 else {
            throw MTPDecodeError.malformed("array claims \(count) elements with \(remaining) bytes left")
        }
        return try (0..<count).map { _ in try uint32() }
    }

    /// Decodes a 32-bit array, or nothing if the data can't be read that way.
    public static func uint32s(in data: Data) -> [UInt32] {
        var reader = MTPByteReader(data)
        return (try? reader.uint32Array()) ?? []
    }

    public mutating func skip(_ count: Int) throws {
        _ = try take(count)
    }

    public mutating func rest() -> [UInt8] {
        let rest = Array(bytes[offset...])
        offset = bytes.count
        return rest
    }
}

/// Builds little-endian MTP containers and datasets.
public struct MTPByteWriter {
    public private(set) var bytes: [UInt8] = []

    public init(capacity: Int = 0) {
        bytes.reserveCapacity(capacity)
    }

    public var count: Int { bytes.count }

    public mutating func append(_ value: UInt8) {
        bytes.append(value)
    }

    public mutating func append(_ value: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    public mutating func append(_ value: UInt32) {
        append(UInt16(truncatingIfNeeded: value))
        append(UInt16(truncatingIfNeeded: value >> 16))
    }

    public mutating func append(_ value: UInt64) {
        append(UInt32(truncatingIfNeeded: value))
        append(UInt32(truncatingIfNeeded: value >> 32))
    }

    public mutating func append(string: String) {
        // The length is a single byte, so a name can hold at most 254 code units plus the terminator.
        let units = Array(string.utf16.prefix(254))
        append(UInt8(units.count + 1))
        for unit in units { append(unit) }
        append(UInt16(0))
    }

    public mutating func append(uint16s values: [UInt16]) {
        append(UInt32(values.count))
        for value in values { append(value) }
    }

    public mutating func append(uint32s values: [UInt32]) {
        append(UInt32(values.count))
        for value in values { append(value) }
    }

    public mutating func append(bytes: [UInt8]) {
        self.bytes.append(contentsOf: bytes)
    }
}
