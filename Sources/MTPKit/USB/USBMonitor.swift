import Foundation

import CUSBTransport

/// Reports the set of attached USB devices every time one is plugged in or unplugged.
///
/// Reading the registry is cheap and never opens a device, so this is safe to run constantly.
public final class USBMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var thread: Thread?
    private var generation = 0
    private var running = false
    private var cachedDevices: [USBDevice] = []
    private var handler: (@Sendable ([USBDevice]) -> Void)?

    /// Called on a background thread whenever the set of devices changes.
    public var onChange: (@Sendable ([USBDevice]) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return handler
        }
        set {
            lock.lock()
            handler = newValue
            lock.unlock()
        }
    }

    public var devices: [USBDevice] {
        lock.lock()
        defer { lock.unlock() }
        return cachedDevices
    }

    public init() {}

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func start() {
        lock.lock()
        guard thread == nil else {
            lock.unlock()
            return
        }
        running = true
        generation += 1
        let myGeneration = generation
        let thread = Thread { [weak self] in
            self?.loop(generation: myGeneration)
        }
        thread.name = "macmtp.usb-monitor"
        self.thread = thread
        lock.unlock()
        thread.start()
    }

    public func stop() {
        lock.lock()
        running = false
        thread = nil
        lock.unlock()
        cusbx_wake()
    }

    public func refresh() {
        publish()
    }

    private func shouldKeepRunning(generation myGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && generation == myGeneration
    }

    private func loop(generation myGeneration: Int) {
        guard cusbx_start_watching() == CUSBX_OK else { return }
        defer {
            // A newer monitor may already be using the notification port; only the latest one
            // tears it down.
            if currentGeneration() == myGeneration { cusbx_stop_watching() }
        }
        publish()

        while shouldKeepRunning(generation: myGeneration) {
            let result = cusbx_wait_for_change(5_000)
            guard result >= 0, shouldKeepRunning(generation: myGeneration) else { break }
            guard result == 1 else { continue }
            // One plug or unplug fires several notifications as interfaces settle. Wait for them
            // to stop before reading the registry, so a freshly plugged phone is seen complete.
            var settled = 0
            while cusbx_wait_for_change(400) == 1, settled < 5 { settled += 1 }
            guard shouldKeepRunning(generation: myGeneration) else { break }
            publish()
        }
    }

    private func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    private func publish() {
        guard let devices = try? USBDevice.list() else { return }
        lock.lock()
        cachedDevices = devices
        let notify = handler
        lock.unlock()
        notify?(devices)
    }
}
