import AppKit
import Observation
import ServiceManagement

import MTPKit
import SupportKit
import TransferKit

/// Everything the MacMTP window shows: the connection, the phone's folders, the transfers and
/// the photo import. Runs against the real USB bus, or a scripted phone in tests.
@MainActor
@Observable
public final class AppModel {
    // MARK: Connection

    private let connector: PhoneConnector
    private let queue: TransferQueue
    private let photoIndexStore: PhotoIndexStore
    let log: DiagnosticsLog
    private var connectorTask: Task<Void, Never>?
    private var queueTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var lastSession: PhoneSession?

    public private(set) var link: PhoneConnector.Link = .disconnected
    public private(set) var devices: [USBDevice] = []
    public private(set) var diagnosis = ConnectionDiagnosis(issues: [.noPhoneFound], isReady: false, headline: "No phone found.")
    /// Set when the person asks for diagnostics, so the window can offer a fresh report.
    public private(set) var importNote: String?
    public var showingDiagnostics = false
    public var dropTargeted = false
    public private(set) var diagnosticsSavedTo: URL?
    public private(set) var loginEnabled = false

    // MARK: Browsing

    public private(set) var storages: [PhoneStorage] = []
    public var selectedStorage: UInt32?
    /// The folders gone into, from the storage's root. Empty means the root itself.
    public private(set) var path: [PhoneObject] = []
    public private(set) var entries: [PhoneObject] = []
    public private(set) var isListing = false
    public private(set) var listingError: String?
    public var selection: Set<UInt32> = []

    // MARK: Transfers

    public private(set) var queueItems: [QueueEntry] = []
    public private(set) var phoneIsFull = false

    // MARK: Settings

    public var downloadsPolicy: CollisionPolicy = .keepBoth {
        didSet { Task { await queue.updatePolicies(downloads: downloadsPolicy) } }
    }
    public var uploadsPolicy: CollisionPolicy = .keepBoth {
        didSet { Task { await queue.updatePolicies(uploads: uploadsPolicy) } }
    }
    public var importVideos = true
    /// The app service error, if asking to open at login was refused.
    public var loginError: String?

    // MARK: New photos

    public struct ImportPlan: Identifiable {
        public let id = UUID()
        public let candidates: [NewPhotos.Candidate]
        public var destination: URL?
        public var addToPhotos = true
        /// A label for the phone, so the index can remember what came from where.
        public let phoneLabel: String
    }

    public private(set) var importPlan: ImportPlan?
    public private(set) var isScanningForNewPhotos = false

    public var session: PhoneSession? { link.session }

    /// The release number and its date, shown in the app and written into diagnostics: from the
    /// bundle when the app has been assembled into one, otherwise the version this source is at.
    static let version: String = {
        let info = Bundle.main.infoDictionary
        let number = info?["CFBundleShortVersionString"] as? String
        let date = info?["CFBundleVersion"] as? String
        guard Bundle.main.bundleURL.pathExtension == "app", let number, !number.isEmpty else {
            return "0.2.0 (2026-12-09)"
        }
        return date.map { "\(number) (\($0))" } ?? number
    }()

    public init(
        monitor: any DeviceWatching = USBMonitor(),
        opening: PhoneConnector.Opening = .iokit,
        photoIndexStore: PhotoIndexStore = .standard(),
        log: DiagnosticsLog = .shared
    ) {
        self.log = log
        self.photoIndexStore = photoIndexStore
        self.queue = TransferQueue(log: log)
        self.connector = PhoneConnector(monitor: monitor, opening: opening, log: log)
    }

