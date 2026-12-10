import Foundation

import MTPKit
import TransferKit

/// Puts what the app knows about a problem into one text a person can read before sending it.
public enum DiagnosticsExport {
    public struct Input: Sendable {
        public var appVersion: String
        public var devices: [USBDevice]
        public var link: PhoneConnector.Link?
        public var queue: [QueueEntry]
        public var log: [DiagnosticsLog.Entry]

        public init(
            appVersion: String,
            devices: [USBDevice],
            link: PhoneConnector.Link?,
            queue: [QueueEntry] = [],
            log: [DiagnosticsLog.Entry]
        ) {
            self.appVersion = appVersion
            self.devices = devices
            self.link = link
            self.queue = queue
            self.log = log
        }
    }

    public static func text(_ input: Input) -> String {
        text(input, volumeNames: mountedVolumeNames())
    }

    /// The names of the disks mounted now, which are often something personal like "Sam's Backup".
    public static func mountedVolumeNames() -> [String] {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        return volumes.compactMap { url in
            // /Volumes/<name>
            url.pathComponents.count == 3 && url.pathComponents[1] == "Volumes" ? url.lastPathComponent : nil
        }
    }

    public static func text(_ input: Input, volumeNames: [String]) -> String {
        var lines: [String] = []
        let generated = ISO8601DateFormatter()
        lines.append("MacMTP diagnostics")
        lines.append("Generated \(generated.string(from: Date()))")
        lines.append("MacMTP \(input.appVersion) on \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("")
        lines.append("Account names, disk names and serial numbers are removed from this report. File names are not.")
        lines.append("")
        lines.append("USB devices: \(input.devices.count)")
        for device in input.devices {
            let holders = device.otherHolders.map(\.processName)
            let open = holders.isEmpty ? "" : ", open in \(holders.joined(separator: ", "))"
            lines.append("  \(device.summary)\(open)")
        }
        lines.append("")
        lines.append("Connection: \(describe(input.link))")
        lines.append("")
        lines.append("Transfers: \(input.queue.count)")
        for entry in input.queue {
            lines.append("  \(entry.transfer.direction) \(entry.transfer.phone.path) -> \(entry.transfer.localURL.path): \(describe(entry.state))")
        }
        lines.append("")
        lines.append("Log")
        lines.append("")
        lines.append(contentsOf: input.log.map { $0.line() })
        let text = lines.joined(separator: "\n") + "\n"
        return redacting(text, serials: input.devices.map(\.serial), volumeNames: volumeNames)
    }

    public static func describe(_ link: PhoneConnector.Link?) -> String {
        switch link {
        case nil: return "not watching for a phone"
        case .disconnected: return "no phone connected"
        case .connecting(let device): return "connecting to \(device.summary)"
        case .connected(_, let device): return "connected to \(device.summary)"
        case .unavailable(let device, let reason):
            switch reason {
            case .heldByAnotherApp(let owner): return "waiting for \(device.summary), held by \(owner ?? "another app")"
            case .notResponding(let detail): return "waiting for \(device.summary): \(detail)"
            }
        }
    }

    public static func describe(_ state: TransferState) -> String {
        switch state {
        case .waiting: return "waiting"
        case .running(let progress, let bytes, let total): return "\(Int(progress * 100))%, \(bytes) of \(total.map(String.init) ?? "?") bytes"
        case .paused(let reason): return "paused: \(reason.message)"
        case .finished(.copied(let bytes, let url)): return "finished, \(bytes) bytes to \(url.path)"
        case .finished(.replaced(let bytes, let url)): return "finished, \(bytes) bytes, replacing \(url.path)"
        case .finished(.skipped(.alreadyThere(let url))): return "skipped, \(url.path) already there"
        case .finished(.skipped(.sameFile(let url))): return "skipped, \(url.path) is the same file"
        case .finished(.skipped(.alreadyOnPhone)): return "skipped, the phone already had it"
        case .failed(let failure): return "failed: \(failure.message)"
        case .cancelled: return "cancelled"
        }
    }

    /// Takes out what would identify a person or their machine rather than describe a problem:
    /// home folder names, the per-user temporary folder, disk names, and serial numbers.
    ///
    /// Disk names can hold spaces and apostrophes, so the ones in `volumeNames` are taken out
    /// whole. Any left over, such as a disk that has since been unplugged, are cut at the first
    /// space: a fragment remains, but nothing that reads as a name.
    public static func redacting(_ text: String, serials: [String], volumeNames: [String] = []) -> String {
        var result = text
        for serial in serials where serial.count >= 4 {
            result = result.replacingOccurrences(of: serial, with: "<serial>")
        }
        // Longest first, so a name that starts like another isn't cut short by it.
        for name in volumeNames.sorted(by: { $0.count > $1.count }) where !name.isEmpty {
            result = result.replacingOccurrences(of: "/Volumes/\(name)", with: "/Volumes/<disk>")
        }
        result = result.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        result = replacing(result, pattern: "/Users/[^/\\s\"']+", with: "/Users/<user>")
        result = replacing(result, pattern: "/var/folders/[^/\\s\"']+/[^/\\s\"']+/[A-Z]/", with: "/var/folders/<temporary>/")
        result = replacing(result, pattern: "/Volumes/[^/\\s\"']+", with: "/Volumes/<disk>")
        return result
    }

    private static func replacing(_ text: String, pattern: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
