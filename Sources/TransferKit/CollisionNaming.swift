import Foundation

/// "Photo.jpg" becomes "Photo 2.jpg", "Photo 3.jpg" and so on, the way Finder names a duplicate.
public func numberedName(_ name: String, isTaken: (String) -> Bool) -> String {
    let stem = (name as NSString).deletingPathExtension
    let suffix = (name as NSString).pathExtension
    var number = 2
    while number <= 9_999 {
        let candidate = suffix.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(suffix)"
        if !isTaken(candidate) { return candidate }
        number += 1
    }
    return numberedName("\(stem) \(UUID().uuidString)", isTaken: isTaken)
}

public extension URL {
    /// This URL with a number added to its name, as Finder does for a duplicate.
    func numberedDuplicate(isTaken: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let directory = deletingLastPathComponent()
        let taken: (String) -> Bool = { candidate in isTaken(directory.appendingPathComponent(candidate)) }
        return directory.appendingPathComponent(numberedName(lastPathComponent, isTaken: taken))
    }
}
