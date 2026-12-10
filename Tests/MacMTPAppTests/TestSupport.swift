import Foundation

/// A unique temporary directory; the caller removes it when done.
func makeTemporaryDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("macmtp-tests-" + UUID().uuidString)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Polls until the async `condition` holds, giving up after `timeout` seconds.
func eventually(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Polls until the async `condition` produces a value, giving up after `timeout` seconds.
func eventually<T>(timeout: TimeInterval = 5, _ condition: () async -> T?) async -> T? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let value = await condition() { return value }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
