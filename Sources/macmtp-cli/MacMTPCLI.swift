import Foundation

import MTPKit
import SupportKit
import TransferKit

/// The command-line face of MacMTP: what's on the bus, what's on the phone, and moving files.
///
///     macmtp scan                       What's on the USB bus, and what to do about it
///     macmtp list [path]                What's in a folder on the phone; the top level by default
///     macmtp pull <path>... [--to DIR]  Copy files or folders from the phone to this Mac
///     macmtp push <file>... <folder>    Copy files or folders onto the phone
///     macmtp diagnostics [--output F]   A report to send when something isn't working
///     macmtp demo <command>             The same commands against a simulated phone
///     macmtp help
///
/// Options that apply to more than one command:
///
///     --verbose              Show what's said to the phone, on standard error
///     --on-collision POLICY  keep (the default), overwrite, skip or skip-if-same
@main
struct MacMTPCLI {
    static func main() async {
        let arguments = Arguments.parse(CommandLine.arguments.dropFirst())
        let log = DiagnosticsLog(echoToStderr: arguments.flag("verbose"))
        do {
            switch arguments.command {
            case "scan": try await scan(arguments)
            case "list": try await list(arguments, source: .attached, log: log)
            case "pull": try await pull(arguments, source: .attached, log: log)
            case "push": try await push(arguments, source: .attached, log: log)
            case "rm": try await rm(arguments, source: .attached, log: log)
            case "diagnostics": try await diagnostics(arguments, log: log)
            case "demo": try await demo(arguments, log: log)
            case "help", "--help", "-h", "": usage()
            default: throw Failure("Unknown command \"\(arguments.command)\". Run `macmtp help` for the list.")
            }
        } catch let failure as Failure {
            fputs(failure.description, stderr)
            exit(1)
        } catch {
            fputs("Failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // MARK: Failure

    /// Something that didn't work, with what to do about it where there's something to do.
    struct Failure: Error {
        var headline: String
        var issues: [ConnectionIssue]

        init(_ headline: String, issues: [ConnectionIssue] = []) {
            self.headline = headline
            self.issues = issues
        }

        var description: String {
            var lines = [headline]
            for issue in issues {
                lines.append("")
                lines.append("\(issue.title).")
                lines.append("  \(issue.explanation)")
                for (index, step) in issue.steps.enumerated() {
                    lines.append("  \(index + 1). \(step)")
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    // MARK: Where the phone is

    enum Source {
        /// The first phone on the USB bus that offers file transfer.
        case attached
        /// A simulated Android phone with sample photos on it.
        case simulated
    }

    /// Opens a session to the phone, or fails with what to do about it.
    static func connect(to source: Source, log: DiagnosticsLog) async throws -> PhoneSession {
        if case .simulated = source {
            let phone = SimulatedPhone()
            return try PhoneSession.open(transport: phone.makeTransport(), log: log)
        }
        let devices = try USBDevice.list()
        guard let phone = devices.first(where: \.isUsablePhone) else {
            let diagnosis = ConnectionAdvisor.diagnose(devices: devices, link: nil)
            throw Failure(diagnosis.headline, issues: diagnosis.issues)
        }
        do {
            let transport = try IOKitUSBTransport(device: phone)
            return try PhoneSession.open(transport: transport, device: phone, log: log)
        } catch MTPTransportError.busy {
            let holders = phone.otherHolders
            let who = holders.isEmpty ? "another app" : holders.map(\.displayName).joined(separator: " and ")
            throw Failure("\(phone.name) is being used by \(who), and only one app can talk to a phone at a time.",
                          issues: [.heldByAnotherApp(device: phone, holder: holders.first)])
        } catch {
            let diagnosis = ConnectionAdvisor.diagnose(
                devices: devices,
                link: .unavailable(phone, .notResponding(error.localizedDescription))
            )
            throw Failure("\(phone.name) didn't answer.", issues: diagnosis.issues)
        }
    }

    static func withPhone(_ source: Source, log: DiagnosticsLog, _ body: (PhoneSession) async throws -> Void) async throws {
        let session = try await connect(to: source, log: log)
        do {
            try await body(session)
        } catch MTPError.storageUnavailable {
            await session.close()
            let device = try? USBDevice.list().first(where: \.isUsablePhone)
            throw Failure("The phone answers, but says it has nothing to share.",
                          issues: [.phoneSharesNoStorage(device ?? .pretendPhone())])
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    // MARK: scan

    static func scan(_ arguments: Arguments) async throws {
        let devices = try USBDevice.list()
        let diagnosis = ConnectionAdvisor.diagnose(devices: devices, link: nil)
        print(diagnosis.headline)
        print()
        print("USB devices: \(devices.count)")
        for device in devices {
            var line = "  \(device.summary)"
            let holders = device.otherHolders
            if !holders.isEmpty {
                line += " | also open in \(holders.map(\.displayName).joined(separator: ", "))"
            }
            print(line)
        }
        if !diagnosis.issues.isEmpty {
            print()
            for issue in diagnosis.issues {
                print("\(issue.title).")
                print("  \(issue.explanation)")
                for (index, step) in issue.steps.enumerated() {
                    print("  \(index + 1). \(step)")
                }
            }
        }
        if devices.contains(where: \.isUsablePhone) {
            print()
            print("Ready. Try `macmtp list`.")
        }
    }

    // MARK: list

    static func list(_ arguments: Arguments, source: Source = .attached, log: DiagnosticsLog) async throws {
        let path = arguments.positional.first ?? ""
        let deadline = deadline(after: arguments)
        try await withPhone(source, log: log) { session in
            announce(session, source: source)
            func read() async throws {
                let storage = try await storage(in: session, named: arguments.option("storage"))
                if path.isEmpty {
                    for candidate in try await session.storages() {
                        let free = candidate.isReadOnly ? "read-only" : "\(format(candidate.freeSpace)) free"
                        print("Storage: \(candidate.description) (\(free) of \(format(candidate.capacity)))")
                    }
                }
                let object = try await folder(at: path.isEmpty ? "" : path, in: session, storage: storage)
                guard object.isDirectory else {
                    print(describe(object))
                    return
                }
                let children = try await session.list(storage: object.storageID, parent: object.handle).sorted(by: comesBefore)
                print("/\(path): \(summarise(children))")
                for child in children {
                    print(describe(child))
                }
            }
            guard try await waitingForStorage(until: deadline, read) != nil else { throw MTPError.storageUnavailable }
        }
    }

    // MARK: pull

    static func pull(_ arguments: Arguments, source: Source = .attached, log: DiagnosticsLog) async throws {
        guard !arguments.positional.isEmpty else {
            throw Failure("Say what to pull, such as `macmtp pull DCIM/Camera`.")
        }
        let destination = URL(fileURLWithPath: arguments.option("to") ?? ".", isDirectory: true).standardizedFileURL
        var options = TransferQueue.Options()
        options.downloads = try collisionPolicy(arguments)
        let queue = TransferQueue(options: options, log: log)
        let progress = ProgressPrinter()

        try await withPhone(source, log: log) { session in
            announce(session, source: source)
            try await waitForStorage(session, until: deadline(after: arguments))
            await queue.attach(session)
            let watching = Task {
                for await items in queue.updates { progress.show(items) }
            }
            defer {
                watching.cancel()
                progress.clear()
            }
            for path in arguments.positional {
                let storage = try await storage(in: session, named: arguments.option("storage"))
                let object = try await file(at: path, in: session, storage: storage)
                let components = path.split(separator: "/").map(String.init)
                let folder = object.isDirectory ? components : Array(components.dropLast())
                // The phone's folder structure is kept under the destination.
                for (file, folderPath) in try await session.files(under: object, at: folder) {
                    let relative = (folderPath + [file.name]).joined(separator: "/")
                    await queue.add(.download(file, in: folderPath, to: destination.appendingPathComponent(relative)))
                }
            }
            _ = await queue.waitUntilIdle()

            var failed = 0
            for entry in await queue.items {
                let line = result(entry, relativeTo: destination)
                if line.contains("failed") || line.contains("cancelled") || line.contains("paused") { failed += 1 }
                print(line)
            }
            let count = await queue.items.count
            if failed > 0 {
                throw Failure("\(failed) of \(count) item(s) didn't copy.")
            }
        }
    }

    // MARK: push

    /// The only command that writes to the phone.
    static func push(_ arguments: Arguments, source: Source = .attached, log: DiagnosticsLog) async throws {
        guard arguments.positional.count >= 2 else {
            throw Failure("Say what to push and where, such as `macmtp push photo.jpg DCIM/Camera`. The folder comes last.")
        }
        let target = arguments.positional.last.map { $0.split(separator: "/").map(String.init) } ?? []
        let sources = arguments.positional.dropLast()
        var options = TransferQueue.Options()
        options.uploads = try collisionPolicy(arguments)
        let queue = TransferQueue(options: options, log: log)
        let progress = ProgressPrinter()

        try await withPhone(source, log: log) { session in
            announce(session, source: source)
            try await waitForStorage(session, until: deadline(after: arguments))
            await queue.attach(session)
            let watching = Task {
                for await items in queue.updates { progress.show(items) }
            }
            defer {
                watching.cancel()
                progress.clear()
            }
            for name in sources {
                let url = URL(fileURLWithPath: name, isDirectory: false).standardizedFileURL
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw Failure("There's nothing at \"\(url.path)\" on this Mac.")
                }
                let storage = try await storage(in: session, named: arguments.option("storage"))
                for (file, folder) in try localContents(of: url, folder: []) {
                    await queue.add(.upload(file, to: target + folder, storageID: storage))
                }
            }
            _ = await queue.waitUntilIdle()

            var failed = 0
            for entry in await queue.items {
                let line = result(entry, relativeTo: URL(fileURLWithPath: "/"))
                if !entry.state.isSettled || entry.state.canBeRetried { failed += 1 }
                print(line)
            }
            let count = await queue.items.count
            if failed > 0 {
                throw Failure("\(failed) of \(count) item(s) didn't copy.")
            }
        }
    }

    // MARK: rm

    /// Removes files or folders from the phone. Folders go with everything inside them.
    static func rm(_ arguments: Arguments, source: Source = .attached, log: DiagnosticsLog) async throws {
        guard !arguments.positional.isEmpty else {
            throw Failure("Say what to remove, such as `macmtp rm Download/notes.txt`.")
        }
        try await withPhone(source, log: log) { session in
            announce(session, source: source)
            let storage = try await storage(in: session, named: arguments.option("storage"))
            for path in arguments.positional {
                let object: PhoneObject
                do {
                    object = try await session.object(atPath: path, storage: storage)
                } catch MTPError.notFound {
                    throw Failure("There's nothing at \"/\(path)\" on the phone.")
                }
                try await session.delete(object)
                print("  removed  /\(path)\(object.isDirectory ? " (with everything inside it)" : "")")
            }
        }
    }

    // MARK: diagnostics

    static func diagnostics(_ arguments: Arguments, log: DiagnosticsLog) async throws {
        let devices = try USBDevice.list()
        let text = DiagnosticsExport.text(.init(appVersion: version, devices: devices, link: nil, log: log.snapshot()))
        if let output = arguments.option("output") {
            try text.write(toFile: output, atomically: true, encoding: .utf8)
            print("Wrote \(output). Read it before sending: file names are in it.")
        } else {
            print(text)
        }
    }

    // MARK: demo

    static func demo(_ arguments: Arguments, log: DiagnosticsLog) async throws {
        // The same command and options, one word along: `demo pull PATH --to DIR` is `pull`.
        let rest = Arguments(
            command: arguments.positional.first ?? "",
            positional: Array(arguments.positional.dropFirst()),
            options: arguments.options,
            flags: arguments.flags
        )
        guard ["list", "pull", "push"].contains(rest.command) else {
            throw Failure("Usage: `macmtp demo list [path]`, `demo pull <path> --to DIR` or `demo push <file> <folder>`.")
        }
        print("Using a simulated Android phone with sample photos on it.")
        print()
        switch rest.command {
        case "list": try await list(rest, source: .simulated, log: log)
        case "pull": try await pull(rest, source: .simulated, log: log)
        default: try await push(rest, source: .simulated, log: log)
        }
    }

    // MARK: help

    static func usage() {
        print("""
        macmtp — move photos and files between an Android phone and this Mac

        Usage: macmtp <command> [arguments]

          scan                        What's on the USB bus, and what to do about it
          list [path]                 What's in a folder on the phone; the top level by default
          pull <path>... [--to DIR]   Copy files or folders from the phone to this Mac.
                                      The phone's folder structure is kept under DIR.
          push <file>... <folder>     Copy files or folders onto the phone, into <folder>.
                                      The folder is made if the phone doesn't have it.
          rm <path>...                Remove files or folders from the phone. These two are the
                                      only commands that write to the phone.
          diagnostics [--output FILE] A report to send when something isn't working
          demo list|pull|push          The same, against a simulated phone with sample photos
          help                        This

        Options:

          --storage NAME          Which of the phone's storages to read, by name ("SD card")
                                  or number from 1. The first one unless said.
          --to DIR                Where pulled files go; the current folder by default
          --on-collision POLICY   keep (the default), overwrite, skip or skip-if-same
          --wait SECONDS          Keep asking while the phone is answering but sharing nothing,
                                  as when it's locked. It shares by itself once unlocked.
          --verbose               Show what's said to the phone, on standard error

        Examples:

          macmtp list                        The top level of the phone
          macmtp list DCIM/Camera            The camera's photos
          macmtp list --storage "SD card"    The top level of the SD card
          macmtp pull DCIM/Camera            Copy them into ./DCIM/Camera
          macmtp pull DCIM --to ~/Pictures   A whole folder, with everything inside it
          macmtp push holiday.mp4 DCIM/Camera   A file onto the phone
        """)
    }

    // MARK: Helpers

    static let version = "0.2.0 (2026-12-09)"

    private static func announce(_ session: PhoneSession, source: Source) {
        if case .simulated = source { return }
        let info = session.info
        print("Phone: \(info.manufacturer) \(info.model)")
    }

    /// The storage to work on: the one `--storage` names, by name or by number from 1, or else
    /// the first one the phone lists.
    private static func storage(in session: PhoneSession, named name: String?) async throws -> UInt32 {
        let storages = try await session.storages()
        guard let name, !name.isEmpty else {
            // Not naming one means the phone's main storage, whatever its ID.
            _ = try await session.ensureFolder(atPath: "")
            return storages.first?.id ?? PhoneStorage.primary
        }
        if let index = Int(name), (1...storages.count).contains(index) {
            return storages[index - 1].id
        }
        if let match = storages.first(where: { $0.description.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil }) {
            return match.id
        }
        throw Failure("The phone has no storage called \"\(name)\". It has: \(storages.map(\.description).joined(separator: ", ")).")
    }

    /// The folder named by `path`, which may be "" for the top level. Reading never makes one.
    private static func folder(at path: String, in session: PhoneSession, storage: UInt32) async throws -> PhoneObject {
        do {
            return path.isEmpty ? try await session.ensureFolder(atPath: "", storage: storage) : try await session.object(atPath: path, storage: storage)
        } catch MTPError.notFound {
            throw Failure("There's no folder at \"/\(path)\" on the phone.")
        }
    }

    /// The file or folder named by `path`.
    private static func file(at path: String, in session: PhoneSession, storage: UInt32) async throws -> PhoneObject {
        do {
            return try await session.object(atPath: path, storage: storage)
        } catch MTPError.notFound {
            throw Failure("There's nothing at \"/\(path)\" on the phone.")
        }
    }

    /// The file at `url`, or every file inside the folder at `url`. Each comes with its route
    /// below `url`, so a folder's structure can be rebuilt on the phone.
    private static func localContents(of url: URL, folder: [String]) throws -> [(file: URL, folder: [String])] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        if !isDirectory.boolValue { return [(url, folder)] }
        var files: [(file: URL, folder: [String])] = []
        for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey]) {
            let name = child.lastPathComponent
            if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                files += try localContents(of: child, folder: folder + [name])
            } else {
                files.append((child, folder))
            }
        }
        return files
    }

    /// How long to keep asking a phone that isn't sharing yet, from `--wait SECONDS`. Bare
    /// `--wait` means two minutes.
    static func deadline(after arguments: Arguments) -> Date? {
        let seconds = arguments.option("wait").map { Double($0) ?? 0 } ?? (arguments.flag("wait") ? 120 : 0)
        return seconds > 0 ? Date().addingTimeInterval(seconds) : nil
    }

    /// Waits for the phone to share something, if `--wait` asked for that.
    static func waitForStorage(_ session: PhoneSession, until deadline: Date?) async throws {
        let shared: Void? = try await waitingForStorage(until: deadline) {
            _ = try await session.ensureFolder(atPath: "")
        }
        if shared == nil { throw MTPError.storageUnavailable }
    }

    /// Runs `attempt`, and while the phone is answering but not sharing anything yet, keeps
    /// trying until `deadline`. Nil once the deadline passes without the phone coming round.
    static func waitingForStorage<T>(until deadline: Date?, _ attempt: () async throws -> T) async throws -> T? {
        var hinted = false
        while true {
            do {
                return try await attempt()
            } catch MTPError.storageUnavailable {
                guard let deadline, Date() < deadline else { return nil }
                if !hinted {
                    hinted = true
                    fputs("The phone is answering, but it isn't sharing anything yet: it's probably locked.\n"
                          + "Unlock it, tap Allow if it asks, and make sure File transfer is selected.\n", stderr)
                }
                try? await Task.sleep(for: .milliseconds(1500))
            }
        }
    }

    private static func collisionPolicy(_ arguments: Arguments) throws -> CollisionPolicy {
        guard let name = arguments.option("on-collision") else { return .keepBoth }
        switch name {
        case "keep", "keep-both": return .keepBoth
        case "overwrite", "replace": return .overwrite
        case "skip": return .skip
        case "skip-if-same", "skip-if-identical": return .skipIfSame
        default:
            throw Failure("Unknown --on-collision \"\(name)\". Use keep, overwrite, skip or skip-if-same.")
        }
    }

    private static func comesBefore(_ lhs: PhoneObject, _ rhs: PhoneObject) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    private static func describe(_ object: PhoneObject) -> String {
        let name = object.name.padding(toLength: 46, withPad: " ", startingAt: 0)
        let size = object.isDirectory ? "<folder>" : (object.isSizeKnown ? format(object.size) : "4 GB or more")
        let taken = object.modified.map { Self.dateFormatter.string(from: $0) } ?? ""
        let kind: String
        if object.isDirectory {
            kind = ""
        } else if object.isImage {
            kind = "photo"
        } else if object.isVideo {
            kind = "video"
        } else if object.isAudio {
            kind = "audio"
        } else {
            kind = "file"
        }
        return name + size.leftPadded(12) + "  " + taken.leftPadded(16) + "  " + kind
    }

    private static func summarise(_ objects: [PhoneObject]) -> String {
        let folders = objects.filter(\.isDirectory).count
        let photos = objects.filter(\.isImage).count
        let videos = objects.filter(\.isVideo).count
        let others = objects.count - folders - photos - videos
        let bytes = objects.reduce(UInt64(0)) { $0 + ($1.isSizeKnown ? $1.size : 0) }
        var parts: [String] = []
        if folders > 0 { parts.append("\(folders) folder\(folders == 1 ? "" : "s")") }
        if photos > 0 { parts.append("\(photos) photo\(photos == 1 ? "" : "s")") }
        if videos > 0 { parts.append("\(videos) video\(videos == 1 ? "" : "s")") }
        if others > 0 { parts.append("\(others) other file\(others == 1 ? "" : "s")") }
        let listing = parts.isEmpty ? "empty" : parts.joined(separator: ", ")
        return "\(objects.count) item\(objects.count == 1 ? "" : "s"): \(listing), \(format(bytes))"
    }

    /// One line for a transfer that's done. A download says where the file landed on this Mac;
    /// an upload says where it went on the phone.
    private static func result(_ entry: QueueEntry, relativeTo destination: URL) -> String {
        let name = entry.name
        switch entry.state {
        case .finished(.copied(let bytes, _)), .finished(.replaced(let bytes, _)):
            let where_: String
            if entry.transfer.direction == .upload {
                where_ = "/" + entry.transfer.phone.path
            } else {
                let landed = entry.state.landedAt ?? entry.transfer.localURL
                where_ = landed.path.replacingOccurrences(of: destination.path, with: ".").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            return "  copied   \(name)  \(format(bytes))  -> \(where_)"
        case .finished(.skipped(.alreadyThere)), .finished(.skipped(.sameFile)):
            return "  skipped  \(name)  already on this Mac"
        case .finished(.skipped(.alreadyOnPhone)):
            return "  skipped  \(name)"
        case .failed(let failure):
            return "  failed   \(name)  \(failure.message)"
        case .cancelled:
            return "  cancelled \(name)"
        case .paused(let reason):
            return "  paused   \(name)  \(reason.message)"
        case .waiting, .running:
            return "  waiting  \(name)"
        }
    }

    private static func format(_ bytes: UInt64) -> String {
        // The formatter spells zero "Zero KB".
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

// MARK: - Arguments

struct Arguments {
    let command: String
    private(set) var positional: [String] = []
    private(set) var options: [String: String] = [:]
    private(set) var flags: Set<String> = []

    static func parse<S: Sequence>(_ tokens: S) -> Arguments where S.Element == String {
        var pending = Array(tokens)
        let command = pending.isEmpty ? "" : pending.removeFirst()
        var arguments = Arguments(command: command)
        var index = 0
        while index < pending.count {
            let token = pending[index]
            guard token.hasPrefix("--") else {
                arguments.positional.append(token)
                index += 1
                continue
            }
            let name = String(token.dropFirst(2))
            if let equals = name.firstIndex(of: "=") {
                arguments.options[String(name[..<equals])] = String(name[name.index(after: equals)...])
            } else if index + 1 < pending.count, !pending[index + 1].hasPrefix("--") {
                // `--to DIR`: the next word is the value, unless the option is one that stands alone.
                arguments.options[name] = pending[index + 1]
                index += 1
            } else {
                arguments.flags.insert(name)
            }
            index += 1
        }
        return arguments
    }

    func option(_ name: String) -> String? {
        options[name]
    }

    func flag(_ name: String) -> Bool {
        flags.contains(name)
    }
}

// MARK: - Progress

/// One line that keeps changing while a file copies, when standard output is a terminal.
final class ProgressPrinter {
    private let enabled = isatty(STDOUT_FILENO) == 1
    private var lastLength = 0

    func show(_ items: [QueueEntry]) {
        guard enabled, let running = items.first(where: { $0.state.isRunning }),
              case .running(let progress, let bytes, let total) = running.state else { return }
        let of = total.map { " of " + ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? ""
        let line = "  copying \(running.name)  \(Int(progress * 100))%  \(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file))\(of)"
        lastLength = line.count
        fputs("\r" + line, stdout)
    }

    func clear() {
        guard enabled, lastLength > 0 else { return }
        fputs("\r" + String(repeating: " ", count: lastLength) + "\r", stdout)
        lastLength = 0
    }
}

extension String {
    func leftPadded(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}
