import Foundation
import Testing
@testable import MTPKit

/// Logic on device descriptions, with no hardware involved.
@Suite struct USBDeviceLogicTests {
    private func interface(_ number: UInt8, kind interfaceClass: UInt8, subclass: UInt8, protocol interfaceProtocol: UInt8, owner: String = "") -> USBInterface {
        USBInterface(number: number, interfaceClass: interfaceClass, subclass: subclass, interfaceProtocol: interfaceProtocol, numEndpoints: 2, exclusiveOwner: owner)
    }

    private func device(vendor: UInt16, interfaces: [USBInterface]) -> USBDevice {
        USBDevice(registryID: 1, vendorID: vendor, productID: 0x6860, deviceClass: 0, locationID: 0x0100_0000, speed: 2,
                  product: "Phone", manufacturer: "", serial: "", interfaces: interfaces)
    }

    private let hid = USBInterface(number: 0, interfaceClass: 0x03, subclass: 0, interfaceProtocol: 0, numEndpoints: 2, exclusiveOwner: "AppleUserUSBHostHIDDevice")
    private let adb = USBInterface(number: 1, interfaceClass: 0xFF, subclass: 0x42, interfaceProtocol: 0x01, numEndpoints: 2, exclusiveOwner: "")
    private let mtp = USBInterface(number: 1, interfaceClass: 0x06, subclass: 0x01, interfaceProtocol: 0x01, numEndpoints: 2, exclusiveOwner: "")
    private let massStorage = USBInterface(number: 0, interfaceClass: 0x08, subclass: 0x06, interfaceProtocol: 0x50, numEndpoints: 2, exclusiveOwner: "")

    @Test func recognisesTheFileTransferInterface() {
        #expect(mtp.isMTP)
        #expect(!adb.isMTP && !hid.isMTP)
        #expect(mtp.kind == "MTP")
        #expect(adb.kind == "ADB")
        #expect(hid.kind == "HID")
        // The serial pair phones expose beside MTP.
        #expect(interface(3, kind: 0x02, subclass: 2, protocol: 1).kind == "Serial")
        #expect(interface(4, kind: 0x0A, subclass: 0, protocol: 0).kind == "Serial data")
    }

    @Test func spotsAPhoneThatHasNotSwitchedOnFileTransfer() {
        // Known Android vendor with nothing but charging or ADB on offer.
        #expect(device(vendor: 0x18D1, interfaces: [adb]).isProbablyPhoneWithoutFileTransfer)
        #expect(device(vendor: 0x04E8, interfaces: []).isProbablyPhoneWithoutFileTransfer)
        // An ADB interface is proof of Android even for a vendor that isn't in the table.
        #expect(device(vendor: 0x9999, interfaces: [adb]).isProbablyPhoneWithoutFileTransfer)
    }

    @Test func doesNotMistakeOtherDevicesForPhones() {
        // A security key that shares Google's vendor ID and only offers a keyboard-style interface.
        #expect(!device(vendor: 0x18D1, interfaces: [hid]).isProbablyPhoneWithoutFileTransfer)
        // A phone with file transfer already on isn't "without" it.
        #expect(!device(vendor: 0x18D1, interfaces: [adb, mtp]).isProbablyPhoneWithoutFileTransfer)
        // An unknown vendor with nothing distinctive to show.
        #expect(!device(vendor: 0x1234, interfaces: []).isProbablyPhoneWithoutFileTransfer)
        // A USB stick from a phone maker.
        #expect(!device(vendor: 0x04E8, interfaces: [massStorage]).isProbablyPhoneWithoutFileTransfer)
    }

    @Test func namesTheDriverHoldingTheFileTransferInterface() {
        let held = device(vendor: 0x04E8, interfaces: [interface(1, kind: 0x06, subclass: 0x01, protocol: 0x01, owner: "AppleUSBPTPCamera")])
        #expect(held.mtpInterfaceOwner == "AppleUSBPTPCamera")
        #expect(device(vendor: 0x04E8, interfaces: [mtp]).mtpInterfaceOwner == nil)
        #expect(held.isUsablePhone)
    }

    @Test func describesADeviceOnOneLine() {
        let summary = device(vendor: 0x04E8, interfaces: [hid, mtp]).summary
        #expect(summary.contains("Samsung Phone"))
        #expect(summary.contains("04E8:6860"))
        #expect(summary.contains("0:HID, 1:MTP"))
        #expect(device(vendor: 0x1234, interfaces: []).summary.contains("interfaces: none"))
    }
}

/// Reads the real I/O Registry. Nothing here opens a device.
@Suite struct USBEnumerationTests {
    @Test func listsAttachedDevicesWithoutOpeningThem() throws {
        let devices = try USBDevice.list()
        for device in devices {
            // To stderr, where the test runner doesn't swallow it, so a CI log shows the bus.
            // Which apps hold a device is left out: a log that gets attached to a release
            // shouldn't name what was running on the machine that built it.
            fputs("    \(device.summary)\n", stderr)
            #expect(device.registryID != 0)
            // Whatever holds a device is recorded in the kernel's own spelling.
            let spelledByKernel = device.holders.allSatisfy { $0.hasPrefix("pid ") && $0.contains(", ") }
            #expect(spelledByKernel)
            // A device only counts as usable when it really has a file-transfer interface.
            if device.isUsablePhone { #expect(device.mtpInterface?.isMTP == true) }
        }
        // A phone and a security key share this vendor ID; only one looks like a phone with
        // file transfer switched off.
        for device in devices where device.isProbablyPhoneWithoutFileTransfer {
            #expect(device.interfaces.contains { $0.isADB } || device.interfaces.isEmpty
                || !device.interfaces.contains { $0.isHID })
        }
    }

    @Test func refusesToOpenADeviceWithoutAFileTransferInterface() throws {
        // This throws before any USB open call, so no attached device is touched.
        for device in try USBDevice.list() where device.mtpInterface == nil {
            #expect(throws: MTPError.self) { try IOKitUSBTransport(device: device) }
        }
    }

    @Test func theMonitorReportsTheCurrentDevices() async throws {
        let monitor = USBMonitor()
        let reported = ReportedDevices()
        monitor.onChange = { devices in reported.record(devices) }
        monitor.start()
        let reportedInTime = await waitUntil(timeout: 10) { reported.devices != nil }
        #expect(reportedInTime)
        monitor.stop()
        let attached = try USBDevice.list()
        #expect(reported.devices?.count == attached.count)
    }
}

private final class ReportedDevices: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [USBDevice]?

    var devices: [USBDevice]? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ devices: [USBDevice]) {
        lock.lock()
        stored = devices
        lock.unlock()
    }
}
