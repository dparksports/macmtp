import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Switches that make the simulated phone behave like different families of real phones.
public struct SimulatedPhoneBehavior: Sendable {
    public var supportsPartialObject = true
    public var supportsThumbnails = true
    public var supportsRename = true
    public var supportsMove = true
    /// Time the phone pauses between chunks it sends, to make a transfer slow enough to interrupt.
    public var sendDelay: TimeInterval = 0

    public init() {}
}

/// The virtual USB cable between the Mac-side transport and the responder.
///
/// The phone → Mac side is a queue of packets so that short and empty packets end a USB transfer
/// the way they do on a real bus, which the engine relies on.
final class SimulatedLink {
    static let packetSize = 512

    let condition = NSCondition()
    private var toHost: [[UInt8]] = []            // bulk-in packets waiting for the Mac
    private var sendTail: [UInt8] = []            // bytes of the transfer in progress that aren't a whole packet
    private var transferBytes = 0                 // bytes handed to `send` for the transfer in progress
    private var toDevice: [UInt8] = []            // bulk-out bytes waiting for the phone
    private var events: [[UInt8]] = []
    private var eventsBroken = false
    private(set) var isUnplugged = false
    private var closed = false
    private var abortRequested = false
    private var bulkReaders = 0

    // MARK: Mac side

    func hostRead(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        return try readPackets(bulk: true, into: buffer, timeout: timeout)
    }

    func hostReadEvent(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        condition.lock()
        defer { condition.unlock() }
        return try readPackets(bulk: false, into: buffer, timeout: timeout)
    }

    /// Makes the event pipe unusable for good, as some phones' are, and wakes whoever is reading.
    func breakEvents() {
        condition.lock()
        eventsBroken = true
        condition.broadcast()
        condition.unlock()
    }

    /// Returns the packets at the head of the pipe's queue, up to and including the first short
    /// one. Must be called with the condition held.
    ///
    /// The queue is reached through a `bulk` flag rather than an `inout` argument: passing a
    /// property `inout` here once broke under optimisation — the optimised build lost track of
    /// which access was which and either aborted on an exclusivity conflict or never saw the
    /// phone's reply. Reaching the property directly keeps every access where the compiler
    /// expects it.
    private func readPackets(
        bulk: Bool,
        into buffer: UnsafeMutableRawBufferPointer,
        timeout: TimeInterval
    ) throws -> Int {
        if bulk { bulkReaders += 1 }
        defer { if bulk { bulkReaders -= 1 } }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if abortRequested, bulk {
                abortRequested = false
                throw MTPTransportError.aborted
            }
            if eventsBroken, !bulk { throw MTPTransportError.stalled }
            if isUnplugged { throw MTPTransportError.disconnected }
            if closed { throw MTPTransportError.closed }
            var queue = bulk ? toHost : events
            if !queue.isEmpty {
                var count = 0
                while let packet = queue.first, count + packet.count <= buffer.count || count == 0 {
                    queue.removeFirst()
                    for (index, byte) in packet.enumerated() { buffer[count + index] = byte }
                    count += packet.count
                    if packet.count < Self.packetSize { break }    // a short or empty packet ends the USB transfer
                }
                if bulk { toHost = queue } else { events = queue }
                return count
            }
            if !condition.wait(until: deadline) { throw MTPTransportError.timeout }
        }
    }

    func hostWrite(_ bytes: [UInt8]) throws {
        condition.lock()
        defer { condition.unlock() }
        guard !isUnplugged, !closed else { throw MTPTransportError.disconnected }
        toDevice.append(contentsOf: bytes)
        condition.broadcast()
    }

    func hostAbort() {
        condition.lock()
        defer { condition.unlock() }
        if bulkReaders > 0 {
            abortRequested = true
            condition.broadcast()
        }
    }

    func hostClose() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    func unplug() {
        condition.lock()
        isUnplugged = true
        condition.broadcast()
        condition.unlock()
    }

    // MARK: Phone side

    /// Appends bytes to the transfer in progress. Only whole packets are delivered until `endTransfer`.
    func send(_ bytes: [UInt8]) {
        condition.lock()
        defer { condition.unlock() }
        guard !isUnplugged else { return }
        transferBytes += bytes.count
        sendTail.append(contentsOf: bytes)
        while sendTail.count >= Self.packetSize {
            toHost.append(Array(sendTail.prefix(Self.packetSize)))
            sendTail.removeFirst(Self.packetSize)
        }
        condition.broadcast()
    }

    /// Finishes the transfer in progress. One that ends on a packet boundary is closed by an empty packet.
    func endTransfer() {
        condition.lock()
        defer { condition.unlock() }
        guard !isUnplugged else { return }
        if !sendTail.isEmpty {
            toHost.append(sendTail)
            sendTail = []
        } else if transferBytes > 0, transferBytes % Self.packetSize == 0 {
            toHost.append([])
        }
        transferBytes = 0
        condition.broadcast()
    }

    func sendEvent(code: UInt16, parameter: UInt32) {
        var writer = MTPByteWriter()
        writer.append(UInt32(16))
        writer.append(MTPContainerType.event.rawValue)
        writer.append(code)
        writer.append(UInt32(0))
        writer.append(parameter)
        condition.lock()
        defer { condition.unlock() }
        guard !isUnplugged else { return }
        events.append(writer.bytes)
        condition.broadcast()
    }

    var isPluggedIn: Bool {
        condition.lock()
        defer { condition.unlock() }
        return !isUnplugged && !closed
    }

    /// Blocks until bytes are available. Returns nil once unplugged or the Mac closed its end.
    func receive(maximum: Int) -> [UInt8]? {
        condition.lock()
        defer { condition.unlock() }
        while toDevice.isEmpty {
            if isUnplugged || closed { return nil }
            condition.wait()
        }
        let count = min(maximum, toDevice.count)
        let chunk = Array(toDevice.prefix(count))
        toDevice.removeFirst(count)
        return chunk
    }

    func receive(exactly count: Int) -> [UInt8]? {
        var buffer: [UInt8] = []
        while buffer.count < count {
            guard let chunk = receive(maximum: count - buffer.count), !chunk.isEmpty else { return nil }
            buffer += chunk
        }
        return buffer
    }
}

