import Foundation
@testable import MTPKit

/// A unique temporary directory; the caller removes it when done.
func makeTemporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macmtp-tests-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func fileSize(_ url: URL) -> Int {
    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes?[.size] as? Int) ?? 0
}

/// Polls until `condition` holds, giving up after `timeout` seconds.
func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

/// Polls until the async `condition` holds, giving up after `timeout` seconds.
func eventually(timeout: TimeInterval = 5, _ condition: () async throws -> Bool) async rethrows -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}

/// Gathers the events a session reports, from its own thread.
final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [PhoneEvent] = []

    var events: [PhoneEvent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func collect(from session: PhoneSession) {
        let stream = session.events
        Task.detached {
            for await event in stream {
                self.append(event)
            }
        }
    }

    private func append(_ event: PhoneEvent) {
        lock.lock()
        stored.append(event)
        lock.unlock()
    }
}

/// Thread-safe list of progress reports from a transfer.
final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(transferred: UInt64, total: UInt64)] = []

    var reports: [(transferred: UInt64, total: UInt64)] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    var callback: @Sendable (UInt64, UInt64) -> Void {
        { [weak self] transferred, total in
            guard let self else { return }
            self.lock.lock()
            self.stored.append((transferred, total))
            self.lock.unlock()
        }
    }
}
