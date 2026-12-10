import Foundation
import Photos

/// Adds files that were downloaded to the Photos library, keeping the date they were taken.
///
/// This needs macOS's permission to add to the photo library, which it asks for the first time.
/// Nothing on the machine this was written on could answer that prompt, so it has been
/// compiled but never run.
public enum PhotoLibraryImporter {
    public enum ImportError: Error, LocalizedError, Equatable {
        case notAllowed
        case noFiles

        public var errorDescription: String? {
            switch self {
            case .notAllowed: return "MacMTP hasn't been allowed to add to your photo library."
            case .noFiles: return "There were no files to add."
            }
        }
    }

    public struct File: Sendable, Equatable {
        public let url: URL
        /// When it was taken, if known. The library shows this as the photo's date.
        public let taken: Date?
        public var isVideo: Bool

        public init(url: URL, taken: Date?, isVideo: Bool) {
            self.url = url
            self.taken = taken
            self.isVideo = isVideo
        }
    }

    /// Whether files can be added without a permission prompt appearing.
    public static var isAllowed: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited
    }

    /// Asks for permission, if it hasn't been given or refused before. Returns whether it's given.
    public static func requestPermission() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        return status == .authorized || status == .limited
    }

    /// Adds every file in one go, so the library shows one import rather than many. Returns how
    /// many were added; the files themselves stay where they are.
    @discardableResult
    public static func add(_ files: [File]) async throws -> Int {
        guard isAllowed else { throw ImportError.notAllowed }
        guard !files.isEmpty else { throw ImportError.noFiles }
        try await PHPhotoLibrary.shared().performChanges {
            for file in files {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: file.isVideo ? .video : .photo, fileURL: file.url, options: nil)
                request.creationDate = file.taken
            }
        }
        return files.count
    }
}