/// The Mac end of the cable to a `SimulatedPhone`.
public final class SimulatedPhoneTransport: MTPTransport, @unchecked Sendable {
    public let maxPacketSize = SimulatedLink.packetSize
    private let link: SimulatedLink
    private let phone: SimulatedPhone

    fileprivate init(link: SimulatedLink, phone: SimulatedPhone) {
        self.link = link
        self.phone = phone
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        try link.hostRead(into: buffer, timeout: timeout)
    }

    public func write(_ buffer: UnsafeRawBufferPointer, timeout: TimeInterval) throws {
        try link.hostWrite(Array(buffer))
    }

    public func readEvent(into buffer: UnsafeMutableRawBufferPointer, timeout: TimeInterval) throws -> Int {
        try link.hostReadEvent(into: buffer, timeout: timeout)
    }

    public func abort() {
        link.hostAbort()
    }

    /// Unplugs the cable. Call `SimulatedPhone.makeTransport()` again to plug it back in.
    public func resetDevice() {
        phone.unplug()
    }

    public func close() {
        link.hostClose()
    }
}

/// An in-memory Android-style MTP responder with a virtual USB cable.
///
/// `makeTransport()` returns the Mac side of the cable. Files survive `unplug()`, so plugging
/// back in behaves the way it does with a real phone.
public final class SimulatedPhone: @unchecked Sendable {
    /// The ID a simulated phone shares unless its `sharedStorageID` is changed.
    ///
    /// Android gives each storage an ID whose high half is random at boot and whose low half
    /// counts from one, so nothing may assume a particular value. The first real phone tried
    /// sent this shape, and the engine's guess of 1 was refused.
    public static let storageID: UInt32 = 0x5A34_0001
    public static let model = "Pixel 9 (simulated)"

    private static let capacity: UInt64 = 128 << 30

    /// Guards the file tree, the session state and `behavior`.
    private let state = NSCondition()
    private var storedBehavior = SimulatedPhoneBehavior()
    private var link: SimulatedLink?
    private var nodes: [UInt32: Node] = [:]
    private var nextHandle: UInt32 = 1
    private var sessionOpen = false
    private var sessionID: UInt32 = 0
    private var pendingUpload: PendingUpload?
    /// Refusals to hand back instead of handling requests, in the order they were planted.
    private var failures: [PlantedFailure] = []
    /// Nil while the phone would tell a computer it has no storage, as phones do while locked.
    private var storedSharedStorageID: UInt32? = SimulatedPhone.storageID
    private var pendingStrayResponse = false
    private var pendingLeftoverData = false
    private var staleSessionRequested = false

    private final class Node {
        let handle: UInt32
        var name: String
        let isDirectory: Bool
        var data: Data
        var format: UInt16
        var parent: UInt32
        let created: Date
        var modified: Date
        var width: UInt32 = 0
        var height: UInt32 = 0

        init(handle: UInt32, name: String, isDirectory: Bool, data: Data, format: UInt16, parent: UInt32, created: Date) {
            self.handle = handle
            self.name = name
            self.isDirectory = isDirectory
            self.data = data
            self.format = format
            self.parent = parent
            self.created = created
            self.modified = created
        }
    }

    private struct PlantedFailure {
        let code: UInt16
        /// The operation code it applies to, or nil for any request.
        let operation: UInt16?
    }

    private struct PendingUpload {
        let handle: UInt32
        let format: UInt16
    }

    private struct Request {
        let type: UInt16
        let code: UInt16
        let transactionID: UInt32
        let parameters: [UInt32]
    }

