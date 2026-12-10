import Foundation

/// A small in-memory event log shared by the engine, the UI and the diagnostics export.
///
/// It keeps the last `capacity` entries in order and is safe to use from any thread.
public final class DiagnosticsLog: @unchecked Sendable {
    public struct Entry: Sendable, Codable, Equatable {
        public let time: Date
        public let category: String
        public let level: String
        public let message: String

        public func line() -> String {
            let stamp = Self.formatter.string(from: time)
            return "\(stamp) [\(level)] \(category): \(message)"
        }

        private static let formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "HH:mm:ss.SSS"
            return formatter
        }()
    }

    public static let shared = DiagnosticsLog()

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity: Int
    private let echoToStderr: Bool

    public init(capacity: Int = 5000, echoToStderr: Bool = true) {
        self.capacity = capacity
        self.echoToStderr = echoToStderr
    }

    public func debug(_ category: String, _ message: @autoclosure () -> String) {
        record(category, "debug", message())
    }

    public func info(_ category: String, _ message: @autoclosure () -> String) {
        record(category, "info", message())
    }

    public func warning(_ category: String, _ message: @autoclosure () -> String) {
        record(category, "warning", message())
    }

    public func error(_ category: String, _ message: @autoclosure () -> String) {
        record(category, "error", message())
    }

    public func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    private func record(_ category: String, _ level: String, _ message: String) {
        let entry = Entry(time: Date(), category: category, level: level, message: message)
        lock.lock()
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        lock.unlock()
        if echoToStderr {
            fputs(entry.line() + "\n", stderr)
        }
    }
}
