import Foundation
import Testing

import MTPKit
import SupportKit
import TransferKit
@testable import MacMTPApp

/// Drives the app's model against a scripted bus and the simulated phone.
@Suite @MainActor struct AppModelTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    private func makeModel(
        phone: SimulatedPhone,
        photoIndexStore: PhotoIndexStore? = nil
    ) -> AppModel {
        let source = ScriptedDeviceSource(devices: [.pretendPhone(registryID: 40)], delivery: .immediate)
        let opening = PhoneConnector.Opening(transport: { _ in phone.makeTransport() as any MTPTransport })
        return AppModel(
            monitor: source,
            opening: opening,
            photoIndexStore: photoIndexStore ?? PhotoIndexStore(fileURL: makeTemporaryDirectory().appendingPathComponent("photos.json")),
            log: log
        )
    }

    private func waitConnected(_ model: AppModel) async -> Bool {
        await eventually {
            model.diagnosis.isReady && !model.entries.isEmpty && !model.isListing
        }
    }

    @Test func browsesDownloadsAndUploadsThroughTheModel() async throws {
        let phone = SimulatedPhone()
        let model = makeModel(phone: phone)
        model.start()
        defer { Task { await model.stop() } }

        let connected = await waitConnected(model)
        #expect(connected)
        #expect(model.diagnosis.headline.contains("Connected"))
        #expect(model.storages.count == 1)
        #expect(Set(model.entries.map(\.name)) == ["DCIM", "Pictures", "Music", "Download"])

        // Down two levels, like tapping through the browser.
        let dcim = try #require(model.entries.first { $0.name == "DCIM" })
        await model.open(dcim)
        let camera = try #require(model.entries.first { $0.name == "Camera" })
        await model.open(camera)
        #expect(model.breadcrumb == ["Internal shared storage", "DCIM", "Camera"])
        let photo = try #require(model.entries.first { $0.name == "IMG_0001.jpg" })
        #expect(model.entries.count == 11)

        // Download just that photo.
        model.selection = [photo.handle]
        let destination = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: destination) }
        await model.downloadSelection(to: destination)
        _ = await model.waitUntilTransfersFinish()
        let landed = try Data(contentsOf: destination.appendingPathComponent("IMG_0001.jpg"))
        #expect(landed == phone.data(atPath: "DCIM/Camera/IMG_0001.jpg"))
        // The model mirrors the queue from its own task, so give the mirror a moment.
        let mirrored = await eventually { model.queueItems.first?.state.finishedMessage != nil }
        #expect(mirrored)

        // Back up and drop a file in: uploads go to the folder on screen.
        await model.goUp()
        let source = destination.appendingPathComponent("IMG_0001.jpg")
        await model.upload([source])
        _ = await model.waitUntilTransfersFinish()
        // DCIM has no file of that name, so keep-both keeps the name as it is.
        let arrived = await eventually { phone.contains(path: "DCIM/IMG_0001.jpg") }
        #expect(arrived)
    }

    @Test func saysWhenThePhoneIsSharingNothing() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.sharedStorageID = nil
        let model = makeModel(phone: phone)
        model.start()
        defer { Task { await model.stop() } }

        let diagnosed = await eventually { model.listingError != nil }
        #expect(diagnosed)
        #expect(model.entries.isEmpty)
        // The advice screen is driven by the diagnosis; here the session stays connected while
        // the listing itself failed, so the error banner carries the message.
        #expect(model.listingError?.contains("isn't sharing any storage") == true)
    }

    @Test func anImportOnlyTakesWhatIsNewAndRemembersIt() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexFile = directory.appendingPathComponent("MacMTP/photos.json")
        let model = makeModel(phone: phone, photoIndexStore: PhotoIndexStore(fileURL: indexFile))
        model.start()
        defer { Task { await model.stop() } }
        _ = await waitConnected(model)

        await model.scanForNewPhotos()
        var plan = try #require(await eventuallyPlan(model))
        #expect(plan.candidates.count == 12)    // 10 photos, 1 video, 1 screenshot
        let destination = directory.appendingPathComponent("Pictures/From Phone")
        model.setImportDestination(destination)
        model.setImportAddsToPhotos(false)

        await model.runImport()
        _ = await model.waitUntilTransfersFinish()
        let copied = try FileManager.default.subpathsOfDirectory(atPath: destination.path).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".mp4") || $0.hasSuffix(".png") }
        #expect(copied.count == 12)
        // Everything came over, so it's remembered: the next scan finds nothing.
        let index = try JSONDecoder().decode(PhotoIndex.self, from: Data(contentsOf: indexFile))
        #expect(index.count(for: plan.phoneLabel) == 12)

        await model.scanForNewPhotos()
        plan = try #require(await eventuallyPlan(model))
        #expect(plan.candidates.isEmpty)
    }

    /// The scan runs on its own task; this waits for the plan to appear.
    private func eventuallyPlan(_ model: AppModel) async -> AppModel.ImportPlan? {
        await eventually { model.importPlan }
    }
}

extension TransferState {
    /// A short line for assertions: what a finished transfer says happened.
    var finishedMessage: String? {
        switch self {
        case .finished(.copied(let bytes, _)): return "\(bytes) bytes"
        case .finished(.replaced(let bytes, _)): return "\(bytes) bytes"
        default: return nil
        }
    }
}