    private enum Outcome {
        case response(code: UInt16, parameters: [UInt32])
        case data(_ payload: Data, code: UInt16, parameters: [UInt32])
        /// A file, streamed with the behavior's send delay.
        case file(handle: UInt32, code: UInt16)
        case nothing
    }

    private static let ok = MTPResponseCode.ok.rawValue
    private static let unsupported = MTPResponseCode.operationNotSupported.rawValue
    private static let invalidParameter = MTPResponseCode.invalidParameter.rawValue
    private static let invalidHandle = MTPResponseCode.invalidObjectHandle.rawValue

    static let thumbnail: Data = SimulatedMedia.image(as: .jpeg, width: 32, height: 32, hue: 0.6, taken: Date(timeIntervalSince1970: 0))

    public var behavior: SimulatedPhoneBehavior {
        get {
            state.lock()
            defer { state.unlock() }
            return storedBehavior
        }
        set {
            state.lock()
            storedBehavior = newValue
            state.unlock()
        }
    }

    public init(includeSampleContent: Bool = true) {
        if includeSampleContent {
            installSampleContent()
        }
    }

    // MARK: Cable

    /// The storage this phone shares, or nil while it tells computers it has none.
    public var sharedStorageID: UInt32? {
        get {
            state.lock()
            defer { state.unlock() }
            return storedSharedStorageID
        }
        set {
            state.lock()
            storedSharedStorageID = newValue
            state.unlock()
        }
    }

    /// Makes the event pipe unusable, as it is on some phones. Files can still be read; changes
    /// just aren't announced.
    public func breakEventPipe() {
        state.lock()
        link?.breakEvents()
        state.unlock()
    }

    /// The ID to quote in a reply. Only read with `state` held; 0 when there's no storage.
    private var currentStorageID: UInt32 { storedSharedStorageID ?? 0 }

    private var storageIDs: [UInt32] { storedSharedStorageID.map { [$0] } ?? [] }

    /// Plugs the cable in and returns the Mac end of it.
    public func makeTransport() -> SimulatedPhoneTransport {
        let link = SimulatedLink()
        state.lock()
        self.link = link
        sessionOpen = staleSessionRequested
        staleSessionRequested = false
        pendingUpload = nil
        state.unlock()
        let thread = Thread { [weak self] in
            self?.responderLoop(link)
        }
        thread.name = "macmtp.simulated-phone"
        thread.start()
        return SimulatedPhoneTransport(link: link, phone: self)
    }

    /// Unplugs the cable, as if the person pulled it out.
    public func unplug() {
        state.lock()
        let link = self.link
        self.link = nil
        sessionOpen = false
        pendingUpload = nil
        state.unlock()
        link?.unplug()
    }

    // MARK: Content, for tests and the demo

    /// Adds a file at a path like "DCIM/Camera/IMG_0001.jpg", creating folders as needed.
    ///
    /// With `announcing`, the phone reports it as a new object the way its media scanner does when
    /// an app on the phone saves a file. Changes made through the session are never echoed back.
    @discardableResult
    public func addFile(
        atPath path: String,
        data: Data,
        format: UInt16? = nil,
        modified: Date = Date(),
        announcing: Bool = false
    ) -> UInt32 {
        state.lock()
        defer { state.unlock() }
        var createdFolders: [UInt32] = []
        var parent = PhoneObject.root
        let components = path.split(separator: "/").map(String.init)
        for folder in components.dropLast() {
            if let existing = nodes.values.first(where: { $0.parent == parent && $0.name == folder && $0.isDirectory }) {
                parent = existing.handle
            } else {
                parent = insert(name: folder, isDirectory: true, data: Data(), format: MTPObjectFormat.association.rawValue, parent: parent, created: modified)
                createdFolders.append(parent)
            }
        }
        let name = components.last ?? "file"
        let code = format ?? MTPObjectFormat.uploadCode(forFileName: name)
        let handle = insert(name: name, isDirectory: false, data: data, format: code, parent: parent, created: modified)
        if announcing {
            for folder in createdFolders { link?.sendEvent(code: MTPEventCode.objectAdded.rawValue, parameter: folder) }
            link?.sendEvent(code: MTPEventCode.objectAdded.rawValue, parameter: handle)
        }
        return handle
    }

    /// Replaces a file's contents, as an app on the phone would, and reports that it changed.
    public func replaceFile(atPath path: String, with data: Data, modified: Date = Date()) {
        state.lock()
        defer { state.unlock() }
        guard let node = node(atPath: path), !node.isDirectory else { return }
        node.data = data
        node.modified = modified
        Self.measure(node)
        link?.sendEvent(code: MTPEventCode.objectInfoChanged.rawValue, parameter: node.handle)
    }

    /// Removes a file or folder, as an app on the phone would, and reports what went away.
    public func removeFile(atPath path: String) {
        state.lock()
        defer { state.unlock() }
        guard let node = node(atPath: path) else { return }
        for removed in subtree(of: node.handle) {
            nodes[removed] = nil
            link?.sendEvent(code: MTPEventCode.objectRemoved.rawValue, parameter: removed)
        }
    }

