import Foundation

import MTPKit
import TransferKit

/// Something standing between a person and the files on their phone, phrased for them.
public enum ConnectionIssue: Sendable, Equatable, Identifiable {
    /// Nothing that looks like a phone is attached.
    case noPhoneFound
    /// The phone is attached but set to charge only, so it offers no files.
    case fileTransferOff(USBDevice)
    /// Another app has the phone open, and only one app can at a time.
    case heldByAnotherApp(device: USBDevice, holder: DeviceHolder?)
    /// The phone is attached but didn't answer, or turned the Mac away.
    case phoneNotResponding(USBDevice, detail: String)
    /// The phone has no room left, so nothing more can be put on it.
    case phoneIsFull
    /// The phone answers, but lists no storage. Phones do this while locked, or until they've
    /// been allowed to share their files.
    case phoneSharesNoStorage(USBDevice)
    /// A folder Android 11 and later keeps from computers, such as "Android/data".
    case folderKeptByAndroid(String)
    /// The app is set up to show the phone in Finder, but its extension is switched off.
    case finderVolumeNotEnabled

    public var id: String {
        switch self {
        case .noPhoneFound: return "no-phone"
        case .fileTransferOff(let device): return "charging-only-\(device.registryID)"
        case .heldByAnotherApp(let device, let holder): return "held-\(device.registryID)-\(holder?.pid ?? 0)"
        case .phoneNotResponding(let device, _): return "not-answering-\(device.registryID)"
        case .phoneIsFull: return "phone-full"
        case .phoneSharesNoStorage(let device): return "no-storage-\(device.registryID)"
        case .folderKeptByAndroid(let path): return "kept-by-android-\(path)"
        case .finderVolumeNotEnabled: return "finder-volume"
        }
    }

    public var title: String {
        switch self {
        case .noPhoneFound:
            return "No phone found"
        case .fileTransferOff(let device):
            return "\(device.name) is only charging"
        case .heldByAnotherApp(_, let holder):
            if let holder { return "\(holder.displayName) is using the phone" }
            return "Another app is using the phone"
        case .phoneNotResponding(let device, _):
            return "\(device.name) isn't answering"
        case .phoneIsFull:
            return "The phone is out of space"
        case .phoneSharesNoStorage(let device):
            return "\(device.name) isn't sharing its files"
        case .folderKeptByAndroid(let path):
            return "Android keeps \(path) to itself"
        case .finderVolumeNotEnabled:
            return "The phone isn't shown in Finder"
        }
    }

    public var explanation: String {
        switch self {
        case .noPhoneFound:
            return "The Mac can't see a phone on any of its USB ports."
        case .fileTransferOff:
            return "The phone is plugged in, but it's set to charge only, so it isn't offering its files."
        case .heldByAnotherApp(_, let holder):
            let who = holder.map { "\($0.displayName) has it open" } ?? "something else has it open"
            return "Only one app can talk to a phone at a time, and right now \(who)."
        case .phoneNotResponding(_, let detail):
            return "The phone is plugged in but didn't respond when the Mac spoke to it. (\(detail))"
        case .phoneIsFull:
            return "There's no room left on the phone, so nothing more can be copied onto it. Copying from the phone still works."
        case .phoneSharesNoStorage:
            return "The phone answers, but says it has nothing to share. Phones do this while they're locked, or until they've been allowed to give access to their files."
        case .folderKeptByAndroid:
            return "Since Android 11, phones don't let a computer look inside this folder, whichever app is asking."
        case .finderVolumeNotEnabled:
            return "MacMTP can show the phone as a drive in Finder, but macOS keeps that switched off until you turn it on."
        }
    }

