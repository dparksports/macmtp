import Foundation
import os

import MTPKit

/// One transfer and where it is.
public struct QueueEntry: Sendable, Identifiable, Equatable {
    public let transfer: Transfer
    public var state: TransferState
    public var id: UUID { transfer.id }
    public var name: String { transfer.name }

    public init(transfer: Transfer, state: TransferState) {
        self.transfer = transfer
        self.state = state
    }
}

/// Runs transfers one at a time and keeps track of where each one is.
///
/// A download lands in a temporary file beside its destination and is moved into place only
/// once it's complete, so an interrupted or cancelled transfer never leaves half a photo behind.
/// The phone can only do one thing at a time, so the queue is serial by design.
///
/// MTP has no way to resume a file part-way. When the phone disappears, the transfer under way
/// waits and starts over from its first byte when the phone is back; everything that finished
/// stays finished.
public actor TransferQueue {
    public struct Options: Sendable {
        /// What to do when a download's name is already taken on the Mac.
        public var downloads: CollisionPolicy = .keepBoth
        /// What to do when an upload's name is already taken on the phone.
        public var uploads: CollisionPolicy = .keepBoth
        /// When set, a collision is put to the person at the Mac instead of to the policies above.
        public var ask: (@Sendable (_ transfer: Transfer, _ existing: URL?) async -> CollisionPolicy)?
        public init() {}
    }

    /// The queue as it stands, oldest first. The same array comes through `updates` on change.
    public private(set) var items: [QueueEntry] = []
    /// Each change to `items`. A slow reader loses the oldest, never the latest.
    public nonisolated let updates: AsyncStream<[QueueEntry]>

    private let continuation: AsyncStream<[QueueEntry]>.Continuation
    private var options: Options
    private let store: QueueStore?
    private let log: DiagnosticsLog
    private var session: PhoneSession?
    private var worker: Task<Void, Never>?
    private var cancelRequested: Set<UUID> = []
    private var pausedByUser = false

    public init(options: Options = Options(), store: QueueStore? = nil, log: DiagnosticsLog = .shared) {
        self.options = options
        self.store = store
        self.log = log
        let (stream, continuation) = AsyncStream<[QueueEntry]>.makeStream(bufferingPolicy: .bufferingNewest(16))
        updates = stream
        self.continuation = continuation

        guard let store else { return }
        let saved = store.load()
        items = saved.map { QueueEntry(transfer: $0, state: .paused(.interrupted)) }
        // A quit or a crash part-way through a download leaves its temporary file behind.
        for transfer in saved where transfer.direction == .download {
            try? FileManager.default.removeItem(at: Self.temporaryFile(for: transfer.id, beside: transfer.localURL))
        }
        if !saved.isEmpty {
            log.info("transfer", "Picked up \(saved.count) unfinished transfer(s) from last time")
        }
    }

    // MARK: Adding

    public func add(_ transfer: Transfer) {
        add([transfer])
    }

    public func add(_ transfers: [Transfer]) {
        guard !transfers.isEmpty else { return }
        let state: TransferState = pausedByUser ? .paused(.user) : (session == nil ? .paused(.phoneDisconnected) : .waiting)
        items.append(contentsOf: transfers.map { QueueEntry(transfer: $0, state: state) })
        for transfer in transfers {
            log.info("transfer", "Queued \(transfer.direction) of \(transfer.phone.path)")
        }
        publish()
        startWorkerIfNeeded()
    }

    // MARK: Changing

    public func cancel(id: UUID) {
        guard let index = index(of: id) else { return }
        switch items[index].state {
        case .running:
            // Marked here and now; the worker leaves it alone once the transfer stops.
            cancelRequested.insert(id)
            items[index].state = .cancelled
            publish()
            worker?.cancel()
        case .waiting, .paused:
            items[index].state = .cancelled
            publish()
        case .finished, .failed, .cancelled:
            break
        }
    }

    public func retry(id: UUID) {
        guard let index = index(of: id), items[index].state.canBeRetried else { return }
        items[index].state = pausedByUser ? .paused(.user) : (session == nil ? .paused(.phoneDisconnected) : .waiting)
        publish()
        startWorkerIfNeeded()
    }

    /// Takes a transfer out of the list. One that's running has to be cancelled first.
    public func remove(id: UUID) {
        guard let index = index(of: id), !items[index].state.isRunning else { return }
        items.remove(at: index)
        publish()
    }

    public func clearFinished() {
        items.removeAll { $0.state.isSettled }
        publish()
    }

    public func pause() {
        guard !pausedByUser else { return }
        pausedByUser = true
        for index in items.indices where items[index].state == .waiting {
            items[index].state = .paused(.user)
        }
        publish()
        // The one under way is marked paused once it stops.
        worker?.cancel()
    }

    /// Changes what happens when a name is already taken. What's already running is unaffected.
    public func updatePolicies(downloads: CollisionPolicy? = nil, uploads: CollisionPolicy? = nil) {
        if let downloads { options.downloads = downloads }
        if let uploads { options.uploads = uploads }
    }

    public func resume() {
        guard pausedByUser else { return }
        pausedByUser = false
        for index in items.indices where items[index].state == .paused(.user) {
            items[index].state = session == nil ? .paused(.phoneDisconnected) : .waiting
        }
        publish()
        startWorkerIfNeeded()
    }

    // MARK: Phone

    /// Says a phone is connected and ready. Transfers that were waiting for one start.
    public func attach(_ session: PhoneSession) {
        self.session = session
        for index in items.indices {
            if case .paused(let reason) = items[index].state, reason != .user {
                items[index].state = .waiting
            }
        }
        publish()
        startWorkerIfNeeded()
    }

    /// Says the phone is gone. The transfer under way stops and waits for the next one.
    public func detach() {
        guard session != nil else { return }
        session = nil
        if let worker {
            worker.cancel()
        } else {
            pauseWaiting(for: .phoneDisconnected)
            publish()
        }
    }

    /// Returns once nothing is running: everything has finished, failed or is paused.
    public func waitUntilIdle(timeout: TimeInterval = 3600) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while worker != nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return worker == nil
    }

    // MARK: Running transfers

    private func startWorkerIfNeeded() {
        guard session != nil, !pausedByUser, worker == nil else { return }
        worker = Task { await self.runWorker() }
    }

    /// Takes transfers in order until there's nothing left to do. Cancelling one transfer
    /// cancels the whole task, since anything it awaited from then on would be cancelled too, so
    /// the loop ends there and a fresh one starts for whatever remains.
    private func runWorker() async {
        while !Task.isCancelled, let session, let index = items.firstIndex(where: { $0.state == .waiting }) {
            let transfer = items[index].transfer
            await run(transfer, using: session)
        }
        worker = nil
        if session == nil {
            pauseWaiting(for: .phoneDisconnected)
        }
        publish()
        if session != nil, !pausedByUser, items.contains(where: { $0.state == .waiting }) {
            startWorkerIfNeeded()
        }
    }

    private func run(_ transfer: Transfer, using session: PhoneSession) async {
        let id = transfer.id
        setState(.running(progress: 0, bytes: 0, total: transfer.phone.size), for: id)
        log.info("transfer", "\(transfer.direction == .download ? "Downloading" : "Uploading") \(transfer.phone.path)")
        do {
            let outcome: TransferOutcome
            switch transfer.direction {
            case .download:
                outcome = try await download(transfer, using: session)
            case .upload:
                outcome = try await upload(transfer, using: session)
            }
            cancelRequested.remove(id)
            setState(.finished(outcome), for: id)
            log.info("transfer", "Finished \(transfer.name): \(Self.describe(outcome))")
        } catch {
            if cancelRequested.remove(id) != nil { return }
            settle(transfer, with: error)
        }
    }

    /// Decides what an error means for the transfer that hit it, and for the ones behind it.
    private func settle(_ transfer: Transfer, with error: Error) {
        let id = transfer.id
        log.warning("transfer", "\(transfer.name): \(error.localizedDescription)")
        switch error {
        case let failure as TransferFailure:
            setState(.failed(failure), for: id)
        case let failure as MTPError:
            switch failure {
            case .notConnected, .lostSynchronization, .cancelled:
                stopWaitingForPhone()
            case .deviceRejected(_, let code) where code == MTPResponseCode.storeFull.rawValue:
                setState(.failed(.phoneFull), for: id)
                pauseWaiting(for: .phoneFull)
                publish()
            case .deviceRejected(let operation, let code)
                where code == MTPResponseCode.invalidObjectHandle.rawValue && operation == MTPOperation.getObject.name:
                // It was in the listing a moment ago; it has gone since.
                setState(.failed(.phoneFileMissing), for: id)
            default:
                setState(.failed(.rejected(failure.errorDescription ?? "The phone turned it down.")), for: id)
            }
        case let failure as MTPTransportError:
            switch failure {
            case .disconnected, .aborted, .closed:
                stopWaitingForPhone()
            default:
                setState(.failed(.failed(failure.errorDescription ?? "The USB transfer failed.")), for: id)
            }
        default:
            setState(.failed(.failed(error.localizedDescription)), for: id)
        }
    }

    /// The phone is gone as far as this queue is concerned: the transfer under way waits for
    /// it, and so do the ones behind it.
    private func stopWaitingForPhone() {
        let reason: PauseReason = pausedByUser ? .user : .phoneDisconnected
        for index in items.indices where items[index].state == .waiting || items[index].state.isRunning {
            items[index].state = .paused(reason)
        }
        publish()
    }

    private func download(_ transfer: Transfer, using session: PhoneSession) async throws -> TransferOutcome {
        let reference = transfer.phone
        let object: PhoneObject
        do {
            object = try await session.object(atPath: reference.path, storage: reference.storageID)
        } catch MTPError.notFound {
            throw TransferFailure.phoneFileMissing
        }
        guard !object.isDirectory else { throw TransferFailure.rejected("\(reference.name) is a folder now.") }

        let requested = transfer.localURL
        let exists = FileManager.default.fileExists(atPath: requested.path)
        let policy = exists ? await policy(for: transfer, existing: requested) : .overwrite
        if exists {
            if policy == .skip { return .skipped(.alreadyThere(requested)) }
            if policy == .skipIfSame, object.isSizeKnown, let modified = object.modified,
               Self.looksLikeSameFile(requested, size: object.size, modified: modified) {
                return .skipped(.sameFile(requested))
            }
        }
        // Only an overwrite goes to the name that's taken; everything else picks a free one.
        let replacing = exists && policy == .overwrite
        let destination = exists && !replacing ? requested.numberedDuplicate() : requested

        // The destination's folder may not exist yet, as when a whole tree is being mirrored.
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw TransferFailure.failed("Couldn't make the folder to copy into: \(error.localizedDescription)")
        }
        let temporary = Self.temporaryFile(for: transfer.id, beside: destination)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let report = progressReporter(for: transfer.id)
        let received = try await session.download(object, to: temporary, progress: report)
        // Keep the date the phone has for the file, as other transfer tools do.
        if let modified = object.modified {
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: temporary.path)
        }
        try Self.install(temporary, at: destination, replacing: replacing)
        if replacing {
            return .replaced(bytes: received, at: destination)
        }
        return .copied(bytes: received, to: destination)
    }

    private func upload(_ transfer: Transfer, using session: PhoneSession) async throws -> TransferOutcome {
        let source = transfer.localURL
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        } catch {
            throw TransferFailure.localFileMissing
        }
        let localSize = (attributes[.size] as? NSNumber)?.uint64Value
        let localModified = attributes[.modificationDate] as? Date
        let reference = transfer.phone
        let folder = try await session.ensureFolder(atPath: reference.folderPath.joined(separator: "/"), storage: reference.storageID)
        let children = try await session.list(storage: folder.storageID, parent: folder.handle)

        let requested = reference.name
        var name = requested
        let sameName = { (candidate: PhoneObject) in candidate.name.caseInsensitiveCompare(requested) == .orderedSame }
        if let existing = children.first(where: sameName) {
            let policy = await policy(for: transfer, existing: nil)
            switch policy {
            case .skip:
                return .skipped(.alreadyOnPhone)
            case .overwrite:
                // The old file goes first: the phone has no way to replace a file in place.
                try await session.delete(existing)
            case .keepBoth:
                name = Self.freeNameLike(requested, among: children)
            case .skipIfSame:
                let hasSameDate = localModified.map { MTPDateString.format($0) == existing.info.dateModified } == true
                if existing.isSizeKnown, existing.size == localSize, hasSameDate {
                    return .skipped(.alreadyOnPhone)
                }
                name = Self.freeNameLike(requested, among: children)
            }
        }
        let report = progressReporter(for: transfer.id)
        let uploaded = try await session.upload(
            fileAt: source,
            toParent: folder.handle,
            storage: folder.storageID,
            name: name,
            progress: report
        )
        return .copied(bytes: uploaded.isSizeKnown ? uploaded.size : 0, to: source)
    }

    private func policy(for transfer: Transfer, existing: URL?) async -> CollisionPolicy {
        if let ask = options.ask {
            return await ask(transfer, existing)
        }
        return transfer.direction == .download ? options.downloads : options.uploads
    }

    /// Reports progress at most ten times a second, and always at the end. The closure is only
    /// held for as long as the transfer it reports on, so it can hold the queue firmly.
    private func progressReporter(for id: UUID) -> @Sendable (UInt64, UInt64) -> Void {
        let gate = ProgressGate()
        return { bytes, total in
            gate.offer(bytes: bytes, total: total) {
                Task { await self.updateProgress(id: id, bytes: bytes, total: total) }
            }
        }
    }

    private func updateProgress(id: UUID, bytes: UInt64, total reported: UInt64) {
        guard let index = index(of: id), case .running = items[index].state else { return }
        let total = reported == PhoneObject.unknownSize ? nil : reported
        let progress = total.map { $0 == 0 ? 1 : min(Double(bytes) / Double($0), 1) } ?? 0
        items[index].state = .running(progress: progress, bytes: bytes, total: total)
        continuation.yield(items)
    }

    // MARK: Bookkeeping

    private func index(of id: UUID) -> Int? {
        items.firstIndex { $0.transfer.id == id }
    }

    private func setState(_ state: TransferState, for id: UUID) {
        guard let index = index(of: id) else { return }
        items[index].state = state
        publish()
    }

    private func pauseWaiting(for reason: PauseReason) {
        for index in items.indices where items[index].state == .waiting {
            items[index].state = .paused(reason)
        }
    }

    private func publish() {
        continuation.yield(items)
        guard let store else { return }
        store.save(items.filter { !$0.state.isSettled }.map(\.transfer))
    }

    // MARK: Files on the Mac

    /// A download in progress sits beside where it will land, hidden, and named after the
    /// transfer rather than the file: the final name isn't known until the download is done,
    /// and a leftover from an interrupted run has to be findable without it.
    private static func temporaryFile(for id: UUID, beside destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".\(id.uuidString.prefix(8)).macmtp-part")
    }

    /// Puts a finished download in place in one step, so nothing ever sees a half-written file.
    private static func install(_ temporary: URL, at destination: URL, replacing: Bool) throws {
        let manager = FileManager.default
        do {
            if replacing {
                _ = try manager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: destination)
            }
        } catch {
            throw TransferFailure.failed("Couldn't put the file in place: \(error.localizedDescription)")
        }
    }

    /// Whether the file on the Mac looks like the one on the phone: same size, and a date
    /// within a few seconds. Dates cross the cable in whole seconds, so exact is too strict.
    private static func looksLikeSameFile(_ url: URL, size: UInt64, modified: Date) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let existingSize = (attributes[.size] as? NSNumber)?.uint64Value,
              let existingDate = attributes[.modificationDate] as? Date else { return false }
        return existingSize == size && abs(existingDate.timeIntervalSince(modified)) < 5
    }

    /// `name` with a number added, unless nothing among `children` has it already.
    private static func freeNameLike(_ name: String, among children: [PhoneObject]) -> String {
        numberedName(name) { candidate in
            children.contains { $0.name.caseInsensitiveCompare(candidate) == .orderedSame }
        }
    }

    private static func describe(_ outcome: TransferOutcome) -> String {
        switch outcome {
        case .copied(let bytes, let url): return "\(bytes) bytes to \(url.lastPathComponent)"
        case .replaced(let bytes, let url): return "\(bytes) bytes, replacing \(url.lastPathComponent)"
        case .skipped(.alreadyThere(let url)), .skipped(.sameFile(let url)): return "\(url.lastPathComponent) was already there"
        case .skipped(.alreadyOnPhone): return "the phone already had it"
        }
    }
}

/// Lets progress reports through at most ten times a second, and always the last one.
private final class ProgressGate: Sendable {
    private let lastReport = OSAllocatedUnfairLock(initialState: Date.distantPast)

    func offer(bytes: UInt64, total: UInt64, deliver: @escaping @Sendable () -> Void) {
        let due = lastReport.withLock { last -> Bool in
            if total > 0, bytes >= total { return true }
            guard Date().timeIntervalSince(last) >= 0.1 else { return false }
            last = Date()
            return true
        }
        if due { deliver() }
    }
}