    public func data(atPath path: String) -> Data? {
        state.lock()
        defer { state.unlock() }
        return node(atPath: path)?.data
    }

    public func contains(path: String) -> Bool {
        state.lock()
        defer { state.unlock() }
        return node(atPath: path) != nil
    }

    public var objectCount: Int {
        state.lock()
        defer { state.unlock() }
        return nodes.count
    }

    /// Makes the next `count` requests fail with `code`, whatever they are.
    public func failNextRequests(_ count: Int = 1, with code: UInt16) {
        state.lock()
        failures.append(contentsOf: repeatElement(PlantedFailure(code: code, operation: nil), count: count))
        state.unlock()
    }

    /// Makes the next `count` requests for one operation fail with `code`; everything else is
    /// handled normally in the meantime.
    public func failNextRequests(of operation: MTPOperation, count: Int = 1, with code: UInt16) {
        state.lock()
        failures.append(contentsOf: repeatElement(PlantedFailure(code: code, operation: operation.rawValue), count: count))
        state.unlock()
    }

    /// Cancels refusals planted with `failNextRequests` that no request has collected yet.
    public func clearPlantedFailures() {
        state.lock()
        failures.removeAll()
        state.unlock()
    }

    /// Makes the phone answer the next request with a stale reply first, from a transaction the
    /// Mac no longer waits for.
    public func sendStaleResponseBeforeNextRequest() {
        state.lock()
        pendingStrayResponse = true
        state.unlock()
    }

    /// Makes the phone send leftover data from an earlier transaction before answering the next request.
    public func sendLeftoverDataBeforeNextRequest() {
        state.lock()
        pendingLeftoverData = true
        state.unlock()
    }

    /// Makes the next connection find a session already open, as after an app crashed mid-transfer.
    public func leaveSessionOpenForNextConnection() {
        state.lock()
        staleSessionRequested = true
        state.unlock()
    }

    private func installSampleContent() {
        let base = Date(timeIntervalSince1970: 1_767_225_600)    // 2026-01-01 00:00:00 UTC
        var index = 1
        for (day, hue) in [CGFloat(0.02), 0.08, 0.14, 0.33, 0.45, 0.55, 0.62, 0.72, 0.85, 0.95].enumerated() {
            let offset = day * 86_400 + 9 * 3_600 + index * 47
            let taken = base.addingTimeInterval(TimeInterval(offset))
            let jpeg = SimulatedMedia.image(as: .jpeg, width: 320, height: 240, hue: hue, taken: taken)
            let name = String(format: "IMG_%04d.jpg", index)
            addFile(atPath: "DCIM/Camera/\(name)", data: jpeg, format: MTPObjectFormat.exifJPEG.rawValue, modified: taken)
            index += 1
        }
        let screenshot = SimulatedMedia.image(as: .png, width: 240, height: 320, hue: 0.58, taken: base)
        addFile(atPath: "Pictures/Screenshots/Screenshot_2026-01-05-10-00-00.png", data: screenshot, format: MTPObjectFormat.png.rawValue, modified: base)
        addFile(atPath: "DCIM/Camera/VID_20260106_101500.mp4", data: SimulatedMedia.pseudoRandomBytes(count: 180_000, seed: 7), format: MTPObjectFormat.mp4Container.rawValue, modified: base)
        addFile(atPath: "Music/Track_01.mp3", data: SimulatedMedia.pseudoRandomBytes(count: 240_000, seed: 11), format: MTPObjectFormat.mp3.rawValue, modified: base)
        addFile(atPath: "Download/notes.txt", data: Data("Meeting notes\n".utf8), format: MTPObjectFormat.text.rawValue, modified: base)
        addFile(atPath: "Download/manual.pdf", data: SimulatedMedia.pseudoRandomBytes(count: 9_000, seed: 5), modified: base)
        addFile(atPath: "Download/empty.bin", data: Data(), modified: base)
        addFile(atPath: "DCIM/.thumbnails/thumb_1.jpg", data: Self.thumbnail, format: MTPObjectFormat.exifJPEG.rawValue, modified: base)
        addFile(atPath: "DCIM/100ANDRO/.pending-1234", data: Data(), modified: base)
    }

    // MARK: Responder

    private func responderLoop(_ link: SimulatedLink) {
        while let request = readRequest(on: link) {
            handle(request, on: link)
        }
    }

    private func readRequest(on link: SimulatedLink) -> Request? {
        guard let header = link.receive(exactly: 12), header.count == 12 else { return nil }
        var reader = MTPByteReader(header)
        guard let length = try? reader.uint32(), let type = try? reader.uint16(),
              let code = try? reader.uint16(), let transactionID = try? reader.uint32(), length >= 12 else { return nil }
        // A command carries at most five parameters; anything longer is treated as corrupt.
        let bodyLength = min(Int(length), 32) - 12
        var parameters: [UInt32] = []
        if bodyLength > 0 {
            guard let body = link.receive(exactly: bodyLength), body.count == bodyLength else { return nil }
            var bodyReader = MTPByteReader(body)
            parameters = (0..<(bodyLength / 4)).compactMap { _ in try? bodyReader.uint32() }
        }
        return Request(type: type, code: code, transactionID: transactionID, parameters: parameters)
    }