    public func setLoginItem(_ wanted: Bool) {
        do {
            if wanted {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginEnabled = wanted
            loginError = nil
        } catch {
            loginError = "macOS refused the change: \(error.localizedDescription)"
            loginEnabled = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: Start and stop

    public func start() {
        guard connectorTask == nil else { return }
        connectorTask = Task { [weak self] in
            await self?.connector.start()
            // A stream that ends at once, if there's no model left to hand the changes to.
            let changes = self?.connector.changes ?? AsyncStream { $0.finish() }
            for await link in changes {
                guard let self else { break }
                self.apply(link)
            }
        }
        queueTask = Task { [weak self] in
            let updates = self?.queue.updates ?? AsyncStream { $0.finish() }
            for await items in updates {
                guard let self else { break }
                self.queueItems = items
                self.phoneIsFull = items.contains { entry in
                    switch entry.state {
                    case .paused(.phoneFull), .failed(.phoneFull): return true
                    default: return false
                    }
                }
                self.updateDiagnosis()
            }
        }
    }

    public func stop() async {
        connectorTask?.cancel()
        connectorTask = nil
        queueTask?.cancel()
        queueTask = nil
        eventTask?.cancel()
        eventTask = nil
        await connector.stop()
    }

    // MARK: Reacting to the connection

    private func apply(_ link: PhoneConnector.Link) {
        self.link = link
        if let session = link.session {
            guard session !== lastSession else { return }
            lastSession = session
            resetBrowsing()
            listenForChanges(on: session)
            Task {
                await queue.attach(session)
                await loadStorages()
            }
        } else {
            if lastSession != nil {
                lastSession = nil
                resetBrowsing()
                eventTask?.cancel()
                eventTask = nil
                Task { await queue.detach() }
            }
            devices = (try? USBDevice.list()) ?? []
        }
        updateDiagnosis()
    }

    private func resetBrowsing() {
        storages = []
        selectedStorage = nil
        path = []
        entries = []
        selection = []
        listingError = nil
    }

    private func listenForChanges(on session: PhoneSession) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await _ in session.events {
                guard let self else { break }
                // The phone changed behind the app's back, so what's on screen may be stale.
                await self.refresh()
            }
        }
    }

    private func loadStorages() async {
        guard let session else { return }
        do {
            storages = try await session.storages()
            selectedStorage = storages.first?.id ?? PhoneStorage.primary
            listingError = nil
        } catch {
            listingError = error.localizedDescription
        }
        await refresh()
    }

    // MARK: Browsing

    /// Re-reads the folder on screen.
    public func refresh() async {
        guard let session else { return }
        isListing = true
        defer { isListing = false }
        do {
            let folder = try await folder(at: path)
            entries = try await session.list(storage: folder.storageID, parent: folder.handle).sorted(by: Self.comesBefore)
            listingError = nil
            selection.formIntersection(Set(entries.map(\.handle)))
        } catch {
            listingError = error.localizedDescription
            entries = []
        }
        updateDiagnosis()
    }

    /// The folder on screen, or the root of the chosen storage when the app is at the top.
    private func folder(at route: [PhoneObject]) async throws -> PhoneObject {
        guard let session else { throw MTPError.notConnected }
        let storage = selectedStorage ?? PhoneStorage.primary
        guard let last = route.last else {
            return try await session.ensureFolder(atPath: "", storage: storage)
        }
        return last
    }

    /// Goes into a folder on screen.
    public func open(_ entry: PhoneObject) async {
        guard entry.isDirectory else { return }
        path.append(entry)
        selection = []
        await refresh()
    }

    public func goUp() async {
        guard !path.isEmpty else { return }
        path.removeLast()
        selection = []
        await refresh()
    }

    /// Jumps to a level along the current path; 0 is the storage's root.
    public func popTo(_ index: Int) async {
        guard index <= path.count else { return }
        path = Array(path.prefix(index))
        selection = []
        await refresh()
    }

    public func selectStorage(_ id: UInt32) async {
        guard id != selectedStorage else { return }
        selectedStorage = id
        path = []
        selection = []
        await refresh()
    }

    /// Names for the breadcrumb, starting with the storage's own name.
    public var breadcrumb: [String] {
        let root = storages.first { $0.id == (selectedStorage ?? PhoneStorage.primary) }?.description ?? "Phone"
        return [root] + path.map(\.name)
    }

    private static func comesBefore(_ lhs: PhoneObject, _ rhs: PhoneObject) -> Bool {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    // MARK: Transfers

    /// Downloads what's selected, or everything on screen when nothing is. Folders go whole,
    /// with everything inside them.
    public func downloadSelection(to destination: URL) async {
        let chosen = entries.filter { selection.contains($0.handle) }
        let items = chosen.isEmpty ? entries : chosen
        let folderNames = path.map(\.name)
        var transfers: [Transfer] = []
        for item in items {
            if item.isDirectory {
                guard let session else { continue }
                do {
                    let route = folderNames + [item.name]
                    for (file, filePath) in try await session.files(under: item, at: route) {
                        transfers.append(.download(file, in: filePath, to: destination.appending(path: filePath.joined(separator: "/"))))
                    }
                } catch {
                    listingError = error.localizedDescription
                }
            } else {
                transfers.append(.download(item, in: folderNames, to: destination.appendingPathComponent(item.name)))
            }
        }
        await queue.add(transfers)
    }

    /// Uploads files into the folder on screen.
    /// Asks where files should land, then downloads what's selected (or everything on screen).
    public func downloadViaPanel() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Where should the files go?"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        await downloadSelection(to: destination)
    }

    /// Asks which files to send, then uploads them into the folder on screen.
    public func uploadViaPanel() async {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose files to copy onto the phone."
        guard panel.runModal() == .OK else { return }
        await upload(Array(panel.urls))
    }

    public func upload(_ files: [URL]) async {
        guard !files.isEmpty else { return }
        let folderPath = path.map(\.name)
        let storage = selectedStorage ?? PhoneStorage.primary
        await queue.add(files.map { Transfer.upload($0, to: folderPath, storageID: storage) })
    }

    /// Returns once nothing is being copied, as when a person is about to quit or a test is checking.
    public func waitUntilTransfersFinish(timeout: TimeInterval = 120) async -> Bool {
        await queue.waitUntilIdle(timeout: timeout)
    }

    public func cancel(_ entry: QueueEntry) { Task { await queue.cancel(id: entry.id) } }
    public func retry(_ entry: QueueEntry) { Task { await queue.retry(id: entry.id) } }
    public func remove(_ entry: QueueEntry) { Task { await queue.remove(id: entry.id) } }
    public func clearFinished() { Task { await queue.clearFinished() } }
    public func pauseAll() { Task { await queue.pause() } }
    public func resumeAll() { Task { await queue.resume() } }

    // MARK: New photos

    /// Asks the phone what photos and videos haven't been brought over before, and prepares a
    /// plan for importing them.
    public func scanForNewPhotos() async {
        guard let session, importPlan == nil, !isScanningForNewPhotos else { return }
        isScanningForNewPhotos = true
        defer { isScanningForNewPhotos = false }
        do {
            var options = NewPhotos.Options()
            options.includeVideos = importVideos
            let candidates = try await NewPhotos.gather(from: session, options: options)
            let device = link.device
            let label = PhotoIndex.phoneLabel(
                vendorID: device?.vendorID ?? 0,
                productID: device?.productID ?? 0,
                model: session.info.model,
                serial: device?.serial ?? session.info.serialNumber
            )
            let index = photoIndexStore.load()
            let fresh = NewPhotos.select(candidates, importedBy: index, phone: label, includeVideos: importVideos)
            var plan = ImportPlan(candidates: fresh, destination: nil, phoneLabel: label)
            if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
                plan.destination = pictures.appendingPathComponent("From \(session.info.model)")
            }
            importPlan = plan
        } catch {
            listingError = error.localizedDescription
        }
    }

