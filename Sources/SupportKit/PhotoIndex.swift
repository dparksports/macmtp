import CryptoKit
import Foundation

import MTPKit

/// Remembers which of a phone's photos have already been brought over, so "new" means the same
/// thing tomorrow as it does today.
///
/// A photo is known by its name, size and date as the phone reports them, never by its handle,
/// which changes every time the phone is unplugged.
public struct PhotoIndex: Codable, Sendable, Equatable {
    private var phones: [String: Set<String>] = [:]

    public init() {}

    /// A label for one phone that can't be read back into anything about it or its owner: a
    /// shortened hash of what the phone says it is.
    public static func phoneLabel(vendorID: UInt16, productID: UInt16, model: String, serial: String) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(vendorID):\(productID):\(model):\(serial)".utf8))
        return hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public mutating func markImported(_ fingerprints: some Sequence<String>, from phone: String) {
        phones[phone, default: []].formUnion(fingerprints)
    }

    public func isImported(_ fingerprint: String, from phone: String) -> Bool {
        phones[phone]?.contains(fingerprint) ?? false
    }

    /// Forgets a phone, for when someone no longer wants it known.
    public mutating func forget(_ phone: String) {
        phones[phone] = nil
    }

    public func count(for phone: String) -> Int {
        phones[phone]?.count ?? 0
    }
}

/// Saves the index between launches.
public struct PhotoIndexStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// ~/Library/Application Support/MacMTP/photos.json
    public static func standard() -> PhotoIndexStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return PhotoIndexStore(fileURL: support.appendingPathComponent("MacMTP/photos.json"))
    }

    public func load() -> PhotoIndex {
        guard let data = try? Data(contentsOf: fileURL) else { return PhotoIndex() }
        return (try? JSONDecoder().decode(PhotoIndex.self, from: data)) ?? PhotoIndex()
    }

    public func save(_ index: PhotoIndex) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(index).write(to: fileURL, options: .atomic)
        } catch {
            DiagnosticsLog.shared.error("photos", "Couldn't save the list of imported photos: \(error.localizedDescription)")
        }
    }
}

/// Which of a phone's photos count as new.
public enum NewPhotos {
    public struct Options: Sendable {
        /// Videos take far longer to copy than photos, so some people only want the photos.
        public var includeVideos = true
        /// Where phones keep what their camera and other apps save.
        public var folders: [String] = ["DCIM", "Pictures"]
        public init() {}
    }

    /// A file the phone has, with the route to it from the storage's root.
    public struct Candidate: Sendable, Equatable {
        public let object: PhoneObject
        public let folderPath: [String]
    }

    /// From what a phone holds, the photos and videos not brought over before, oldest first.
    public static func select(
        _ candidates: [Candidate],
        importedBy index: PhotoIndex,
        phone: String,
        includeVideos: Bool = true
    ) -> [Candidate] {
        candidates
            .filter { candidate in
                let object = candidate.object
                let wanted = object.isImage || (includeVideos && object.isVideo)
                return wanted && !index.isImported(object.fingerprint, from: phone)
            }
            .sorted { ($0.object.modified ?? .distantPast) < ($1.object.modified ?? .distantPast) }
    }

    /// Lists the photo folders on the phone, one level deep: "DCIM/Camera", "Pictures".
    /// Folders that are hidden, or that the phone doesn't have, are passed over.
    public static func gather(from session: PhoneSession, options: Options = Options()) async throws -> [Candidate] {
        var candidates: [Candidate] = []
        for name in options.folders {
            let folder: PhoneObject
            do {
                folder = try await session.object(atPath: name)
            } catch MTPError.notFound {
                continue
            }
            guard folder.isDirectory else { continue }
            for child in try await session.list(parent: folder.handle) {
                // Hidden files and folders are the phone's own bookkeeping, such as thumbnails.
                if child.name.hasPrefix(".") { continue }
                if child.isDirectory {
                    for file in try await session.list(parent: child.handle) {
                        let wanted = !file.isDirectory && !file.name.hasPrefix(".") && (file.isImage || file.isVideo)
                        if wanted { candidates.append(Candidate(object: file, folderPath: [name, child.name])) }
                    }
                } else if child.isImage || child.isVideo {
                    candidates.append(Candidate(object: child, folderPath: [name]))
                }
            }
        }
        return candidates
    }
}