    /// Reads a data container the Mac sends ahead of its response.
    private func readDataContainer(on link: SimulatedLink) -> Data? {
        var buffer: [UInt8] = []
        while buffer.count < 12 {
            guard let chunk = link.receive(maximum: 16 * 1024 - buffer.count), !chunk.isEmpty else { return nil }
            buffer += chunk
        }
        var reader = MTPByteReader(buffer)
        let length = (try? reader.uint32()) ?? 12
        let total = length == 0xFFFFFFFF ? buffer.count : min(Int(length), 8 << 30)
        while buffer.count < total {
            guard let chunk = link.receive(exactly: min(total - buffer.count, 1 << 20)), !chunk.isEmpty else { return nil }
            buffer += chunk
        }
        return Data(buffer[12..<min(total, buffer.count)])
    }

    private func handle(_ request: Request, on link: SimulatedLink) {
        guard request.type == MTPContainerType.command.rawValue else { return }
        emitLeftoversIfRequested(request, on: link)
        let operation = MTPOperation(rawValue: request.code)
        var incoming: Data?
        if operation == .sendObjectInfo || operation == .sendObject || operation == .setObjectPropValue {
            guard let container = readDataContainer(on: link) else { return }
            incoming = container
        }
        switch dispatch(request, operation: operation, incoming: incoming) {
        case .nothing:
            break
        case .response(let code, let parameters):
            respond(code, parameters, to: request, on: link)
        case .data(let payload, let code, let parameters):
            link.send(header(type: .data, code: request.code, transactionID: request.transactionID, length: UInt32(12 + payload.count)))
            link.send([UInt8](payload))
            link.endTransfer()
            respond(code, parameters, to: request, on: link)
        case .file(let handle, let code):
            streamFile(handle, request: request, on: link)
            respond(code, [], to: request, on: link)
        }
    }

    private func header(type: MTPContainerType, code: UInt16, transactionID: UInt32, length: UInt32) -> [UInt8] {
        var writer = MTPByteWriter()
        writer.append(length)
        writer.append(type.rawValue)
        writer.append(code)
        writer.append(transactionID)
        return writer.bytes
    }

    /// Fault injection for tests: sends a reply that belongs to no live transaction before
    /// answering the next request, as a phone with an interrupted transaction would.
    private func emitLeftoversIfRequested(_ request: Request, on link: SimulatedLink) {
        state.lock()
        let strayResponse = pendingStrayResponse
        let leftoverData = pendingLeftoverData
        pendingStrayResponse = false
        pendingLeftoverData = false
        state.unlock()
        let strayTransaction = request.transactionID &+ 0x7FFF_0000
        if strayResponse {
            link.send(header(type: .response, code: Self.ok, transactionID: strayTransaction, length: 12))
            link.endTransfer()
        }
        if leftoverData {
            link.send(header(type: .data, code: request.code, transactionID: strayTransaction, length: 32))
            link.send([UInt8](repeating: 0xAB, count: 20))
            link.endTransfer()
        }
    }

    private func respond(_ code: UInt16, _ parameters: [UInt32], to request: Request, on link: SimulatedLink) {
        var writer = MTPByteWriter()
        writer.append(bytes: header(type: .response, code: code, transactionID: request.transactionID, length: UInt32(12 + 4 * parameters.count)))
        for parameter in parameters { writer.append(parameter) }
        link.send(writer.bytes)
        link.endTransfer()
    }

    private func streamFile(_ handle: UInt32, request: Request, on link: SimulatedLink) {
        state.lock()
        let data = nodes[handle]?.data ?? Data()
        let delay = storedBehavior.sendDelay
        state.unlock()
        link.send(header(type: .data, code: request.code, transactionID: request.transactionID, length: UInt32(12 + data.count)))
        let bytes = [UInt8](data)
        var offset = 0
        let chunkSize = 64 * 1024
        while offset < bytes.count {
            guard link.isPluggedIn else { return }
            let end = min(offset + chunkSize, bytes.count)
            link.send(Array(bytes[offset..<end]))
            offset = end
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        }
        link.endTransfer()
    }

    // MARK: Operations (all called with `state` held)