    /// What to try, in the order most likely to work.
    public var steps: [String] {
        switch self {
        case .noPhoneFound:
            return [
                "Unlock the phone and wake its screen.",
                "Unplug the cable and plug it back in, into a different port on the Mac if there is one.",
                "Try another cable. Some cables can only charge.",
                "If the phone shows a USB message, tap it and choose File transfer.",
            ]
        case .fileTransferOff:
            return [
                "Unlock the phone.",
                "Swipe down from the top of its screen and tap the notification about USB or charging.",
                "Choose File transfer or Android Auto. On Samsung phones it's called Transferring files.",
                "The phone appears here by itself a moment later.",
            ]
        case .heldByAnotherApp(_, let holder):
            var steps: [String] = []
            if let holder {
                steps.append("Quit \(holder.displayName).")
                if holder.processName == "ptpcamera" {
                    steps.append("It runs in the background for Image Capture, so quitting the window may not be enough. Open Activity Monitor, find ptpcamera and force quit it.")
                }
            } else {
                steps.append("Quit any other app that copies photos or files from the phone, such as Image Capture, Android File Transfer or OpenMTP.")
            }
            steps.append("Nothing else is needed. MacMTP keeps trying and connects by itself as soon as the phone is free.")
            return steps
        case .phoneNotResponding:
            return [
                "Unlock the phone, and tap Allow if it asks whether to trust this computer.",
                "Unplug the phone, wait a few seconds and plug it back in.",
                "Try another cable and another port on the Mac.",
                "Restart the phone if it keeps happening.",
            ]
        case .phoneIsFull:
            return [
                "Delete some files on the phone, or copy some to the Mac and then delete them.",
                "Uploads that were waiting carry on by themselves once there's room.",
            ]
        case .phoneSharesNoStorage:
            return [
                "Unlock the phone and leave its screen on.",
                "If the phone asks whether to allow access to its data, tap Allow.",
                "Pull down the notification about the USB connection, make sure File transfer is selected, and wait a moment.",
            ]
        case .folderKeptByAndroid:
            return [
                "Files in there can only be reached from an app on the phone itself.",
                "To copy files on and off the phone freely, use Download, Documents or DCIM.",
            ]
        case .finderVolumeNotEnabled:
            return [
                "Open System Settings, then General, then Login Items & Extensions.",
                "Find MacMTP among the extensions and switch it on.",
                "Unplug and replug the phone if it doesn't appear in Finder's sidebar.",
            ]
        }
    }

    /// A System Settings pane this can open for the person, where there is one.
    public var settingsAddress: URL? {
        switch self {
        case .finderVolumeNotEnabled:
            return URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
        default:
            return nil
        }
    }

    /// The part of `path` that Android keeps from computers, if it starts with one.
    public static func folderKeptByAndroid(in path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0].caseInsensitiveCompare("Android") == .orderedSame else { return nil }
        let kept = ["data", "obb"].contains { $0.caseInsensitiveCompare(parts[1]) == .orderedSame }
        return kept ? "Android/\(parts[1])" : nil
    }
}

/// What the support screen shows, worked out from the state of the bus and the connection.
public struct ConnectionDiagnosis: Sendable, Equatable {
    public var issues: [ConnectionIssue]
    /// A phone is connected and can be used right now.
    public var isReady: Bool
    /// One line for the top of the window.
    public var headline: String

    public init(issues: [ConnectionIssue], isReady: Bool, headline: String) {
        self.issues = issues
        self.isReady = isReady
        self.headline = headline
    }
}

public enum ConnectionAdvisor {
    /// Works out what to tell a person. Pure: it reads nothing and waits for nothing.
    ///
    /// - Parameters:
    ///   - devices: what's on the USB bus now.
    ///   - link: how the attempt to connect to a phone stands.
    ///   - phoneIsFull: whether a transfer has been refused for lack of space.
    ///   - lookingIn: the folder the person is trying to open, if any.
    public static func diagnose(
        devices: [USBDevice],
        link: PhoneConnector.Link?,
        phoneIsFull: Bool = false,
        lookingIn path: String? = nil
    ) -> ConnectionDiagnosis {
        var issues: [ConnectionIssue] = []
        if let path, let kept = ConnectionIssue.folderKeptByAndroid(in: path) {
            issues.append(.folderKeptByAndroid(kept))
        }

        let isReady: Bool
        let headline: String
        switch link {
        case .connected(_, let device):
            isReady = true
            headline = "Connected to \(device.name)."
            if phoneIsFull { issues.append(.phoneIsFull) }
        case .connecting(let device):
            isReady = false
            headline = "Connecting to \(device.name)…"
        case .unavailable(let device, let reason):
            isReady = false
            headline = "\(device.name) is plugged in, but can't be used yet."
            switch reason {
            case .heldByAnotherApp:
                issues.append(.heldByAnotherApp(device: device, holder: device.otherHolders.first))
            case .notResponding(let detail):
                issues.append(.phoneNotResponding(device, detail: detail))
            }
        case .disconnected, nil:
            isReady = false
            let ready = devices.filter(\.isUsablePhone)
            let chargingOnly = devices.filter(\.isProbablyPhoneWithoutFileTransfer)
            if let phone = ready.first {
                headline = "Found \(phone.name). Waiting to connect."
            } else if let phone = chargingOnly.first {
                issues.append(.fileTransferOff(phone))
                headline = "\(phone.name) is plugged in, but it's only charging."
            } else {
                issues.append(.noPhoneFound)
                headline = "No phone found."
            }
        }
        return ConnectionDiagnosis(issues: issues, isReady: isReady, headline: headline)
    }
}
