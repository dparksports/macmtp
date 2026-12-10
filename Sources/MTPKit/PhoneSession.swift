import Foundation
import os

/// Something that changed on the phone while it was connected.
public enum PhoneEvent: Sendable, Equatable {
    case objectAdded(handle: UInt32)
    case objectRemoved(handle: UInt32)
    case objectInfoChanged(handle: UInt32)
    case storageChanged
}

/// One storage area on the phone: its internal storage or an SD card.
public struct PhoneStorage: Sendable, Identifiable, Equatable {
    /// The phone's main storage, whichever ID it has. Every call that takes a storage accepts
    /// this in place of an ID and uses the first one the phone lists, since phones don't agree
    /// on what that ID is.
    public static let primary: UInt32 = 0

    public let id: UInt32
    public let info: MTPStorageInfo

    public var description: String { info.description }
    public var capacity: UInt64 { info.maxCapacity }
    public var freeSpace: UInt64 { info.freeSpace }
    public var isReadOnly: Bool { info.isReadOnly }
}

/// One file or folder on the phone.
public struct PhoneObject: Sendable, Identifiable, Hashable {
    /// Parent handle of objects sitting directly in a storage's root.
    public static let root: UInt32 = 0

    /// The top level of a storage, for callers that work in folder paths and may be given "".
    public static func rootObject(storage: UInt32) -> PhoneObject {
        var info = MTPObjectInfo(storageID: storage, format: MTPObjectFormat.association.rawValue, size: 0, parent: root, filename: "", created: nil, modified: nil)
        info.associationType = 1
        return PhoneObject(handle: root, storageID: storage, parent: root, info: info, datesAreUTC: false)
    }
    public static let unknownSize: UInt64 = 0xFFFFFFFF

    public let handle: UInt32
    public let storageID: UInt32
    public let parent: UInt32
    public let info: MTPObjectInfo
    private let datesAreUTC: Bool

    public var id: UInt32 { handle }
    public var name: String { info.filename }
    public var isDirectory: Bool {
        info.format == MTPObjectFormat.association.rawValue || info.associationType == 1
    }
    /// ObjectInfo reports sizes in 32 bits, so anything of 4 GB or more shows as `unknownSize`.
    public var size: UInt64 {
        info.size == MTPObjectInfo.unknownSize ? Self.unknownSize : UInt64(info.size)
    }
    public var isSizeKnown: Bool { size != Self.unknownSize }
    public var created: Date? { MTPDateString.parse(info.dateCreated, asUTC: datesAreUTC) }
    public var modified: Date? { MTPDateString.parse(info.dateModified, asUTC: datesAreUTC) }
    public var kind: MTPObjectFormat.Kind { MTPObjectFormat.kind(of: info.format, fileName: name) }
    public var isImage: Bool { kind == .image }
    public var isVideo: Bool { kind == .video }
    public var isAudio: Bool { kind == .audio }
    public var fileExtension: String { (name as NSString).pathExtension.lowercased() }

    /// Stable identity across reconnects: object handles aren't guaranteed to survive one.
    public var fingerprint: String {
        "\(name)|\(info.size)|\(info.dateModified)"
    }

    init(handle: UInt32, storageID: UInt32, parent: UInt32, info: MTPObjectInfo, datesAreUTC: Bool) {
        self.handle = handle
        self.storageID = storageID
        self.parent = parent
        self.info = info
        self.datesAreUTC = datesAreUTC
    }
}

/// Names the phone will accept. Android rejects slashes, "." and "..".
public enum PhoneName {
    public static func sanitized(_ proposed: String) -> String {
        var name = proposed.replacingOccurrences(of: "/", with: "-")
        if name.isEmpty || name == "." || name == ".." { name = "file" }
        return String(name.prefix(200))
    }
}