    private func dispatch(_ request: Request, operation: MTPOperation?, incoming: Data?) -> Outcome {
        state.lock()
        defer { state.unlock() }
        if let index = failures.firstIndex(where: { $0.operation == nil || $0.operation == request.code }) {
            return .response(code: failures.remove(at: index).code, parameters: [])
        }
        guard let operation else { return .response(code: Self.unsupported, parameters: []) }

        switch operation {
        case .getDeviceInfo:
            return .data(deviceInfoDataset(), code: Self.ok, parameters: [])
        case .openSession:
            guard request.parameters.count >= 1 else { return .response(code: Self.invalidParameter, parameters: []) }
            if sessionOpen { return .response(code: MTPResponseCode.sessionAlreadyOpen.rawValue, parameters: [sessionID]) }
            sessionID = request.parameters[0]
            sessionOpen = true
            return .response(code: Self.ok, parameters: [])
        case .closeSession:
            sessionOpen = false
            sessionID = 0
            return .response(code: Self.ok, parameters: [])
        default:
            break
        }
        // Everything after this point needs an open session.
        guard sessionOpen else { return .response(code: MTPResponseCode.sessionNotOpen.rawValue, parameters: []) }
        let parameters = request.parameters

        switch operation {
        case .getStorageIDs:
            var writer = MTPByteWriter()
            writer.append(uint32s: storageIDs)
            return .data(Data(writer.bytes), code: Self.ok, parameters: [])
        case .getStorageInfo:
            guard storedSharedStorageID != nil, parameters.first == currentStorageID else {
                return .response(code: MTPResponseCode.invalidStorageID.rawValue, parameters: [])
            }
            return .data(storageInfoDataset(), code: Self.ok, parameters: [])
        case .getObjectHandles:
            guard parameters.count >= 3 else { return .response(code: Self.invalidParameter, parameters: []) }
            let storageFilter = parameters[0]
            let formatFilter = UInt16(truncatingIfNeeded: parameters[1])
            let parentFilter = parameters[2]
            guard storageFilter == 0xFFFFFFFF || storageFilter == currentStorageID else {
                return .response(code: MTPResponseCode.invalidStorageID.rawValue, parameters: [])
            }
            var handles: [UInt32] = []
            for node in nodes.values {
                let matchesFormat = formatFilter == 0 || node.format == formatFilter
                let matchesParent: Bool
                if parentFilter == 0 {
                    matchesParent = true
                } else if parentFilter == 0xFFFFFFFF {
                    matchesParent = node.parent == 0
                } else {
                    matchesParent = node.parent == parentFilter
                }
                if matchesFormat && matchesParent { handles.append(node.handle) }
            }
            handles.sort()
            var writer = MTPByteWriter()
            writer.append(uint32s: handles)
            return .data(Data(writer.bytes), code: Self.ok, parameters: [])
        case .getObjectInfo:
            guard let handle = parameters.first, let node = nodes[handle] else { return .response(code: Self.invalidHandle, parameters: []) }
            return .data(objectInfo(node).encoded(), code: Self.ok, parameters: [])
        case .getObject:
            guard let handle = parameters.first, let node = nodes[handle] else { return .response(code: Self.invalidHandle, parameters: []) }
            return node.isDirectory ? .data(Data(), code: Self.ok, parameters: []) : .file(handle: handle, code: Self.ok)
        case .getThumb:
            guard storedBehavior.supportsThumbnails, let handle = parameters.first, let node = nodes[handle],
                  node.format == MTPObjectFormat.exifJPEG.rawValue || node.format == MTPObjectFormat.png.rawValue else {
                return .response(code: MTPResponseCode.generalError.rawValue, parameters: [])
            }
            return .data(Self.thumbnail, code: Self.ok, parameters: [])
        case .getPartialObject:
            guard storedBehavior.supportsPartialObject else { return .response(code: Self.unsupported, parameters: []) }
            guard parameters.count >= 3 else { return .response(code: Self.invalidParameter, parameters: []) }
            guard let handle = parameters.first, let node = nodes[handle] else { return .response(code: Self.invalidHandle, parameters: []) }
            let start = Int(min(UInt64(parameters[1]), UInt64(node.data.count)))
            let end = min(start + Int(parameters[2]), node.data.count)
            return .data(node.data.subdata(in: start..<end), code: Self.ok, parameters: [UInt32(end - start)])
        case .sendObjectInfo:
            return sendObjectInfo(parameters: parameters, incoming: incoming)
        case .sendObject:
            guard let pending = pendingUpload else { return .response(code: MTPResponseCode.noValidObjectInfo.rawValue, parameters: []) }
            pendingUpload = nil
            if let node = nodes[pending.handle] {
                node.data = incoming ?? Data()
                Self.measure(node)
            }
            return .response(code: Self.ok, parameters: [])
        case .deleteObject:
            guard let handle = parameters.first, nodes[handle] != nil else { return .response(code: Self.invalidHandle, parameters: []) }
            for removed in subtree(of: handle) {
                nodes[removed] = nil
            }
            return .response(code: Self.ok, parameters: [])
        case .moveObject:
            guard storedBehavior.supportsMove else { return .response(code: Self.unsupported, parameters: []) }
            guard parameters.count >= 3, let node = nodes[parameters[0]] else { return .response(code: Self.invalidHandle, parameters: []) }
            let newParent = parameters[2] == 0 ? 0 : parameters[2]
            guard newParent == 0 || nodes[newParent]?.isDirectory == true else {
                return .response(code: MTPResponseCode.invalidParentObject.rawValue, parameters: [])
            }
            guard !nodes.values.contains(where: { $0.handle != node.handle && $0.parent == newParent && $0.name == node.name }) else {
                return .response(code: MTPResponseCode.generalError.rawValue, parameters: [])
            }
            node.parent = newParent
            return .response(code: Self.ok, parameters: [])
        case .copyObject:
            guard parameters.count >= 3, let source = nodes[parameters[0]], !source.isDirectory else {
                return .response(code: Self.invalidHandle, parameters: [])
            }
            let copy = insert(name: source.name, isDirectory: false, data: source.data, format: source.format, parent: parameters[2], created: source.created)
            return .response(code: Self.ok, parameters: [copy])
        case .setObjectPropValue:
            return setObjectProperty(parameters: parameters, incoming: incoming)
        case .getObjectPropValue:
            return getObjectProperty(parameters: parameters)
        case .getDeviceInfo, .openSession, .closeSession:
            return .response(code: Self.ok, parameters: [])
        }
    }

