import AppKit
import Foundation

import MTPKit

/// A process that has a device open, which is how macOS records "another app is using it".
public struct DeviceHolder: Sendable, Equatable, Hashable, Identifiable {
    public let pid: Int32
    /// The process name the kernel recorded, such as "ptpcamera".
    public let processName: String

    public var id: Int32 { pid }

    public init(pid: Int32, processName: String) {
        self.pid = pid
        self.processName = processName
    }

    /// From the kernel's own spelling: "pid 431, ptpcamera".
    public init?(creator: String) {
        let parts = creator.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, parts[0].hasPrefix("pid ") else { return nil }
        let number = parts[0].dropFirst(4).trimmingCharacters(in: .whitespaces)
        guard let pid = Int32(number), !parts[1].isEmpty else { return nil }
        self.init(pid: pid, processName: parts[1])
    }

    /// Process names a person wouldn't recognise, with what they would call the app. These come
    /// first, because the app's own name for itself can be just as unhelpful.
    static let familiarNames = [
        "ptpcamera": "Image Capture",
        "PTPCamera": "Image Capture",
    ]

    /// What to call it in a sentence: a familiar name if it has one, else the app's name if it's
    /// an app that's running, else the process name.
    public var displayName: String {
        if let familiar = Self.familiarNames[processName] { return familiar }
        if let application = NSRunningApplication(processIdentifier: pid),
           let name = application.localizedName, !name.isEmpty {
            return name
        }
        return processName
    }

    public var isRunning: Bool {
        NSRunningApplication(processIdentifier: pid) != nil
    }
}

public extension USBDevice {
    /// The processes with this device open, in the kernel's spelling.
    var deviceHolders: [DeviceHolder] {
        holders.compactMap(DeviceHolder.init(creator:))
    }

    /// The same, leaving out this app. A device it has open itself isn't being kept from it.
    var otherHolders: [DeviceHolder] {
        let own = ProcessInfo.processInfo.processIdentifier
        return deviceHolders.filter { $0.pid != own }
    }
}
