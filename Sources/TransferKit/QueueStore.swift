import Foundation

import MTPKit

/// Keeps the unfinished transfers between launches, as JSON in Application Support.
public struct QueueStore: Sendable {
    private struct Envelope: Codable {
        var version: Int
        var transfers: [Transfer]
    }

    public let fileURL: URL
    private let log: DiagnosticsLog

    /// Dates go as whole milliseconds since 1970. An integer comes back exactly as it went;
    /// a fraction written as decimal text isn't guaranteed to.
    private static let encodingDates: JSONEncoder.DateEncodingStrategy = .custom { date, encoder in
        var container = encoder.singleValueContainer()
        try container.encode(Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }
    private static let decodingDates: JSONDecoder.DateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        return Date(timeIntervalSince1970: TimeInterval(try container.decode(Int64.self)) / 1000)
    }

    public init(fileURL: URL, log: DiagnosticsLog = .shared) {
        self.fileURL = fileURL
        self.log = log
    }

    /// The store at ~/Library/Application Support/MacMTP/queue.json.
    public static func standard(log: DiagnosticsLog = .shared) -> QueueStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return QueueStore(fileURL: support.appendingPathComponent("MacMTP/queue.json"), log: log)
    }

    public func load() -> [Transfer] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = Self.decodingDates
        do {
            return try decoder.decode(Envelope.self, from: data).transfers
        } catch {
            // Keep the unreadable file rather than writing over it, in case it explains something.
            let aside = fileURL.appendingPathExtension("unreadable")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            log.error("transfer", "The saved transfer list couldn't be read (\(error.localizedDescription)); moved it aside")
            return []
        }
    }

    public func save(_ transfers: [Transfer]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = Self.encodingDates
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(Envelope(version: 1, transfers: transfers))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            log.error("transfer", "Couldn't save the transfer list: \(error.localizedDescription)")
        }
    }
}