    private func sendObjectInfo(parameters: [UInt32], incoming: Data?) -> Outcome {
        guard parameters.count >= 2, parameters[0] == currentStorageID else {
            return .response(code: MTPResponseCode.invalidStorageID.rawValue, parameters: [])
        }
        let parent: UInt32
        if parameters[1] == 0xFFFFFFFF {
            parent = 0
        } else if nodes[parameters[1]]?.isDirectory == true {
            parent = parameters[1]
        } else {
            return .response(code: MTPResponseCode.invalidParentObject.rawValue, parameters: [])
        }
        guard let incoming, let info = try? MTPObjectInfo(incoming), !info.filename.isEmpty else {
            return .response(code: MTPResponseCode.noValidObjectInfo.rawValue, parameters: [])
        }
        guard !info.filename.contains("/"), info.filename != ".", info.filename != ".." else {
            return .response(code: Self.invalidParameter, parameters: [])
        }
        guard usedSpace() + UInt64(info.size) <= Self.capacity else {
            return .response(code: MTPResponseCode.storeFull.rawValue, parameters: [])
        }
        guard !nodes.values.contains(where: { $0.parent == parent && $0.name == info.filename }) else {
            return .response(code: MTPResponseCode.generalError.rawValue, parameters: [])
        }
        let isFolder = info.format == MTPObjectFormat.association.rawValue
        let handle = insert(name: info.filename, isDirectory: isFolder, data: Data(), format: info.format, parent: parent, created: Date())
        // A folder is complete once its info is accepted; a file's contents follow in SendObject.
        // Either way the phone sends no event: the Mac made this change and already knows.
        if !isFolder {
            pendingUpload = PendingUpload(handle: handle, format: info.format)
        }
        return .response(code: Self.ok, parameters: [currentStorageID, parent, handle])
    }

