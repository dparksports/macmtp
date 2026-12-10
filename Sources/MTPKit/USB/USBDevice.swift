import Foundation

import CUSBTransport

/// One interface of a USB device, as the I/O Registry describes it.
public struct USBInterface: Sendable, Identifiable, Hashable {
    public let number: UInt8
    public let interfaceClass: UInt8
    public let subclass: UInt8
    public let interfaceProtocol: UInt8
    public let numEndpoints: UInt8
    /// Kernel driver holding the interface exclusively, or empty.
    public let exclusiveOwner: String

    public var id: Int { Int(number) }

    /// Still Image / PIMA 15740 / PTP, which is how Android phones expose MTP.
    public var isMTP: Bool {
        interfaceClass == 0x06 && subclass == 0x01 && interfaceProtocol == 0x01
    }

    /// Android Debug Bridge. Its presence is a strong sign the device is an Android device.
    public var isADB: Bool {
        interfaceClass == 0xFF && subclass == 0x42 && interfaceProtocol == 0x01
    }

    public var isHID: Bool { interfaceClass == 0x03 }
    public var isMassStorage: Bool { interfaceClass == 0x08 }

    /// Short classification for logs and the diagnostics screen.
    public var kind: String {
        if isMTP { return "MTP" }
        if isADB { return "ADB" }
        if isHID { return "HID" }
        if isMassStorage { return "Mass storage" }
        if interfaceClass == 0xE0 { return "Audio" }
        // The pair phones expose beside MTP for a serial connection.
        if interfaceClass == 0x02 { return "Serial" }
        if interfaceClass == 0x0A { return "Serial data" }
        if interfaceClass == 0x10 { return "Audio data" }
        return String(format: "class 0x%02X", interfaceClass)
    }
}

/// A USB device as it appears in the I/O Registry. Nothing here opens the device.
public struct USBDevice: Sendable, Identifiable, Hashable {
    public let registryID: UInt64
    public let vendorID: UInt16
    public let productID: UInt16
    public let deviceClass: UInt16
    public let locationID: UInt32
    public let speed: UInt8
    public let product: String
    public let manufacturer: String
    public let serial: String
    public let interfaces: [USBInterface]
    /// Processes with the device open, as the kernel records them: "pid 431, ptpcamera".
    public let holders: [String]

    public var id: UInt64 { registryID }

    public init(
        registryID: UInt64,
        vendorID: UInt16,
        productID: UInt16,
        deviceClass: UInt16,
        locationID: UInt32,
        speed: UInt8,
        product: String,
        manufacturer: String,
        serial: String,
        interfaces: [USBInterface],
        holders: [String] = []
    ) {
        self.registryID = registryID
        self.vendorID = vendorID
        self.productID = productID
        self.deviceClass = deviceClass
        self.locationID = locationID
        self.speed = speed
        self.product = product
        self.manufacturer = manufacturer
        self.serial = serial
        self.interfaces = interfaces
        self.holders = holders
    }

    public var name: String {
        product.isEmpty ? String(format: "USB device %04X:%04X", vendorID, productID) : product
    }

    /// USB vendor IDs registered to Android phone makers.
    public static let androidVendorNames: [UInt16: String] = [
        0x18D1: "Google", 0x04E8: "Samsung", 0x1004: "LG", 0x22B8: "Motorola", 0x2717: "Xiaomi",
        0x2A70: "OnePlus", 0x12D1: "Huawei", 0x22D9: "OPPO", 0x2D95: "vivo", 0x0FCE: "Sony",
        0x0BB4: "HTC", 0x0B05: "ASUS", 0x19D2: "ZTE", 0x17EF: "Lenovo", 0x0421: "Nokia",
    ]

    /// The interface to talk MTP over, when the phone has file transfer switched on.
    public var mtpInterface: USBInterface? {
        interfaces.first { $0.isMTP }
    }

    /// Kernel driver holding the file-transfer interface, such as the one Image Capture uses.
    public var mtpInterfaceOwner: String? {
        guard let owner = mtpInterface?.exclusiveOwner, !owner.isEmpty else { return nil }
        return owner
    }

    /// File transfer is switched off, but this still looks like an Android phone: a known vendor
    /// (or an ADB interface) and nothing a phone wouldn't have. Keys and dongles share vendor IDs
    /// with phones, so a device that only offers a keyboard-style interface doesn't count.
    public var isProbablyPhoneWithoutFileTransfer: Bool {
        guard mtpInterface == nil else { return false }
        let looksLikeAndroid = Self.androidVendorNames[vendorID] != nil || interfaces.contains { $0.isADB }
        return looksLikeAndroid && !interfaces.contains { $0.isHID || $0.isMassStorage }
    }

    public var isUsablePhone: Bool { mtpInterface != nil }

    public static func list() throws -> [USBDevice] {
        var raw = [cusbx_device](repeating: cusbx_device(), count: 64)
        let count = cusbx_list_devices(&raw, Int32(raw.count))
        guard count >= 0 else { throw MTPTransportError.from(Int32(count)) }
        return raw.prefix(Int(count)).map(USBDevice.init)
    }

    /// One line for logs and the diagnostics export.
    public var summary: String {
        let vendor = Self.androidVendorNames[vendorID].map { "\($0) " } ?? ""
        let described = interfaces.map { "\($0.number):\($0.kind)" }.joined(separator: ", ")
        return "\(vendor)\(name) [\(String(format: "%04X:%04X", vendorID, productID))] interfaces: \(described.isEmpty ? "none" : described)"
    }

    fileprivate init(_ raw: cusbx_device) {
        registryID = raw.registry_id
        vendorID = raw.vendor_id
        productID = raw.product_id
        deviceClass = raw.device_class
        locationID = raw.location_id
        speed = raw.speed
        product = Self.text(raw.product)
        manufacturer = Self.text(raw.manufacturer)
        serial = Self.text(raw.serial)
        var interfaces: [USBInterface] = []
        // A C array imports as a tuple, so it takes a pointer to walk it by index.
        withUnsafePointer(to: raw.interfaces) { table in
            for index in 0..<Int(raw.interface_count) where index < Int(CUSBX_MAX_INTERFACES) {
                let entry = table.withMemoryRebound(to: cusbx_interface.self, capacity: Int(CUSBX_MAX_INTERFACES)) { $0[index] }
                interfaces.append(USBInterface(
                    number: entry.number,
                    interfaceClass: entry.interface_class,
                    subclass: entry.subclass,
                    interfaceProtocol: entry.protocol,
                    numEndpoints: entry.num_endpoints,
                    exclusiveOwner: Self.text(entry.exclusive_owner)
                ))
            }
        }
        self.interfaces = interfaces
        var holders: [String] = []
        for index in 0..<Int(raw.holder_count) where index < Int(CUSBX_MAX_HOLDERS) {
            let creator = withUnsafePointer(to: raw.holders) { table in
                table.withMemoryRebound(to: (CChar).self, capacity: Int(CUSBX_MAX_HOLDERS) * 128) {
                    String(cString: $0 + index * 128)
                }
            }
            if !creator.isEmpty { holders.append(creator) }
        }
        self.holders = holders
    }

    private static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
            return String(cString: base)
        }
    }
}
