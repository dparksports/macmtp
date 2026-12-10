import Foundation
import os

/// Errors reported by the MTP engine. USB-level failures surface as `MTPTransportError`.
public enum MTPError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    case deviceRejected(operation: String, code: UInt16)
    case protocolFailure(String)
    case cancelled
    case lostSynchronization
    case unsupported(String)
    case sizeMismatch(expected: UInt64, received: UInt64)
    case notFound(String)
    case writeFailed(String)
    /// The phone answers but lists no storage, which it does while locked or before it's been
    /// allowed to share its files.
    case storageUnavailable

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "The phone is not connected."
        case .deviceRejected(let operation, let code):
            if let advice = MTPResponseCode(rawValue: code)?.advice { return advice }
            return "The phone turned down \(operation) (\(MTPResponseCode.name(for: code)))."
        case .protocolFailure(let detail):
            return "The phone sent something unexpected: \(detail)."
        case .cancelled:
            return "Cancelled."
        case .lostSynchronization:
            return "The phone stopped keeping step with the Mac. Reconnect it to continue."
        case .unsupported(let what):
            return "The phone can't do this: \(what)."
        case .sizeMismatch(let expected, let received):
            return "The transfer was incomplete: \(received) of \(expected) bytes arrived."
        case .notFound(let path):
            return "“\(path)” isn't on the phone."
        case .writeFailed(let detail):
            return "Couldn't write the file: \(detail)"
        case .storageUnavailable:
            return "The phone isn't sharing any storage. Unlock it, and allow access if it asks."
        }
    }

    /// Whether the session has to be reopened before anything else can be done.
    public var isFatal: Bool {
        switch self {
        case .notConnected, .lostSynchronization: return true
        default: return false
        }
    }
}

/// Thread-confined MTP initiator: one session over one transport.
///
/// Call everything from the connection's own thread, except `readEvent`, which is safe to call
/// from a second thread. Transactions are strictly one at a time, as the protocol requires.
///
/// Cancellation works by throwing from the data callback between packets. The engine then reads
/// and discards whatever the phone still sends, so both sides agree on where the next command
/// starts. That is deliberate: aborting the USB pipe can leave a phone stuck mid-transfer until
/// it is unplugged.
public final class MTPConnection: @unchecked Sendable {
    public struct Timeouts: Sendable {
        /// Waiting for the first packet after a command: the response, or the start of data.
        public var response: TimeInterval
        /// Waiting for the next packet of a data phase already in progress.
        public var data: TimeInterval
        /// Waiting for the phone to accept outgoing data.
        public var write: TimeInterval

        public init(response: TimeInterval = 30, data: TimeInterval = 15, write: TimeInterval = 15) {
            self.response = response
            self.data = data
            self.write = write
        }

        public static let standard = Timeouts()
    }

    public struct Response: Sendable, Equatable {
        public let code: UInt16
        public let parameters: [UInt32]

        public var isOK: Bool { code == MTPResponseCode.ok.rawValue }
        public var isUnsupported: Bool { code == MTPResponseCode.operationNotSupported.rawValue }
    }

    public struct Event: Sendable, Equatable {
        public let code: UInt16
        public let transactionID: UInt32
        public let parameters: [UInt32]
    }

    /// Size of each read or write of a file transfer.
    public static let readChunkSize = 1 << 20
    static let unknownLength: UInt32 = 0xFFFFFFFF

    private enum Phase {
        case none
        /// phone → Mac, delivered in chunks as they arrive
        case receive((_ chunk: UnsafeRawBufferPointer) throws -> Void)
        /// Mac → phone, a dataset small enough to keep in memory
        case send(Data)
        /// Mac → phone, streamed; `length` has to be exact
        case sendStream(length: UInt64, _ fill: (UnsafeMutableRawBufferPointer) throws -> Int)
    }

    struct Container {
        let length: UInt32
        let type: MTPContainerType
        let code: UInt16
        let transactionID: UInt32
        /// Bytes that arrived in the same USB packet after the 12-byte header.
        let payload: [UInt8]
    }