    private func setObjectProperty(parameters: [UInt32], incoming: Data?) -> Outcome {
        guard storedBehavior.supportsRename else { return .response(code: Self.unsupported, parameters: []) }
        guard parameters.count >= 2, parameters[1] == UInt32(MTPPropertyCode.filename.rawValue) else {
            return .response(code: 0xA80A, parameters: [])    // ObjectPropNotSupported
        }
        guard let node = nodes[parameters[0]] else { return .response(code: Self.invalidHandle, parameters: []) }
        var reader = MTPByteReader(incoming ?? Data())
        guard let name = try? reader.string(), !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            return .response(code: 0xA803, parameters: [])    // ObjectPropValueNotSupported
        }
        guard !nodes.values.contains(where: { $0.handle != node.handle && $0.parent == node.parent && $0.name == name }) else {
            return .response(code: MTPResponseCode.generalError.rawValue, parameters: [])
        }
        node.name = name
        return .response(code: Self.ok, parameters: [])
    }

    private func getObjectProperty(parameters: [UInt32]) -> Outcome {
        guard parameters.count >= 2, let node = nodes[parameters[0]] else { return .response(code: Self.invalidHandle, parameters: []) }
        var writer = MTPByteWriter()
        switch parameters[1] {
        case UInt32(MTPPropertyCode.filename.rawValue):
            writer.append(string: node.name)
        case UInt32(MTPPropertyCode.objectSize.rawValue):
            writer.append(UInt32(min(node.data.count, Int(MTPObjectInfo.unknownSize))))
        case UInt32(MTPPropertyCode.objectFormat.rawValue):
            writer.append(node.format)
        case UInt32(MTPPropertyCode.storageID.rawValue), UInt32(MTPPropertyCode.parentObject.rawValue):
            writer.append(parameters[1] == UInt32(MTPPropertyCode.storageID.rawValue) ? currentStorageID : node.parent)
        default:
            return .response(code: 0xA80A, parameters: [])
        }
        return .data(Data(writer.bytes), code: Self.ok, parameters: [])
    }

    // MARK: File tree (all called with `state` held)

    /// Removes a node and everything inside it, returning the removed handles.
    private func subtree(of handle: UInt32) -> [UInt32] {
        var removed: [UInt32] = []
        var queue = [handle]
        while let current = queue.popLast() {
            removed.append(current)
            queue.append(contentsOf: nodes.values.filter { $0.parent == current && $0.handle != current }.map(\.handle))
        }
        return removed
    }

    @discardableResult
    private func insert(name: String, isDirectory: Bool, data: Data, format: UInt16, parent: UInt32, created: Date) -> UInt32 {
        let handle = nextHandle
        nextHandle += 1
        let node = Node(handle: handle, name: name, isDirectory: isDirectory, data: data, format: format, parent: parent, created: created)
        if !isDirectory { Self.measure(node) }
        nodes[handle] = node
        return handle
    }

    /// Fills in an image's pixel dimensions, as the phone's media scanner does once a file lands.
    private static func measure(_ node: Node) {
        guard MTPObjectFormat.kind(of: node.format, fileName: node.name) == .image,
              let source = CGImageSourceCreateWithData(node.data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.uint32Value,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.uint32Value else { return }
        node.width = width
        node.height = height
    }

    private func node(atPath path: String) -> Node? {
        var parent = PhoneObject.root
        var found: Node?
        for component in path.split(separator: "/").map(String.init) {
            found = nodes.values.first { $0.parent == parent && $0.name == component }
            guard let current = found else { return nil }
            parent = current.handle
        }
        return found
    }

    private func usedSpace() -> UInt64 {
        nodes.values.reduce(0) { $0 + UInt64($1.data.count) }
    }

    private func objectInfo(_ node: Node) -> MTPObjectInfo {
        var info = MTPObjectInfo(
            storageID: currentStorageID,
            format: node.format,
            size: node.isDirectory ? 0 : UInt32(min(node.data.count, Int(MTPObjectInfo.unknownSize))),
            parent: node.parent,
            filename: node.name,
            created: node.created,
            modified: node.modified
        )
        if node.isDirectory { info.associationType = 1 }
        let kind = MTPObjectFormat.kind(of: node.format, fileName: node.name)
        if kind == .image || kind == .video {
            info.imageWidth = node.width
            info.imageHeight = node.height
            info.imageBitDepth = 24
        }
        if kind == .image, storedBehavior.supportsThumbnails {
            info.thumbFormat = MTPObjectFormat.exifJPEG.rawValue
            info.thumbSize = UInt32(Self.thumbnail.count)
            info.thumbWidth = 32
            info.thumbHeight = 32
        }
        return info
    }

    private func deviceInfoDataset() -> Data {
        var operations = MTPOperation.allCases.map(\.rawValue)
        if !storedBehavior.supportsPartialObject { operations.removeAll { $0 == MTPOperation.getPartialObject.rawValue } }
        if !storedBehavior.supportsRename { operations.removeAll { $0 == MTPOperation.setObjectPropValue.rawValue } }
        if !storedBehavior.supportsMove { operations.removeAll { $0 == MTPOperation.moveObject.rawValue } }
        if !storedBehavior.supportsThumbnails { operations.removeAll { $0 == MTPOperation.getThumb.rawValue } }

        var writer = MTPByteWriter()
        writer.append(UInt16(100))      // standard version
        writer.append(UInt32(6))        // Microsoft vendor extension ID, as Android reports
        writer.append(UInt16(100))      // MTP version
        writer.append(string: "microsoft.com: 1.0; android.com: 1.0;")
        writer.append(UInt16(0))        // functional mode
        writer.append(uint16s: operations.sorted())
        writer.append(uint16s: [0x4002, 0x4003, 0x4004, 0x4005, 0x4007])    // events supported
        writer.append(uint16s: [])      // device properties supported
        writer.append(uint16s: [])      // capture formats
        writer.append(uint16s: [MTPObjectFormat.exifJPEG, .png, .mp4Container, .mp3].map(\.rawValue))
        writer.append(string: "Google")
        writer.append(string: Self.model)
        writer.append(string: "1.0")
        writer.append(string: "SIM0000PX9")
        return Data(writer.bytes)
    }

    private func storageInfoDataset() -> Data {
        var writer = MTPByteWriter()
        writer.append(UInt16(0x0004))   // storage type: removable RAM
        writer.append(UInt16(0x0002))   // file system: hierarchical
        writer.append(MTPStorageInfo.readWrite)
        writer.append(Self.capacity)
        writer.append(Self.capacity - usedSpace())
        writer.append(UInt32(1 << 30))
        writer.append(string: "Internal shared storage")
        writer.append(string: "")
        return Data(writer.bytes)
    }
}
