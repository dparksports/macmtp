import Foundation

import MTPKit

/// Keeps a session open to whichever phone is attached, and says when that changes.
///
/// Everything that talks to a phone goes through this, so the rules about when a phone is
/// usable live in one place: the first device that offers file transfer, opened as soon as it
/// appears and let go of as soon as it leaves.
public actor PhoneConnector {
    public enum UnavailableReason: Sendable, Equatable {
        /// Another app has the phone open. `owner` says which when the system does.
        case heldByAnotherApp(String?)
        /// The phone didn't answer, or turned the Mac away.
        case notResponding(String)
    }

    public enum Link: Sendable {
        case disconnected
        case connecting(USBDevice)
        case connected(PhoneSession, USBDevice)
        case unavailable(USBDevice, UnavailableReason)

        public var device: USBDevice? {
            switch self {
            case .disconnected: return nil
            case .connecting(let device), .connected(_, let device), .unavailable(let device, _): return device
            }
        }

        public var session: PhoneSession? {
            if case .connected(let session, _) = self { return session }
            return nil
        }
    }

    /// How the connector gets from a registry entry to an open transport.
    public struct Opening: Sendable {
        public var transport: @Sendable (USBDevice) throws -> any MTPTransport
        /// Quirks for the model the phone turns out to be, asked once it has identified itself.
        public var quirks: @Sendable (USBDevice?, MTPDeviceInfo) -> DeviceQuirks

        public init(
            transport: @escaping @Sendable (USBDevice) throws -> any MTPTransport,
            quirks: @escaping @Sendable (USBDevice?, MTPDeviceInfo) -> DeviceQuirks = { _, _ in DeviceQuirks() }
        ) {
            self.transport = transport
            self.quirks = quirks
        }

        /// Opens the phone's file-transfer interface through IOKit.
        public static var iokit: Opening {
            Opening(transport: { try IOKitUSBTransport(device: $0) })
        }
    }

    /// Each time the link changes, newest first.
    public nonisolated let changes: AsyncStream<Link>
    private let continuation: AsyncStream<Link>.Continuation

    private let monitor: any DeviceWatching
    private let opening: Opening
    private let log: DiagnosticsLog
    private let retryDelay: TimeInterval
    private var link = Link.disconnected
    private var session: PhoneSession?
    /// Bumped whenever the plan changes, so an attempt made for an earlier plan is dropped.
    private var generation = 0
    private var retryTask: Task<Void, Never>?

    public init(
        monitor: any DeviceWatching,
        opening: Opening = .iokit,
        log: DiagnosticsLog = .shared,
        retryDelay: TimeInterval = 3
    ) {
        self.monitor = monitor
        self.opening = opening
        self.log = log
        self.retryDelay = retryDelay
        let (stream, continuation) = AsyncStream<Link>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream
        self.continuation = continuation
    }

    public var current: Link { link }

    public func start() {
        monitor.onChange = { [weak self] devices in
            Task { await self?.reconcile(devices: devices) }
        }
        monitor.start()
    }

    public func stop() async {
        monitor.onChange = nil
        monitor.stop()
        generation += 1
        retryTask?.cancel()
        retryTask = nil
        await closeSession()
        publish(.disconnected)
    }

    /// Brings the link in line with the devices attached now. Called for each of the monitor's
    /// reports, and safe to call at any time.
    public func reconcile(devices explicit: [USBDevice]? = nil) async {
        let devices = explicit ?? monitor.devices
        guard let phone = devices.first(where: \.isUsablePhone) else {
            generation += 1
            retryTask?.cancel()
            retryTask = nil
            await closeSession()
            publish(.disconnected)
            return
        }
        if let current = link.device, current.registryID == phone.registryID {
            switch link {
            case .unavailable:
                break    // it's still there; try it again, in case it's free now
            case .disconnected, .connecting, .connected:
                // Already on it, or in the middle of getting there.
                return
            }
        }
        await connect(to: phone)
    }

    // MARK: Internals

    private func connect(to device: USBDevice) async {
        generation += 1
        let myGeneration = generation
        await closeSession()
        guard myGeneration == generation else { return }
        publish(.connecting(device))
        do {
            let transport = try opening.transport(device)
            let session = try PhoneSession.open(
                transport: transport,
                device: device,
                selectingQuirks: { [opening = self.opening] in opening.quirks(device, $0) },
                log: log
            )
            guard myGeneration == generation else {
                await session.close()
                return
            }
            self.session = session
            log.info("usb", "Connected to \(device.summary)")
            publish(.connected(session, device))
            watch(session)
        } catch {
            guard myGeneration == generation else { return }
            if let failure = error as? MTPTransportError, case .busy = failure {
                publish(.unavailable(device, .heldByAnotherApp(device.mtpInterfaceOwner)))
            } else {
                publish(.unavailable(device, .notResponding(error.localizedDescription)))
            }
            scheduleRetry()
        }
    }

    /// Notices the session ending, which can happen before the bus reports anything: the phone
    /// may have lost step and be on its way back as a fresh device.
    private func watch(_ session: PhoneSession) {
        Task { [weak self] in
            for await _ in session.events {}
            await self?.sessionEnded(session)
        }
    }

    private func sessionEnded(_ session: PhoneSession) async {
        guard self.session === session else { return }
        self.session = nil
        await session.close()    // releases the interface; harmless if it's already done
        log.info("usb", "The phone's session ended")
        publish(.disconnected)
        scheduleRetry()
    }

    private func closeSession() async {
        guard let session else { return }
        self.session = nil
        await session.close()
    }

    /// Looks at the bus again shortly, which tries the phone again too. The phone may be back
    /// by then, or the app holding it may have let go.
    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = Task { [weak self, retryDelay] in
            try? await Task.sleep(for: .seconds(retryDelay))
            guard !Task.isCancelled else { return }
            await self?.reconcile()
        }
    }

    private func publish(_ newLink: Link) {
        link = newLink
        continuation.yield(newLink)
    }
}