    /// Carries out the import plan: downloads what's new, remembers what came over, and adds
    /// the photos to the library if that was asked for.
    public func runImport() async {
        guard let plan = importPlan, let destination = plan.destination else { return }
        importPlan = nil
        let previous = downloadsPolicy
        // Imports come round again, so the same photo isn't kept twice.
        downloadsPolicy = .skipIfSame
        let byPath = Dictionary(
            plan.candidates.map { (($0.folderPath + [$0.object.name]).joined(separator: "/"), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let transfers: [Transfer] = plan.candidates.map { candidate in
            let route = candidate.folderPath + [candidate.object.name]
            return .download(candidate.object, in: candidate.folderPath, to: destination.appending(path: route.joined(separator: "/")))
        }
        await queue.add(transfers)
        _ = await queue.waitUntilIdle()

        var fingerprints: [String] = []
        var copied: [PhotoLibraryImporter.File] = []
        for entry in await queue.items {
            guard case .finished(.copied(_, let url)) = entry.state,
                  let candidate = byPath[entry.transfer.phone.path] else { continue }
            fingerprints.append(candidate.object.fingerprint)
            copied.append(PhotoLibraryImporter.File(url: url, taken: candidate.object.modified, isVideo: candidate.object.isVideo))
        }
        if !fingerprints.isEmpty {
            var index = photoIndexStore.load()
            index.markImported(fingerprints, from: plan.phoneLabel)
            photoIndexStore.save(index)
        }
        if plan.addToPhotos, !copied.isEmpty {
            do {
                let added = try await PhotoLibraryImporter.add(copied)
                importNote = "Added \(added) file(s) to your photo library."
            } catch {
                importNote = "Copied to \(destination.path), but not added to your photo library: \(error.localizedDescription)"
            }
        } else if !fingerprints.isEmpty {
            importNote = "Copied \(fingerprints.count) new file(s) to \(destination.path)."
        }
        downloadsPolicy = previous
    }

    public func cancelImport() {
        importPlan = nil
    }

    public func setImportDestination(_ url: URL) {
        importPlan?.destination = url
    }

    public func setImportAddsToPhotos(_ wanted: Bool) {
        importPlan?.addToPhotos = wanted
    }

    /// Writes the diagnostics report, with the app's own view of the bus and the queue.
    public func writeDiagnostics(to url: URL) {
        let text = DiagnosticsExport.text(.init(
            appVersion: Self.version,
            devices: (try? USBDevice.list()) ?? devices,
            link: link,
            queue: queueItems,
            log: log.snapshot()
        ))
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            diagnosticsSavedTo = url
        } catch {
            log.error("app", "Couldn't write the diagnostics report: \(error.localizedDescription)")
        }
    }

    // MARK: Diagnosis

    public func updateDiagnosis() {
        let route = path.map(\.name).joined(separator: "/")
        diagnosis = ConnectionAdvisor.diagnose(devices: devices, link: link, phoneIsFull: phoneIsFull, lookingIn: route.isEmpty ? nil : route)
    }
}
