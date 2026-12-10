import Foundation

import MTPKit

public extension PhoneSession {
    /// `object` itself if it's a file; otherwise every file inside it, each with its route from
    /// the storage's root.
    ///
    /// `folderPath` is the route to `object` when it's a folder, and to the folder holding it
    /// when it's a file.
    func files(under object: PhoneObject, at folderPath: [String]) async throws -> [(object: PhoneObject, folderPath: [String])] {
        guard object.isDirectory else { return [(object, folderPath)] }
        var found: [(object: PhoneObject, folderPath: [String])] = []
        for child in try await list(storage: object.storageID, parent: object.handle) {
            if child.isDirectory {
                found += try await files(under: child, at: folderPath + [child.name])
            } else {
                found.append((child, folderPath))
            }
        }
        return found
    }
}