/// One open connection to a phone: a high-level, asynchronous view over `MTPConnection`.
///
/// Calls run one at a time on a private thread, so a long transfer never stalls a cooperative
/// thread-pool thread and the phone only ever sees a single transaction at a time.
public actor PhoneSession {
    public nonisolated let info: MTPDeviceInfo
    public nonisolated let usbDevice: USBDevice?
    public nonisolated let quirks: DeviceQuirks
    /// Changes the phone reports while connected, on a first-in-first-out stream.
    public nonisolated let events: AsyncStream<PhoneEvent>
    public nonisolated let log: DiagnosticsLog

    private let connection: MTPConnection
    private let queue: DispatchQueue
    private let eventContinuation: AsyncStream<PhoneEvent>.Continuation
    private var listingCache: [ListingKey: [PhoneObject]] = [:]
    /// The storage `PhoneStorage.primary` turned out to be, once it's been asked for.
    private var defaultStorageID: UInt32?
    private var isOpen = true

    private struct ListingKey: Hashable {
        let storage: UInt32
        let parent: UInt32
    }

    /// Set by the caller's task when it is cancelled; read between packets on the session thread.
    private final class Cancellation: @unchecked Sendable {
        private let flag = OSAllocatedUnfairLock(initialState: false)
        var isSet: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }

    // MARK: Opening and closing

    /// Opens a session. Throws if the phone refuses one or doesn't answer.
    ///
    /// `selectingQuirks` is asked for more quirks once the phone has said which model it is, so a
    /// per-model table can be applied before anything else is asked of it.
    public static func open(
        transport: MTPTransport,
        device: USBDevice? = nil,
        quirks: DeviceQuirks = .standard,
        selectingQuirks: ((MTPDeviceInfo) -> DeviceQuirks)? = nil,
        log: DiagnosticsLog = .shared
    ) throws -> PhoneSession {
        let connection = MTPConnection(transport: transport, quirks: quirks, log: log)
        let queue = DispatchQueue(label: "macmtp.mtp-session", qos: .userInitiated)
        var effective = quirks
        let info: MTPDeviceInfo
        do {
            info = try queue.sync {
                let info = try connection.getDeviceInfo()
                if let selectingQuirks {
                    effective = quirks.merging(selectingQuirks(info))
                    connection.apply(effective)
                }
                try connection.openSession()
                return info
            }
        } catch {
            transport.close()
            throw error
        }
        log.info("mtp", "Session open with \(info.model) (\(info.manufacturer)); \(info.operations.count) operations, events: \(info.events.count)")
        return PhoneSession(connection: connection, info: info, device: device, quirks: effective, queue: queue, log: log)
    }

    private init(connection: MTPConnection, info: MTPDeviceInfo, device: USBDevice?, quirks: DeviceQuirks, queue: DispatchQueue, log: DiagnosticsLog) {
        self.connection = connection
        self.info = info
        self.usbDevice = device
        self.quirks = quirks
        self.queue = queue
        self.log = log
        let (stream, continuation) = AsyncStream<PhoneEvent>.makeStream()
        events = stream
        eventContinuation = continuation
        startEventReader()
    }

    private nonisolated func startEventReader() {
        let connection = self.connection
        let continuation = eventContinuation
        let thread = Thread { [weak self] in
            while true {
                do {
                    guard let event = try connection.readEvent(timeout: 1),
                          let change = Self.phoneEvent(from: event) else { continue }
                    continuation.yield(change)
                    // The phone changed behind our back, so cached listings can't be trusted any longer.
                    Task { await self?.phoneChanged(change) }
                } catch MTPTransportError.timeout {
                    continue    // a quiet second; keep listening
                } catch let failure {
                    let gone: Bool
                    switch failure as? MTPTransportError {
                    case .disconnected?, .closed?: gone = true
                    default: gone = false
                    }
                    if gone {
                        // The phone went away, or the session was closed. Ending the stream is
                        // how whoever holds this session learns that it's over.
                        self?.log.debug("mtp", "Stopped listening for phone events: \(failure)")
                        continuation.finish()
                    } else {
                        // The event pipe isn't usable on this phone. That costs change
                        // notifications, nothing else, so the session carries on without them.
                        self?.log.warning("mtp", "Not listening for phone events on this phone (\(failure))")
                    }
                    return
                }
            }
        }
        thread.name = "macmtp.mtp-events"
        thread.start()
    }

    private func phoneChanged(_ change: PhoneEvent) {
        invalidateListings()
        if case .storageChanged = change { defaultStorageID = nil }
    }

    private nonisolated static func phoneEvent(from event: MTPConnection.Event) -> PhoneEvent? {
        let handle = event.parameters.first ?? 0
        switch event.code {
        case MTPEventCode.objectAdded.rawValue: return .objectAdded(handle: handle)
        case MTPEventCode.objectRemoved.rawValue: return .objectRemoved(handle: handle)
        case MTPEventCode.objectInfoChanged.rawValue: return .objectInfoChanged(handle: handle)
        case MTPEventCode.storeAdded.rawValue, MTPEventCode.storeRemoved.rawValue: return .storageChanged
        default: return nil
        }
    }

    /// Closes the session and releases the phone's USB interface.
    public func close() async {
        guard isOpen else { return }
        isOpen = false
        // A transfer still waiting on the phone is given up on first: the session thread runs
        // one thing at a time, so the close below would otherwise wait out its timeout.
        connection.abortIfWaiting()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.connection.close()
                continuation.resume()
            }
        }
        eventContinuation.finish()
        log.info("mtp", "Session closed")
    }

    /// Makes the Mac re-enumerate the phone, which to the phone looks like being unplugged and
    /// replugged. Used when the two sides have lost track of each other.
    public func reset() async {
        guard isOpen else { return }
        isOpen = false
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.connection.resetDevice()
                continuation.resume()
            }
        }
        eventContinuation.finish()
        log.warning("mtp", "Asked the Mac to re-enumerate the phone")
    }

    public var isReady: Bool { isOpen }

    // MARK: Browsing

    public func storages() async throws -> [PhoneStorage] {
        try await run { connection, _ in
            let (response, payload) = try connection.request(.getStorageIDs)
            try connection.check(response, operation: .getStorageIDs)
            let ids = MTPByteReader.uint32s(in: payload)
            return try ids.map { id in
                let (infoResponse, infoPayload) = try connection.request(.getStorageInfo, parameters: [id])
                try connection.check(infoResponse, operation: .getStorageInfo)
                return PhoneStorage(id: id, info: try MTPStorageInfo(infoPayload))
            }
        }
    }

    /// Lists one folder. `onBatch` is called as results accumulate, so a large folder can start
    /// filling the screen before every file has been described.
    public func list(
        storage: UInt32 = PhoneStorage.primary,
        parent: UInt32 = PhoneObject.root,
        onBatch: (@Sendable ([PhoneObject]) -> Void)? = nil
    ) async throws -> [PhoneObject] {
        let storage = try await resolvedStorage(storage)
        let key = ListingKey(storage: storage, parent: parent)
        if let cached = listingCache[key] { return cached }
        let datesAreUTC = quirks.datesAreUTC
        let objects: [PhoneObject] = try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            let (response, payload) = try connection.request(.getObjectHandles, parameters: [storage, 0, Self.wireParent(parent)])
            try connection.check(response, operation: .getObjectHandles)
            let handles = MTPByteReader.uint32s(in: payload)
            var objects: [PhoneObject] = []
            objects.reserveCapacity(handles.count)
            for handle in handles {
                guard !cancellation.isSet else { throw MTPError.cancelled }
                let (infoResponse, infoPayload) = try connection.request(.getObjectInfo, parameters: [handle])
                // An object can vanish between the two requests; that isn't an error.
                guard infoResponse.isOK, let info = try? MTPObjectInfo(infoPayload) else { continue }
                objects.append(PhoneObject(handle: handle, storageID: info.storageID, parent: Self.localParent(info.parent), info: info, datesAreUTC: datesAreUTC))
                if objects.count % 64 == 0 { onBatch?(Array(objects.suffix(64))) }
            }
            return objects
        }
        if !objects.isEmpty { listingCache[key] = objects }
        return objects
    }

    /// Re-reads everything on next access, e.g. after the phone reported a change.
    public func invalidateListings() {
        listingCache = [:]
    }

    /// The storage to use: `storage` itself, or the phone's main one when that's what was asked
    /// for. A phone that lists none can't be read, and says why through the error.
    private func resolvedStorage(_ storage: UInt32) async throws -> UInt32 {
        guard storage == PhoneStorage.primary else { return storage }
        if let defaultStorageID { return defaultStorageID }
        let ids: [UInt32] = try await run { connection, _ in
            let (response, payload) = try connection.request(.getStorageIDs)
            try connection.check(response, operation: .getStorageIDs)
            return MTPByteReader.uint32s(in: payload)
        }
        guard let first = ids.first else { throw MTPError.storageUnavailable }
        defaultStorageID = first
        return first
    }

    public func objectInfo(handle: UInt32) async throws -> PhoneObject {
        let datesAreUTC = quirks.datesAreUTC
        return try await run { connection, _ in
            let (response, payload) = try connection.request(.getObjectInfo, parameters: [handle])
            try connection.check(response, operation: .getObjectInfo)
            let info = try MTPObjectInfo(payload)
            return PhoneObject(handle: handle, storageID: info.storageID, parent: Self.localParent(info.parent), info: info, datesAreUTC: datesAreUTC)
        }
    }

    /// Finds an object from its path, such as "DCIM/Camera/IMG_0001.jpg".
    public func object(atPath path: String, storage: UInt32 = PhoneStorage.primary) async throws -> PhoneObject {
        var parent = PhoneObject.root
        var object: PhoneObject?
        for component in path.split(separator: "/").map(String.init) {
            let children = try await list(storage: storage, parent: parent)
            guard let match = children.first(where: { $0.name == component }) ?? children.first(where: { $0.name.lowercased() == component.lowercased() }) else {
                throw MTPError.notFound(path)
            }
            object = match
            parent = match.handle
        }
        guard let object else { throw MTPError.notFound(path) }
        return object
    }

    // MARK: Phone → Mac

    /// Downloads a file to `url`, creating or replacing it, and returns the byte count.
    @discardableResult
    public func download(
        _ object: PhoneObject,
        to url: URL,
        progress: (@Sendable (_ transferred: UInt64, _ total: UInt64) -> Void)? = nil
    ) async throws -> UInt64 {
        guard !object.isDirectory else { throw MTPError.unsupported("downloading a folder as one file") }
        let received: UInt64 = try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            if !FileManager.default.createFile(atPath: url.path, contents: nil) {
                throw MTPError.writeFailed("couldn't create \(url.lastPathComponent)")
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            var received: UInt64 = 0
            let response = try connection.perform(.getObject, parameters: [object.handle]) { chunk in
                if cancellation.isSet { throw MTPError.cancelled }
                try file.write(contentsOf: chunk)
                received += UInt64(chunk.count)
                progress?(received, object.size)
            }
            try connection.check(response, operation: .getObject)
            return received
        }
        if object.isSizeKnown, object.size != received {
            throw MTPError.sizeMismatch(expected: object.size, received: received)
        }
        self.log.debug("mtp", "Downloaded \(object.name): \(received) bytes")
        return received
    }

    /// Fetches the first bytes of a file, enough to read its embedded preview, if the phone allows it.
    public func readPrefix(of object: PhoneObject, maxBytes: Int) async throws -> Data {
        guard !object.isDirectory, maxBytes > 0 else { return Data() }
        let limit = UInt32(clamping: maxBytes)
        return try await run { connection, _ in
            if connection.supportsPartialReads {
                let (response, payload) = try connection.request(.getPartialObject, parameters: [object.handle, 0, limit])
                switch response.code {
                case MTPResponseCode.ok.rawValue:
                    return payload
                case MTPResponseCode.operationNotSupported.rawValue:
                    connection.markPartialReadsBroken()
                    self.log.info("mtp", "The phone advertises GetPartialObject but doesn't support it")
                default:
                    throw MTPError.deviceRejected(operation: "GetPartialObject", code: response.code)
                }
            }
            // Without ranged reads there are two options: the phone's own thumbnail, or fetching
            // the start of the file and leaving the rest behind.
            if object.info.thumbSize > 0 {
                let (response, payload) = try connection.request(.getThumb, parameters: [object.handle])
                if response.isOK, !payload.isEmpty { return payload }
            }
            // Abandoning a large file can cost a reconnect, so big files go without a preview.
            guard object.isSizeKnown, object.size <= 64 << 20 else { return Data() }
            var prefix = Data()
            do {
                let response = try connection.perform(.getObject, parameters: [object.handle]) { chunk in
                    if prefix.count >= maxBytes { throw MTPError.cancelled }
                    prefix.append(contentsOf: chunk.prefix(maxBytes - prefix.count))
                }
                try connection.check(response, operation: .getObject)
            } catch MTPError.cancelled {
                // Expected: the rest of the file was deliberately left behind.
            }
            return prefix
        }
    }

    // MARK: Mac → phone

    /// Uploads a file into a folder on the phone and verifies the stored size.
    @discardableResult
    public func upload(
        fileAt source: URL,
        toParent parent: UInt32 = PhoneObject.root,
        storage: UInt32 = PhoneStorage.primary,
        name: String? = nil,
        progress: (@Sendable (_ transferred: UInt64, _ total: UInt64) -> Void)? = nil
    ) async throws -> PhoneObject {
        let storage = try await resolvedStorage(storage)
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        guard let size = (attributes[.size] as? NSNumber)?.uint64Value, size < UInt64(MTPObjectInfo.unknownSize) else {
            throw MTPError.unsupported("files of 4 GB or more")
        }
        let filename = PhoneName.sanitized(name ?? source.lastPathComponent)
        let datesAreUTC = quirks.datesAreUTC
        let object: PhoneObject = try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            let modified = attributes[.modificationDate] as? Date
            let info = MTPObjectInfo(
                storageID: storage,
                format: MTPObjectFormat.uploadCode(forFileName: filename),
                size: UInt32(size),
                parent: Self.wireParent(parent),
                filename: filename,
                created: modified,
                modified: modified
            )
            let infoResponse = try connection.perform(.sendObjectInfo, parameters: [storage, Self.wireParent(parent)], sending: info.encoded())
            try connection.check(infoResponse, operation: .sendObjectInfo)
            // Android answers with the storage, the parent and the new object's handle.
            let handle = infoResponse.parameters.count >= 3 ? infoResponse.parameters[2] : 0

            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            do {
                var sent: UInt64 = 0
                let dataResponse = try connection.perform(.sendObject, sendingStreamOfLength: size) { buffer in
                    if cancellation.isSet { throw MTPError.cancelled }
                    // FileHandle won't read straight into raw memory; copy what it hands back instead.
                    guard let chunk = try file.read(upToCount: buffer.count), !chunk.isEmpty else { return 0 }
                    chunk.copyBytes(to: buffer.bindMemory(to: UInt8.self).baseAddress!, count: chunk.count)
                    sent += UInt64(chunk.count)
                    progress?(sent, size)
                    return chunk.count
                }
                try connection.check(dataResponse, operation: .sendObject)
            } catch {
                // The phone may be left with a partial file; remove it when that can still be done.
                if connection.isInSync, handle != 0 {
                    _ = try? connection.perform(.deleteObject, parameters: [handle, UInt32(info.format)])
                }
                throw error
            }

            guard handle != 0 else { return PhoneObject(handle: 0, storageID: storage, parent: parent, info: info, datesAreUTC: datesAreUTC) }
            // Trust what the phone says it stored, not the OK alone.
            let (verifyResponse, verifyPayload) = try connection.request(.getObjectInfo, parameters: [handle])
            guard verifyResponse.isOK, let stored = try? MTPObjectInfo(verifyPayload) else {
                return PhoneObject(handle: handle, storageID: storage, parent: parent, info: info, datesAreUTC: datesAreUTC)
            }
            guard stored.size == UInt32(size) else {
                throw MTPError.sizeMismatch(expected: size, received: UInt64(stored.size))
            }
            return PhoneObject(handle: handle, storageID: stored.storageID, parent: Self.localParent(stored.parent), info: stored, datesAreUTC: datesAreUTC)
        }
        listingCache = [:]
        self.log.debug("mtp", "Uploaded \(object.name) (\(size) bytes)")
        return object
    }

    @discardableResult
    public func createFolder(
        named name: String,
        in parent: UInt32 = PhoneObject.root,
        storage: UInt32 = PhoneStorage.primary
    ) async throws -> PhoneObject {
        let storage = try await resolvedStorage(storage)
        let datesAreUTC = quirks.datesAreUTC
        let object: PhoneObject = try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            let now = Date()
            let info = MTPObjectInfo(
                storageID: storage,
                format: MTPObjectFormat.association.rawValue,
                size: 0,
                parent: Self.wireParent(parent),
                filename: PhoneName.sanitized(name),
                created: now,
                modified: now
            )
            // A folder is complete after SendObjectInfo; no SendObject follows.
            let response = try connection.perform(.sendObjectInfo, parameters: [storage, Self.wireParent(parent)], sending: info.encoded())
            try connection.check(response, operation: .sendObjectInfo)
            let handle = response.parameters.count >= 3 ? response.parameters[2] : 0
            var stored = info
            stored.parent = Self.localParent(response.parameters.count >= 2 ? response.parameters[1] : parent)
            return PhoneObject(handle: handle, storageID: storage, parent: stored.parent, info: stored, datesAreUTC: datesAreUTC)
        }
        listingCache = [:]
        return object
    }

    /// Finds a folder from its path, creating the levels that are missing. For a folder the app
    /// uploads into, such as "Download/MacMTP", which needn't exist beforehand.
    @discardableResult
    public func ensureFolder(atPath path: String, storage: UInt32 = PhoneStorage.primary) async throws -> PhoneObject {
        let storage = try await resolvedStorage(storage)
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return PhoneObject.rootObject(storage: storage) }
        var parent = PhoneObject.root
        for component in components {
            let name = PhoneName.sanitized(component)
            let children = try await list(storage: storage, parent: parent)
            if let existing = children.first(where: { $0.isDirectory && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                parent = existing.handle
                continue
            }
            let created = try await createFolder(named: name, in: parent, storage: storage)
            guard created.handle != PhoneObject.root else {
                throw MTPError.writeFailed("the phone didn't say where the new folder is")
            }
            parent = created.handle
        }
        return try await objectInfo(handle: parent)
    }

    public func delete(_ object: PhoneObject) async throws {
        try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            let response = try connection.perform(.deleteObject, parameters: [object.handle, UInt32(object.info.format)])
            try connection.check(response, operation: .deleteObject)
        }
        listingCache = [:]
    }

    /// Renames a file or folder in place.
    @discardableResult
    public func rename(_ object: PhoneObject, to newName: String) async throws -> PhoneObject {
        let name = PhoneName.sanitized(newName)
        try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            var writer = MTPByteWriter()
            writer.append(string: name)
            let response = try connection.perform(
                .setObjectPropValue,
                parameters: [object.handle, UInt32(MTPPropertyCode.filename.rawValue)],
                sending: Data(writer.bytes)
            )
            try connection.check(response, operation: .setObjectPropValue)
        }
        listingCache = [:]
        var info = object.info
        info.filename = name
        return PhoneObject(handle: object.handle, storageID: object.storageID, parent: object.parent, info: info, datesAreUTC: quirks.datesAreUTC)
    }

    /// Moves a file or folder to another folder, on the same storage.
    @discardableResult
    public func move(_ object: PhoneObject, toParent newParent: UInt32) async throws -> PhoneObject {
        guard object.parent != newParent else { return object }
        try await run { connection, cancellation in
            guard !cancellation.isSet else { throw MTPError.cancelled }
            // MoveObject is the one operation where Android spells the root as 0.
            let response = try connection.perform(.moveObject, parameters: [object.handle, object.storageID, newParent])
            try connection.check(response, operation: .moveObject)
        }
        listingCache = [:]
        var info = object.info
        info.parent = newParent
        return PhoneObject(handle: object.handle, storageID: object.storageID, parent: newParent, info: info, datesAreUTC: quirks.datesAreUTC)
    }

    // MARK: Internals

    /// How a parent folder is spelled in a request. Android reads 0xFFFFFFFF as the root of a
    /// storage, and treats a plain 0 as "no folder in particular" (or refuses it outright).
    private static func wireParent(_ parent: UInt32) -> UInt32 {
        parent == PhoneObject.root ? UInt32.max : parent
    }

    /// Back to the spelling used inside the app, where the root is `PhoneObject.root`.
    private static func localParent(_ parent: UInt32) -> UInt32 {
        parent == UInt32.max ? PhoneObject.root : parent
    }

    /// Runs `body` on the session thread, one call at a time, and re-enumerates the phone when a
    /// failure leaves the connection unusable.
    private func run<T>(_ body: @escaping (MTPConnection, Cancellation) throws -> T) async throws -> T {
        guard isOpen else { throw MTPError.notConnected }
        let cancellation = Cancellation()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                    queue.async {
                        continuation.resume(with: Result { try body(self.connection, cancellation) })
                    }
                }
            } onCancel: {
                cancellation.set()
            }
        } catch {
            if error.isFatalForSession { await reset() }
            throw error
        }
    }
}

extension Error {
    /// Whether the session can't be used again until the phone reconnects.
    var isFatalForSession: Bool {
        if let error = self as? MTPError { return error.isFatal }
        if let error = self as? MTPTransportError { return error.isFatal }
        return false
    }
}
