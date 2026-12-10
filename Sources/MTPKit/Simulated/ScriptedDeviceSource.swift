import Foundation

/// Something that reports the attached USB devices whenever that set changes.
///
/// `USBMonitor` is the real one. The demo and the tests use `ScriptedDeviceSource`, which is
/// updated by hand.
public protocol DeviceWatching: AnyObject, Sendable {
    /// Called on a background thread whenever the set of devices changes.
    var onChange: (@Sendable ([USBDevice]) -> Void)? { get set }
    /// The devices seen at the last change.
    var devices: [USBDevice] { get }
    func start()
    func stop()
    /// Asks for the current set to be reported again.
    func refresh()
}

extension USBMonitor: DeviceWatching {}

/// A `DeviceWatching` the caller updates by hand: the plug and unplug script for the demo and
/// for tests.
public final class ScriptedDeviceSource: DeviceWatching, @unchecked Sendable {
    public enum Delivery {
        /// Reports on the thread that made the change, which keeps tests deterministic.
        case immediate
        /// Reports on a background queue, as `USBMonitor` does.
        case background
    }

    private let lock = NSLock()
    private var stored: [USBDevice]
    private var handler: (@Sendable ([USBDevice]) -> Void)?
    private var running = false
    private let delivery: Delivery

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
        return stored
    }

    public init(devices: [USBDevice] = [], delivery: Delivery = .background) {
        stored = devices
        self.delivery = delivery
    }

    public func start() {
        lock.lock()
        running = true
        let devices = stored
        lock.unlock()
        deliver(devices)
    }

    public func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    public func refresh() {
        deliver(devices)
    }

    /// Plugs in exactly these devices and nothing else.
    public func setDevices(_ devices: [USBDevice]) {
        lock.lock()
        stored = devices
        let running = running
        lock.unlock()
        if running { deliver(devices) }
    }

    private func deliver(_ devices: [USBDevice]) {
        lock.lock()
        let notify = handler
        lock.unlock()
        switch delivery {
        case .immediate:
            notify?(devices)
        case .background:
            DispatchQueue.global(qos: .utility).async { notify?(devices) }
        }
    }
}

public extension USBDevice {
    /// Registry entries for devices that behave like real ones, for tests and the demo. Nothing
    /// here is ever opened.
    static func pretendPhone(
        registryID: UInt64 = 1,
        serial: String = "PRETENDPX9",
        fileTransferOn: Bool = true,
        interfaceHeldBy owner: String = "",
        openIn holders: [String] = []
    ) -> USBDevice {
        // With file transfer on, Android exposes Still Image (MTP) plus ADB when debugging is
        // enabled. With it off, the phone offers no interface at all beyond ADB.
        var interfaces = [USBInterface(number: 1, interfaceClass: 0xFF, subclass: 0x42, interfaceProtocol: 0x01, numEndpoints: 2, exclusiveOwner: "")]
        if fileTransferOn {
            interfaces.insert(USBInterface(number: 0, interfaceClass: 0x06, subclass: 0x01, interfaceProtocol: 0x01, numEndpoints: 3, exclusiveOwner: owner), at: 0)
        }
        return USBDevice(
            registryID: registryID,
            vendorID: 0x18D1,
            productID: 0x4EE1,
            deviceClass: 0,
            locationID: 0x1410_0000,
            speed: 3,
            product: "Pixel 9 (pretend)",
            manufacturer: "Google",
            serial: serial,
            interfaces: interfaces,
            holders: holders
        )
    }

    /// A security key: the same vendor ID as a Pixel, but nothing a phone would have.
    static func pretendKey(registryID: UInt64 = 2) -> USBDevice {
        USBDevice(
            registryID: registryID,
            vendorID: 0x18D1,
            productID: 0x4034,
            deviceClass: 0,
            locationID: 0x1420_0000,
            speed: 1,
            product: "Titan Security Key v2",
            manufacturer: "Yubico",
            serial: "",
            interfaces: [USBInterface(number: 0, interfaceClass: 0x03, subclass: 0, interfaceProtocol: 0, numEndpoints: 2, exclusiveOwner: "")]
        )
    }

    /// A dedicated camera, which speaks the same protocol as a phone.
    static func pretendCamera(registryID: UInt64 = 3) -> USBDevice {
        USBDevice(
            registryID: registryID,
            vendorID: 0x04A9,
            productID: 0x321B,
            deviceClass: 0,
            locationID: 0x1430_0000,
            speed: 2,
            product: "Canon EOS (pretend)",
            manufacturer: "Canon",
            serial: "PRETENDEOS",
            interfaces: [USBInterface(number: 0, interfaceClass: 0x06, subclass: 0x01, interfaceProtocol: 0x01, numEndpoints: 3, exclusiveOwner: "")]
        )
    }
}
