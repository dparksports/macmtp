import Foundation

import MTPKit

/// Where something is on the phone, spelled so that it survives a reconnect.
///
/// A handle is only good for one connection; the path from the storage's root is good for as
/// long as the file exists. So the path is what gets kept.
public struct PhoneFileReference: Codable, Hashable, Sendable {
    public var storageID: UInt32
    /// The folders from the storage's root down to the one holding the file.
    public var folderPath: [String]
    public var name: String
    /// Nil when the phone didn't say, which it doesn't for files of 4 GB or more.
    public var size: UInt64?
    /// The phone's own text for when the file last changed, which is what it reports.
    public var modified: String?
    public var isDirectory: Bool

    public init(
        storageID: UInt32,
        folderPath: [String],
        name: String,
        size: UInt64?,
        modified: String?,
        isDirectory: Bool
    ) {
        self.storageID = storageID
        self.folderPath = folderPath
        self.name = name
        self.size = size
        self.modified = modified
        self.isDirectory = isDirectory
    }

    /// Describes an object the phone listed. `folderPath` is the route taken to reach it.
    public init(_ object: PhoneObject, in folderPath: [String]) {
        self.init(
            storageID: object.storageID,
            folderPath: folderPath,
            name: object.name,
            size: object.isSizeKnown ? object.size : nil,
            modified: object.info.dateModified.isEmpty ? nil : object.info.dateModified,
            isDirectory: object.isDirectory
        )
    }

    /// The path as it would be typed: "DCIM/Camera/IMG_0001.jpg".
    public var path: String { (folderPath + [name]).joined(separator: "/") }
}

/// One file to move between the phone and the Mac.
public struct Transfer: Codable, Hashable, Identifiable, Sendable {
    public enum Direction: String, Codable, Sendable {
        /// Phone → Mac.
        case download
        /// Mac → phone.
        case upload
    }

    public let id: UUID
    public let direction: Direction
    /// What the phone has now (a download) or will have (an upload).
    public let phone: PhoneFileReference
    /// Where a download lands, or what an upload sends.
    public let localURL: URL
    public let createdAt: Date

    public init(id: UUID = UUID(), direction: Direction, phone: PhoneFileReference, localURL: URL, createdAt: Date = Date()) {
        self.id = id
        self.direction = direction
        self.phone = phone
        self.localURL = localURL
        // To the millisecond, which is as fine as a saved transfer can be brought back.
        self.createdAt = Date(timeIntervalSince1970: (createdAt.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// Downloads a file the phone listed. `folderPath` is the route taken to reach it.
    public static func download(_ object: PhoneObject, in folderPath: [String], to destination: URL) -> Transfer {
        Transfer(direction: .download, phone: PhoneFileReference(object, in: folderPath), localURL: destination)
    }

    /// Uploads a local file into a folder on the phone, given as a path such as
    /// ["Download", "MacMTP"]. Folders that are missing get created.
    public static func upload(_ source: URL, to folderPath: [String], storageID: UInt32 = PhoneStorage.primary) -> Transfer {
        let reference = PhoneFileReference(
            storageID: storageID,
            folderPath: folderPath,
            name: PhoneName.sanitized(source.lastPathComponent),
            size: nil,
            modified: nil,
            isDirectory: false
        )
        return Transfer(direction: .upload, phone: reference, localURL: source)
    }

    /// The file's name, whichever side it's on.
    public var name: String { phone.name }
}
