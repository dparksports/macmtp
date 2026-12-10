import Foundation

/// What the phone says about itself. Field order follows the MTP DeviceInfo dataset.
public struct MTPDeviceInfo: Sendable, Equatable {
    public let standardVersion: UInt16
    public let vendorExtensionID: UInt32
    public let mtpVersion: UInt16
    public let extensions: String
    public let functionalMode: UInt16
    public let operations: Set<UInt16>
    public let events: Set<UInt16>
    public let manufacturer: String
    public let model: String
    public let deviceVersion: String
    public let serialNumber: String

    public init(_ data: Data) throws {
        var reader = MTPByteReader(data)
        standardVersion = try reader.uint16()
        vendorExtensionID = try reader.uint32()
        mtpVersion = try reader.uint16()
        extensions = try reader.string()
        functionalMode = try reader.uint16()
        operations = Set(try reader.uint16Array())
        events = Set(try reader.uint16Array())
        _ = try reader.uint16Array()    // device properties supported
        _ = try reader.uint16Array()    // capture formats
        _ = try reader.uint16Array()    // playback formats
        manufacturer = try reader.string()
        model = try reader.string()
        deviceVersion = try reader.string()
        serialNumber = try reader.string()
    }

    public func supports(_ operation: MTPOperation) -> Bool {
        operations.contains(operation.rawValue)
    }
}

/// One storage area on the phone (internal storage or an SD card).
public struct MTPStorageInfo: Sendable, Equatable {
    public static let readWrite: UInt16 = 0

    public let storageType: UInt16
    public let fileSystemType: UInt16
    public let accessCapability: UInt16
    public let maxCapacity: UInt64
    public let freeSpace: UInt64
    public let freeSpaceInObjects: UInt32
    public let description: String
    public let volumeIdentifier: String

    public init(_ data: Data) throws {
        var reader = MTPByteReader(data)
        storageType = try reader.uint16()
        fileSystemType = try reader.uint16()
        accessCapability = try reader.uint16()
        maxCapacity = try reader.uint64()
        freeSpace = try reader.uint64()
        freeSpaceInObjects = try reader.uint32()
        description = try reader.string()
        volumeIdentifier = try reader.string()
    }

    public var isReadOnly: Bool { accessCapability != Self.readWrite }
}

/// Everything the phone reports about one file or folder, in ObjectInfo dataset order.
public struct MTPObjectInfo: Sendable, Hashable {
    public static let unknownSize: UInt32 = 0xFFFFFFFF

    public var storageID: UInt32
    public var format: UInt16
    public var protectionStatus: UInt16 = 0
    /// Capped at `unknownSize`, since the field is 32 bits.
    public var size: UInt32
    public var thumbFormat: UInt16 = 0
    public var thumbSize: UInt32 = 0
    public var thumbWidth: UInt32 = 0
    public var thumbHeight: UInt32 = 0
    public var imageWidth: UInt32 = 0
    public var imageHeight: UInt32 = 0
    public var imageBitDepth: UInt32 = 0
    public var parent: UInt32
    public var associationType: UInt16 = 0
    public var associationDesc: UInt32 = 0
    public var sequenceNumber: UInt32 = 0
    public var filename: String
    public var dateCreated: String
    public var dateModified: String
    public var keywords: String = ""

    /// Whether a parse failure in the trailing (optional) part of the dataset was tolerated.
    public private(set) var isTruncated = false

    public init(storageID: UInt32, format: UInt16, size: UInt32, parent: UInt32, filename: String, created: Date?, modified: Date?) {
        self.storageID = storageID
        self.format = format
        self.size = size
        self.parent = parent
        self.filename = filename
        self.dateCreated = created.map(MTPDateString.format) ?? ""
        self.dateModified = modified.map(MTPDateString.format) ?? ""
    }

    public init(_ data: Data) throws {
        var reader = MTPByteReader(data)
        storageID = try reader.uint32()
        format = try reader.uint16()
        protectionStatus = try reader.uint16()
        size = try reader.uint32()
        thumbFormat = try reader.uint16()
        thumbSize = try reader.uint32()
        thumbWidth = try reader.uint32()
        thumbHeight = try reader.uint32()
        imageWidth = try reader.uint32()
        imageHeight = try reader.uint32()
        imageBitDepth = try reader.uint32()
        parent = try reader.uint32()
        associationType = try reader.uint16()
        associationDesc = try reader.uint32()
        sequenceNumber = try reader.uint32()
        filename = try reader.string()
        // Some phones leave out the timestamps; a missing name is the only fatal problem.
        let created = try? reader.string()
        let modified = try? reader.string()
        dateCreated = created ?? ""
        dateModified = modified ?? ""
        isTruncated = modified == nil
        if !reader.isAtEnd {
            keywords = (try? reader.string()) ?? ""
        }
    }

    public func encoded() -> Data {
        var writer = MTPByteWriter()
        writer.append(storageID)
        writer.append(format)
        writer.append(protectionStatus)
        writer.append(size)
        writer.append(thumbFormat)
        writer.append(thumbSize)
        writer.append(thumbWidth)
        writer.append(thumbHeight)
        writer.append(imageWidth)
        writer.append(imageHeight)
        writer.append(imageBitDepth)
        writer.append(parent)
        writer.append(associationType)
        writer.append(associationDesc)
        writer.append(sequenceNumber)
        writer.append(string: filename)
        writer.append(string: dateCreated)
        writer.append(string: dateModified)
        writer.append(string: keywords)
        return Data(writer.bytes)
    }
}