    private struct Step {
        var response: Response?
        var data: Container?
    }

    public private(set) var transactionID: UInt32 = 0
    public private(set) var sessionID: UInt32?
    public private(set) var deviceInfo: MTPDeviceInfo?
    /// False once the phone and the Mac may disagree about where a transaction ends.
    public private(set) var isInSync = true
    /// True from the moment a command goes out until its transaction has ended.
    private let inTransaction = OSAllocatedUnfairLock(initialState: false)
    /// Set when the connection is being closed behind a transaction's back.
    private let closing = OSAllocatedUnfairLock(initialState: false)

    private var isClosing: Bool { closing.withLock { $0 } }

    /// An abort only wakes a read that is pending at that instant, so every loop also looks for
    /// the flag before it starts waiting again.
    private func checkNotClosing() throws {
        if isClosing { throw MTPTransportError.aborted }
    }
    public let log: DiagnosticsLog

    private let transport: MTPTransport
    private var quirks: DeviceQuirks
    private var timeouts: Timeouts
    private let scratch: UnsafeMutableRawBufferPointer
    /// Whether GetPartialObject has proven unusable on this phone.
    private var partialReadsBroken = false

    public init(transport: MTPTransport, quirks: DeviceQuirks = .standard, log: DiagnosticsLog = .shared) {
        self.transport = transport
        self.log = log
        self.quirks = quirks
        self.timeouts = Timeouts.standard
        self.scratch = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.readChunkSize, alignment: MemoryLayout<UInt8>.alignment)
        apply(quirks)
    }

    deinit {
        scratch.deallocate()
    }

    public var maxPacketSize: Int { transport.maxPacketSize }

    /// Swaps in the quirks for the model the phone turned out to be, once it has identified
    /// itself. Only valid before the first transaction that depends on them.
    public func apply(_ quirks: DeviceQuirks) {
        self.quirks = quirks
        var timeouts = Timeouts.standard
        if let response = quirks.responseTimeout { timeouts.response = response }
        if let data = quirks.dataTimeout { timeouts.data = data }
        self.timeouts = timeouts
    }

    /// Whether a small range of a file can be fetched without downloading the whole file.
    public var supportsPartialReads: Bool {
        !quirks.noPartialObject && !partialReadsBroken && (deviceInfo?.supports(.getPartialObject) ?? false)
    }

    // MARK: Session

    public func getDeviceInfo() throws -> MTPDeviceInfo {
        let (response, payload) = try request(.getDeviceInfo)
        try check(response, operation: .getDeviceInfo)
        let info: MTPDeviceInfo
        do {
            info = try MTPDeviceInfo(payload)
        } catch {
            throw MTPError.protocolFailure("GetDeviceInfo: \(error.localizedDescription)")
        }
        deviceInfo = info
        return info
    }

    public func openSession(id: UInt32 = 1) throws {
        if deviceInfo == nil { _ = try getDeviceInfo() }
        // Transaction IDs start over with each session.
        transactionID = 0
        var response = try perform(.openSession, parameters: [id])
        if response.code == MTPResponseCode.sessionAlreadyOpen.rawValue {
            // An earlier session was left open, typically by an app that quit or crashed while connected.
            log.info("mtp", "The phone already had a session open; closing it and trying again")
            _ = try? perform(.closeSession)
            transactionID = 0
            response = try perform(.openSession, parameters: [id])
        }
        try check(response, operation: .openSession)
        sessionID = id
    }

    public func close() {
        if sessionID != nil, isInSync {
            _ = try? perform(.closeSession)
        }
        sessionID = nil
        transport.close()
    }

    /// Asks the Mac to re-enumerate the phone, then lets go of the interface. Nothing works on
    /// this connection afterwards.
    public func resetDevice() {
        transport.resetDevice()
        isInSync = false
        transport.close()
    }

    /// Ends a transaction that is waiting on the phone, so that closing the connection doesn't
    /// sit out a timeout. Unlike cancelling between packets this is blunt, and the connection
    /// can't be used for anything afterwards. Safe to call from any thread.
    public func abortIfWaiting() {
        guard inTransaction.withLock({ $0 }) else { return }
        closing.withLock { $0 = true }
        transport.abort()
    }

    /// Reads one event from the interrupt pipe, or nil if none arrived in time.
    /// Unlike the rest of this class, this is safe to call from a second thread.
    public func readEvent(timeout: TimeInterval) throws -> Event? {
        var buffer = [UInt8](repeating: 0, count: max(64, transport.maxPacketSize))
        let count = try buffer.withUnsafeMutableBytes { try transport.readEvent(into: $0, timeout: timeout) }
        guard count >= 12 else { return nil }
        let container = try parseContainer(buffer, count: count)
        guard container.type == .event else { return nil }
        return Event(code: container.code, transactionID: container.transactionID, parameters: Self.parameters(in: container.payload))
    }

    // MARK: Transactions

    /// Sends a command that has no data phase.
    public func perform(_ operation: MTPOperation, parameters: [UInt32] = []) throws -> Response {
        try run(operation, parameters: parameters, phase: .none)
    }

    /// Sends a command whose data phase streams from the phone to the Mac.
    public func perform(
        _ operation: MTPOperation,
        parameters: [UInt32] = [],
        receiving chunk: @escaping (UnsafeRawBufferPointer) throws -> Void
    ) throws -> Response {
        try run(operation, parameters: parameters, phase: .receive(chunk))
    }

    /// Sends a command with a small data phase from the Mac to the phone.
    public func perform(_ operation: MTPOperation, parameters: [UInt32] = [], sending dataset: Data) throws -> Response {
        try run(operation, parameters: parameters, phase: .send(dataset))
    }

    /// Sends a command whose data phase streams a file-sized payload from the Mac to the phone.
    public func perform(
        _ operation: MTPOperation,
        parameters: [UInt32] = [],
        sendingStreamOfLength length: UInt64,
        fill: @escaping (UnsafeMutableRawBufferPointer) throws -> Int
    ) throws -> Response {
        try run(operation, parameters: parameters, phase: .sendStream(length: length, fill))
    }

    /// Collects a data phase into memory and returns it with the response.
    func request(_ operation: MTPOperation, parameters: [UInt32] = []) throws -> (Response, Data) {
        var payload = Data()
        let response = try perform(operation, parameters: parameters) { chunk in
            payload.append(contentsOf: chunk)
        }
        if payload.count <= 64 {
            log.debug("mtp", "  \(payload.map { String(format: "%02x", $0) }.joined(separator: " "))")
        }
        return (response, payload)
    }

    /// Turns a refused response into an error with the operation's name attached.
    public func check(_ response: Response, operation: MTPOperation) throws {
        if response.isOK { return }
        if response.isUnsupported { throw MTPError.unsupported(operation.name) }
        throw MTPError.deviceRejected(operation: operation.name, code: response.code)
    }

    /// Notes that GetPartialObject can't be trusted on this phone.
    public func markPartialReadsBroken() {
        partialReadsBroken = true
    }

    // MARK: Internals

    private func nextTransactionID() -> UInt32 {
        transactionID &+= 1
        if transactionID == 0 { transactionID = 1 }
        return transactionID
    }

    private func run(_ operation: MTPOperation, parameters: [UInt32], phase: Phase) throws -> Response {
        guard isInSync else { throw MTPError.lostSynchronization }
        let transactionID = nextTransactionID()
        log.debug("mtp", "→ \(operation.name) \(parameters)")
        var commandSent = false
        inTransaction.withLock { $0 = true }
        defer { inTransaction.withLock { $0 = false } }
        do {
            try writeCommand(operation, transactionID: transactionID, parameters: parameters)
            commandSent = true
            // A data phase out to the phone follows the command at once: the phone is waiting for
            // it and answers only once it has the data.
            let step: Step
            switch phase {
            case .none:
                step = try readStep(transactionID: transactionID, expectingData: false)
            case .receive(let sink):
                let first = try readStep(transactionID: transactionID, expectingData: true)
                guard let data = first.data else { step = first; break }
                let received = try receive(data, into: sink)
                log.debug("mtp", "  \(received) bytes from the phone")
                step = try readStep(transactionID: transactionID, expectingData: false)
            case .send(let dataset):
                try sendDataset(dataset, operation: operation, transactionID: transactionID)
                step = try readStep(transactionID: transactionID, expectingData: false)
            case .sendStream(let length, let fill):
                try sendStream(length: length, fill: fill, operation: operation, transactionID: transactionID)
                step = try readStep(transactionID: transactionID, expectingData: false)
            }
            guard let response = step.response else {
                throw MTPError.protocolFailure("expected a response to \(operation.name)")
            }
            log.debug("mtp", "← \(MTPResponseCode.name(for: response.code)) \(response.parameters)")
            return response
        } catch {
            // Once the phone has the command, a failure can leave it mid-transaction. `abandon`
            // clears `isInSync` when it couldn't read the phone back into step, and a phone left
            // waiting for data can't be talked back into step at all.
            let leavesPhoneWaiting: Bool
            switch phase {
            case .send, .sendStream: leavesPhoneWaiting = commandSent
            case .none, .receive: leavesPhoneWaiting = false
            }
            // After a wait that ended without an answer, the phone may still be about to reply.
            let phoneMayStillReply: Bool
            if let failure = error as? MTPTransportError {
                switch failure {
                case .timeout, .aborted: phoneMayStillReply = true
                default: phoneMayStillReply = false
                }
            } else {
                phoneMayStillReply = false
            }
            if !isInSync || leavesPhoneWaiting || phoneMayStillReply {
                isInSync = false
                if !isFatalTransportFailure(error) {
                    log.error("mtp", "Connection out of step after \(operation.name): \(error)")
                    throw MTPError.lostSynchronization
                }
            }
            throw error
        }
    }

    private func isFatalTransportFailure(_ error: Error) -> Bool {
        (error as? MTPTransportError)?.isFatal ?? false
    }

    private func writeCommand(_ operation: MTPOperation, transactionID tid: UInt32, parameters: [UInt32]) throws {
        var writer = MTPByteWriter(capacity: 12 + parameters.count * 4)
        writer.append(UInt32(12 + parameters.count * 4))
        writer.append(MTPContainerType.command.rawValue)
        writer.append(operation.rawValue)
        writer.append(tid)
        for parameter in parameters { writer.append(parameter) }
        try writeTerminated(writer.bytes)
    }

    private func writeTerminated(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { try transport.write($0, timeout: timeouts.write) }
        // A transfer that ends exactly on a packet boundary needs an empty packet to say so.
        if bytes.count % transport.maxPacketSize == 0 {
            try transport.write(UnsafeRawBufferPointer(start: nil, count: 0), timeout: timeouts.write)
        }
    }

    private func sendDataset(_ dataset: Data, operation: MTPOperation, transactionID tid: UInt32) throws {
        var writer = MTPByteWriter(capacity: 12 + dataset.count)
        writer.append(UInt32(12 + dataset.count))
        writer.append(MTPContainerType.data.rawValue)
        writer.append(operation.rawValue)
        writer.append(tid)
        writer.append(bytes: [UInt8](dataset))
        try writeTerminated(writer.bytes)
    }

    private func sendStream(
        length: UInt64,
        fill: @escaping (UnsafeMutableRawBufferPointer) throws -> Int,
        operation: MTPOperation,
        transactionID tid: UInt32
    ) throws {
        guard length < UInt64(MTPObjectInfo.unknownSize) else {
            throw MTPError.unsupported("files of 4 GB or more")
        }
        var sent: UInt64 = 0
        while true {
            // Every write but the last is a whole number of USB packets: a short packet would tell
            // the phone the data is over. The first write carries the 12-byte header, so its body
            // is 12 bytes shorter to keep the write whole.
            try checkNotClosing()
            let headerRoom = sent == 0 ? 12 : 0
            // An empty file still sends the header: the phone waits for a data container regardless.
            let capacity = sent >= length ? 0 : Int(min(UInt64(Self.readChunkSize - headerRoom), length - sent))
            let body = UnsafeMutableRawBufferPointer(rebasing: scratch[headerRoom..<headerRoom + capacity])
            let filled = capacity == 0 ? 0 : try fill(body)
            guard filled <= capacity, filled > 0 || capacity == 0 else {
                throw MTPError.sizeMismatch(expected: length, received: sent)
            }
            if headerRoom == 12 {
                var writer = MTPByteWriter()
                writer.append(UInt32(12) + UInt32(truncatingIfNeeded: length))
                writer.append(MTPContainerType.data.rawValue)
                writer.append(operation.rawValue)
                writer.append(tid)
                scratch.copyBytes(from: writer.bytes)
            }
            try transport.write(UnsafeRawBufferPointer(rebasing: scratch[0..<headerRoom + filled]), timeout: timeouts.write)
            sent += UInt64(filled)
            if sent >= length { break }
        }
        if (length + 12) % UInt64(transport.maxPacketSize) == 0 {
            try transport.write(UnsafeRawBufferPointer(start: nil, count: 0), timeout: timeouts.write)
        }
    }

    /// Reads containers until the response to `transactionID` arrives, or the data phase starts.
    /// Leftovers from an earlier, interrupted transaction are read and thrown away.
    private func readStep(transactionID tid: UInt32, expectingData: Bool, timeout: TimeInterval? = nil) throws -> Step {
        var leftovers = 0
        while true {
            let container = try readFirstPacket(timeout: timeout ?? timeouts.response)
            switch container.type {
            case .response:
                let matches = quirks.ignoresTransactionIDs || container.transactionID == tid
                if matches {
                    return Step(response: Response(code: container.code, parameters: Self.parameters(in: container.payload)), data: nil)
                }
                log.debug("mtp", "Discarding stray response \(MTPResponseCode.name(for: container.code)) for transaction \(container.transactionID)")
                leftovers += 1
            case .data:
                let matches = !quirks.ignoresTransactionIDs && container.transactionID == tid
                if expectingData, matches {
                    return Step(response: nil, data: container)
                }
                log.debug("mtp", "Discarding leftover data (\(container.length) bytes) from an earlier transaction")
                _ = try? discard(container)
                leftovers += 1
            case .event:
                // Events belong on the interrupt pipe; one here is only noise.
                leftovers += 1
            case .command:
                throw MTPError.protocolFailure("the phone sent a command container")
            }
            guard leftovers < 4 else { throw MTPError.protocolFailure("repeated leftovers from earlier transactions") }
        }
    }

    private func readFirstPacket(timeout: TimeInterval) throws -> Container {
        let buffer = UnsafeMutableRawBufferPointer(rebasing: scratch[0..<transport.maxPacketSize])
        var emptyPackets = 0
        while true {
            try checkNotClosing()
            let count = try transport.read(into: buffer, timeout: timeout)
            if count == 0 {
                // A zero-length packet only closes the previous transfer.
                emptyPackets += 1
                guard emptyPackets < 8 else { throw MTPTransportError.timeout }
                continue
            }
            return try parseContainer(Array(UnsafeRawBufferPointer(rebasing: buffer[0..<count])), count: nil)
        }
    }

    private func parseContainer(_ bytes: [UInt8], count: Int?) throws -> Container {
        let available = count ?? bytes.count
        guard available >= 12 else {
            throw MTPError.protocolFailure("a container header is only \(available) bytes")
        }
        var reader = MTPByteReader(bytes)
        let length = try reader.uint32()
        let rawType = try reader.uint16()
        let code = try reader.uint16()
        let transactionID = try reader.uint32()
        guard let type = MTPContainerType(rawValue: rawType) else {
            throw MTPError.protocolFailure("unknown container type \(rawType)")
        }
        return Container(length: length, type: type, code: code, transactionID: transactionID, payload: Array(bytes[12..<available]))
    }

    private static func parameters(in payload: [UInt8]) -> [UInt32] {
        var reader = MTPByteReader(payload)
        return (0..<(payload.count / 4)).compactMap { _ in try? reader.uint32() }
    }

    /// Streams one data container from the phone into `sink` and returns the byte count.
    private func receive(_ data: Container, into sink: (UnsafeRawBufferPointer) throws -> Void) throws -> UInt64 {
        let openEnded = data.length == Self.unknownLength
        var remaining: Int? = openEnded ? nil : max(Int(data.length) - 12, 0) - data.payload.count
        var received: UInt64 = 0
        do {
            if !data.payload.isEmpty {
                try data.payload.withUnsafeBytes { try sink($0) }
                received += UInt64(data.payload.count)
            }
            while remaining == nil || remaining! > 0 {
                try checkNotClosing()
                let capacity = remaining.map { min($0, Self.readChunkSize) } ?? transport.maxPacketSize
                let buffer = UnsafeMutableRawBufferPointer(rebasing: scratch[0..<capacity])
                let count = try transport.read(into: buffer, timeout: timeouts.data)
                if count == 0 {
                    guard openEnded else { throw MTPError.protocolFailure("data ended \(remaining ?? 0) bytes early") }
                    break
                }
                // Count the bytes before handing them over: the sink may throw, and whatever was
                // read off the wire is gone whether or not it was delivered.
                received += UInt64(count)
                if let left = remaining {
                    remaining = left - count
                }
                try sink(UnsafeRawBufferPointer(rebasing: scratch[0..<count]))
                if remaining == nil, count < transport.maxPacketSize {
                    break    // a short packet ends an open-ended transfer
                }
            }
            if let left = remaining, left > 0 {
                throw MTPError.sizeMismatch(expected: received + UInt64(left), received: received)
            }
            return received
        } catch {
            try abandon(error, remaining: remaining, openEnded: openEnded)
        }
    }

    /// Gives up on a data phase without losing track of the phone.
    ///
    /// The phone keeps sending until the data container is complete, so the rest is read and
    /// thrown away. If that takes too long, the phone and the Mac may disagree about where the
    /// next command starts, and the phone has to be re-enumerated.
    private func abandon(_ error: Error, remaining: Int?, openEnded: Bool) throws -> Never {
        if let failure = error as? MTPTransportError, failure.isFatal {
            isInSync = false
            throw error
        }
        // Nothing is left to keep in step with when the connection is on its way out, so the
        // rest of the data is left unread rather than waited for.
        if isClosing {
            isInSync = false
            throw error
        }
        log.info("mtp", "Giving up on a data transfer (\(error)); discarding the rest")
        var left = remaining
        var open = openEnded
        let deadline = Date().addingTimeInterval(quirks.drainLimit)
        let buffer = UnsafeMutableRawBufferPointer(rebasing: scratch[0..<Self.readChunkSize])
        discard: while open || (left ?? 0) > 0 {
            let timeLeft = deadline.timeIntervalSinceNow
            guard timeLeft > 0 else { break }
            let capacity = left.map { min($0, buffer.count) } ?? transport.maxPacketSize
            let count: Int
            do {
                count = try transport.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<capacity]), timeout: min(timeouts.data, timeLeft))
            } catch {
                break discard
            }
            if count == 0 {
                if open { open = false } else { break discard }
            } else {
                if let l = left { left = l - count }
                if open && count < transport.maxPacketSize { open = false }
            }
        }
        let drained = !open && (left ?? 0) <= 0
        if drained {
            // A phone that noticed the cancellation sends nothing more; one that finished the
            // transfer anyway sends its response, which is consumed here.
            if let step = try? readStep(transactionID: transactionID, expectingData: false, timeout: 1), let data = step.data {
                _ = try? discard(data)
            }
            throw error
        }
        isInSync = false
        throw error
    }

    private func discard(_ data: Container) throws -> UInt64 {
        try receive(data) { _ in }
    }
}
