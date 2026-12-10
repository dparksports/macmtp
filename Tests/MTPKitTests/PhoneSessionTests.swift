import Foundation
import Testing
@testable import MTPKit

/// Drives the MTP engine end to end through a simulated Android phone.
///
/// No hardware is involved: the virtual cable carries the same containers, packet
/// boundaries and short packets a real one does.
@Suite struct PhoneSessionTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    private func withSession(
        on phone: SimulatedPhone,
        quirks: DeviceQuirks = .standard,
        log: DiagnosticsLog? = nil,
        _ body: (PhoneSession) async throws -> Void
    ) async throws {
        let session = try PhoneSession.open(transport: phone.makeTransport(), quirks: quirks, log: log ?? self.log)
        do {
            try await body(session)
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    /// The names in a folder, which is what most of these tests want to compare.
    private func names(in session: PhoneSession, parent: UInt32 = 0) async throws -> [String] {
        try await session.list(parent: parent).map(\.name)
    }

    /// Adds a photo the simulated phone sends slowly, so a transfer can be interrupted part-way.
    private func addSlowPhoto(to phone: SimulatedPhone, bytes: Int, delay: TimeInterval, seed: UInt32) {
        phone.behavior.sendDelay = delay
        phone.addFile(atPath: "DCIM/Camera/slow.jpg", data: SimulatedMedia.pseudoRandomBytes(count: bytes, seed: seed), format: MTPObjectFormat.exifJPEG.rawValue)
    }

    // MARK: Browsing

    @Test func opensASessionAndDescribesThePhone() async throws {
        try await withSession(on: SimulatedPhone()) { session in
            #expect(session.info.model == SimulatedPhone.model)
            #expect(session.info.manufacturer == "Google")
            #expect(session.info.supports(.getPartialObject))
            let ready = await session.isReady
            #expect(ready)
        }
    }

    @Test func listsTheStorages() async throws {
        try await withSession(on: SimulatedPhone()) { session in
            let storages = try await session.storages()
            #expect(storages.map(\.id) == [SimulatedPhone.storageID])
            #expect(storages.first?.description == "Internal shared storage")
            #expect(storages.first?.capacity == 128 << 30)
            #expect(storages.first?.isReadOnly == false)
        }
    }

    @Test func listsOneFolderAtATime() async throws {
        try await withSession(on: SimulatedPhone()) { session in
            let root = try await session.list()
            #expect(Set(root.map(\.name)) == ["DCIM", "Pictures", "Music", "Download"])
            #expect(root.allSatisfy { $0.isDirectory })

            let dcim = try #require(root.first { $0.name == "DCIM" })
            let insideDCIM = try await session.list(parent: dcim.handle)
            #expect(insideDCIM.contains { $0.name == "Camera" && $0.isDirectory })
            #expect(insideDCIM.contains { $0.name == ".thumbnails" })

            let camera = try #require(insideDCIM.first { $0.name == "Camera" })
            let photos = try await session.list(parent: camera.handle)
            #expect(photos.filter(\.isImage).count == 10)
            #expect(photos.filter(\.isVideo).count == 1)
            #expect(!photos.contains { $0.isDirectory })
            #expect(photos.allSatisfy { $0.modified != nil })
        }
    }

    @Test func findsObjectsByPath() async throws {
        try await withSession(on: SimulatedPhone()) { session in
            let photo = try await session.object(atPath: "DCIM/Camera/IMG_0007.jpg")
            #expect(photo.isImage)
            #expect(photo.info.imageWidth == 320)
            #expect(photo.size > 0)

            let folder = try await session.object(atPath: "Download")
            #expect(folder.isDirectory)

            // Lookup forgives case differences, and says so when nothing matches.
            let byCase = try await session.object(atPath: "dcim/camera/IMG_0007.jpg")
            #expect(byCase.handle == photo.handle)
            await #expect(throws: MTPError.self) { try await session.object(atPath: "DCIM/Missing.jpg") }
            await #expect(throws: MTPError.self) { try await session.object(atPath: "DCIM/Camera/IMG_0007.jpg/nothing.txt") }
        }
    }

    // MARK: Phone → Mac

    @Test func downloadsAPhotoIntact() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await withSession(on: phone) { session in
            let photo = try await session.object(atPath: "DCIM/Camera/IMG_0003.jpg")
            let destination = directory.appendingPathComponent("IMG_0003.jpg")
            let received = try await session.download(photo, to: destination)
            let expected = try #require(phone.data(atPath: "DCIM/Camera/IMG_0003.jpg"))
            let stored = try Data(contentsOf: destination)
            #expect(received == UInt64(expected.count))
            #expect(stored == expected)
            #expect(expected.starts(with: [0xFF, 0xD8]))    // a real JPEG
        }
    }

    @Test func downloadsFilesIntactAtAwkwardSizes() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        // Sizes chosen around the simulator's 512-byte packets and the engine's 1 MB chunks:
        // empty, one byte, exactly one full packet, exactly one chunk, and awkward remainders.
        let sizes = [0, 1, 500, 512, 1_000_000, 1_048_564, 2_500_003]
        for (index, size) in sizes.enumerated() {
            phone.addFile(atPath: "Download/blob-\(index).bin", data: SimulatedMedia.pseudoRandomBytes(count: size, seed: UInt32(index + 1)))
        }
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withSession(on: phone) { session in
            for (index, size) in sizes.enumerated() {
                let name = "blob-\(index).bin"
                let object = try await session.object(atPath: "Download/\(name)")
                let destination = directory.appendingPathComponent(name)
                let received = try await session.download(object, to: destination)
                let stored = try Data(contentsOf: destination)
                #expect(received == UInt64(size), "\(name)")
                #expect(stored == SimulatedMedia.pseudoRandomBytes(count: size, seed: UInt32(index + 1)), "\(name)")
            }
        }
    }

    @Test func reportsProgressWhileDownloading() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.behavior.sendDelay = 0.002
        phone.addFile(atPath: "DCIM/Camera/gradual.jpg", data: SimulatedMedia.pseudoRandomBytes(count: 700_000, seed: 21), format: MTPObjectFormat.exifJPEG.rawValue)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withSession(on: phone) { session in
            let object = try await session.object(atPath: "DCIM/Camera/gradual.jpg")
            let recorder = ProgressRecorder()
            _ = try await session.download(object, to: directory.appendingPathComponent("gradual.jpg"), progress: recorder.callback)
            let reports = recorder.reports
            #expect(reports.count > 1)
            #expect(reports.last?.transferred == 700_000)
            #expect(reports.allSatisfy { $0.total == 700_000 })
            #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.0.transferred <= $0.1.transferred })
        }
    }

    // MARK: Mac → phone

    @Test func uploadsFilesIntactAtAwkwardSizes() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        // The 1 MB + 12 byte file makes the first write a whole megabyte; 500 bytes fills one
        // USB packet exactly, so the transfer has to be closed with an empty packet.
        let sizes = [0, 1, 500, 1_048_564, 2_500_003]
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, size) in sizes.enumerated() {
            try SimulatedMedia.pseudoRandomBytes(count: size, seed: UInt32(100 + index))
                .write(to: directory.appendingPathComponent("upload-\(index).bin"))
        }

        try await withSession(on: phone) { session in
            for (index, size) in sizes.enumerated() {
                let object = try await session.upload(fileAt: directory.appendingPathComponent("upload-\(index).bin"))
                #expect(object.size == UInt64(size), "upload \(index)")
                #expect(phone.data(atPath: "upload-\(index).bin") == SimulatedMedia.pseudoRandomBytes(count: size, seed: UInt32(100 + index)), "upload \(index)")
            }
        }
    }

    @Test func createsRenamesMovesAndDeletes() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = SimulatedMedia.pseudoRandomBytes(count: 9_999, seed: 55)
        try payload.write(to: directory.appendingPathComponent("beach.jpg"))

        try await withSession(on: phone) { session in
            let folder = try await session.createFolder(named: "Holiday")
            #expect(folder.isDirectory)
            #expect(folder.handle != 0)
            #expect(phone.contains(path: "Holiday"))

            let uploaded = try await session.upload(fileAt: directory.appendingPathComponent("beach.jpg"), toParent: folder.handle)
            #expect(uploaded.parent == folder.handle)
            #expect(phone.data(atPath: "Holiday/beach.jpg") == payload)

            let renamed = try await session.rename(uploaded, to: "sunset.jpg")
            #expect(renamed.name == "sunset.jpg")
            #expect(phone.contains(path: "Holiday/sunset.jpg"))
            #expect(!phone.contains(path: "Holiday/beach.jpg"))

            let downloads = try await session.object(atPath: "Download")
            let moved = try await session.move(renamed, toParent: downloads.handle)
            #expect(moved.parent == downloads.handle)
            #expect(phone.contains(path: "Download/sunset.jpg"))
            #expect(!phone.contains(path: "Holiday/sunset.jpg"))

            // A move is the one request that spells the root differently from every other.
            let backAtRoot = try await session.move(moved, toParent: PhoneObject.root)
            #expect(backAtRoot.parent == PhoneObject.root)
            #expect(phone.contains(path: "sunset.jpg"))
            #expect(!phone.contains(path: "Download/sunset.jpg"))

            try await session.delete(folder)
            #expect(!phone.contains(path: "Holiday"))

            try await session.delete(backAtRoot)
            #expect(!phone.contains(path: "sunset.jpg"))
        }
    }

    /// Android reports what happens on the phone itself, such as the camera saving a photo. It
    /// doesn't echo back the changes the Mac makes, which the Mac already knows about.
    @Test func reportsChangesThePhoneMakesOnItsOwn() async throws {
        let phone = SimulatedPhone()

        try await withSession(on: phone) { session in
            let collector = EventCollector()
            collector.collect(from: session)
            let downloads = try await session.object(atPath: "Download")
            let manual = try await session.object(atPath: "Download/manual.pdf")
            let notes = try await session.object(atPath: "Download/notes.txt")
            let before = try await names(in: session, parent: downloads.handle)
            #expect(before.contains("notes.txt"))

            // The camera app saves a photo while the phone is connected.
            let photo = phone.addFile(atPath: "Pictures/Holiday/beach.jpg", data: Data("new".utf8), announcing: true)
            let sawPhoto = await waitUntil { collector.events.contains(.objectAdded(handle: photo)) }
            #expect(sawPhoto)

            phone.replaceFile(atPath: "Download/manual.pdf", with: Data("updated".utf8))
            let sawChange = await waitUntil { collector.events.contains(.objectInfoChanged(handle: manual.handle)) }
            #expect(sawChange)

            phone.removeFile(atPath: "Download/notes.txt")
            let sawRemoval = await waitUntil { collector.events.contains(.objectRemoved(handle: notes.handle)) }
            #expect(sawRemoval)

            // An event means the listing in hand may be stale, so the folder is read again.
            let refreshed = try await eventually {
                try await !session.list(parent: downloads.handle).contains { $0.name == "notes.txt" }
            }
            #expect(refreshed)
        }
    }

    @Test func reportsChangesAfterTheConnectionHasBeenIdle() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)

        try await withSession(on: phone) { session in
            let collector = EventCollector()
            collector.collect(from: session)
            // Longer than the listener waits between reads, as when a phone sits connected for a while.
            try await Task.sleep(for: .milliseconds(1_500))
            let saved = phone.addFile(atPath: "DCIM/Camera/later.jpg", data: Data("later".utf8), announcing: true)
            let sawPhoto = await waitUntil { collector.events.contains(.objectAdded(handle: saved)) }
            #expect(sawPhoto)
        }
    }

    @Test func refusesAnUploadWhoseNameIsAlreadyTaken() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("dup".utf8).write(to: directory.appendingPathComponent("notes.txt"))

        try await withSession(on: phone) { session in
            let downloads = try await session.object(atPath: "Download")
            await #expect(throws: MTPError.self) { try await session.upload(fileAt: directory.appendingPathComponent("notes.txt"), toParent: downloads.handle) }
            #expect(phone.data(atPath: "Download/notes.txt") == Data("Meeting notes\n".utf8))
        }
    }

    // MARK: Previews

    @Test func readsTheStartOfAFileWithRangedReads() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        let payload = SimulatedMedia.pseudoRandomBytes(count: 100_000, seed: 31)
        phone.addFile(atPath: "DCIM/Camera/IMG_0001.jpg", data: payload, format: MTPObjectFormat.exifJPEG.rawValue)
        try await withSession(on: phone) { session in
            let object = try await session.object(atPath: "DCIM/Camera/IMG_0001.jpg")
            let prefix = try await session.readPrefix(of: object, maxBytes: 4_096)
            #expect(prefix == payload.prefix(4_096))
        }
    }

    @Test func fallsBackToThePhonesOwnThumbnailWithoutRangedReads() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.behavior.supportsPartialObject = false
        phone.addFile(atPath: "DCIM/Camera/IMG_0001.jpg", data: SimulatedMedia.pseudoRandomBytes(count: 100_000, seed: 31), format: MTPObjectFormat.exifJPEG.rawValue)
        phone.addFile(atPath: "Download/notes.txt", data: Data("The quick brown fox jumps over the lazy dog".utf8))
        try await withSession(on: phone) { session in
            let photo = try await session.object(atPath: "DCIM/Camera/IMG_0001.jpg")
            let thumbnail = try await session.readPrefix(of: photo, maxBytes: 4_096)
            #expect(thumbnail == SimulatedPhone.thumbnail)

            // A file with no thumbnail is streamed up to the limit, and the rest is left behind.
            let notes = try await session.object(atPath: "Download/notes.txt")
            let start = try await session.readPrefix(of: notes, maxBytes: 10)
            #expect(start == Data("The quick ".utf8))

            // The session is still in step afterwards.
            let remaining = try await names(in: session)
            #expect(remaining.count == 2)
        }
    }

    @Test func stopsTryingRangedReadsOnceThePhoneShowsTheyFail() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.addFile(atPath: "DCIM/Camera/IMG_0001.jpg", data: SimulatedMedia.pseudoRandomBytes(count: 100_000, seed: 31), format: MTPObjectFormat.exifJPEG.rawValue)
        phone.addFile(atPath: "DCIM/Camera/IMG_0002.jpg", data: SimulatedMedia.pseudoRandomBytes(count: 100_000, seed: 32), format: MTPObjectFormat.exifJPEG.rawValue)
        // The phone advertises GetPartialObject but turns it down once asked.
        phone.failNextRequests(of: .getPartialObject, with: MTPResponseCode.operationNotSupported.rawValue)
        try await withSession(on: phone) { session in
            let first = try await session.object(atPath: "DCIM/Camera/IMG_0001.jpg")
            let firstPreview = try await session.readPrefix(of: first, maxBytes: 4_096)
            #expect(firstPreview == SimulatedPhone.thumbnail)

            // A second ranged read would now be refused as busy, so it must not be attempted.
            phone.failNextRequests(of: .getPartialObject, with: MTPResponseCode.deviceBusy.rawValue)
            let second = try await session.object(atPath: "DCIM/Camera/IMG_0002.jpg")
            let secondPreview = try await session.readPrefix(of: second, maxBytes: 4_096)
            #expect(secondPreview == SimulatedPhone.thumbnail)
        }
    }

    // MARK: Interruptions

    @Test func cancellingADownloadKeepsTheSessionUsable() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        addSlowPhoto(to: phone, bytes: 1_500_000, delay: 0.02, seed: 41)
        let payload = try #require(phone.data(atPath: "DCIM/Camera/slow.jpg"))
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        try await withSession(on: phone) { session in
            let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
            let download = Task { try await session.download(object, to: destination) }
            let started = await waitUntil { fileSize(destination) > 0 }
            #expect(started)
            download.cancel()
            await #expect(throws: MTPError.self) { try await download.value }
            let ready = await session.isReady
            #expect(ready)

            // The rest of the file was discarded, so the phone and the Mac still agree.
            _ = try await names(in: session)
            phone.behavior.sendDelay = 0
            let received = try await session.download(object, to: destination)
            #expect(received == 1_500_000)
            let stored = try Data(contentsOf: destination)
            #expect(stored == payload)
        }
    }

    @Test func aCancelledDownloadReportsWhyItStopped() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        addSlowPhoto(to: phone, bytes: 1_500_000, delay: 0.02, seed: 41)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        try await withSession(on: phone, log: DiagnosticsLog(echoToStderr: ProcessInfo.processInfo.environment["MACMTP_TRACE"] != nil)) { session in
            let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
            let download = Task { try await session.download(object, to: destination) }
            let started = await waitUntil { fileSize(destination) > 0 }
            #expect(started)
            download.cancel()
            do {
                _ = try await download.value
                Issue.record("The download should have been cancelled")
            } catch let error as MTPError {
                #expect(error == .cancelled)
            }
        }
    }

    @Test func unpluggingDuringADownloadEndsTheSession() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        addSlowPhoto(to: phone, bytes: 2_000_000, delay: 0.03, seed: 47)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
        let download = Task { try await session.download(object, to: destination) }
        let started = await waitUntil { fileSize(destination) > 0 }
        #expect(started)
        phone.unplug()
        await #expect(throws: (any Error).self) { try await download.value }
        let ready = await session.isReady
        #expect(!ready)
        await session.close()
    }

    @Test func aGiveUpThatCantDiscardInTimeAsksForAReconnect() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        // Sending this takes 2.3 s, longer than the 0.2 s the quirk allows for discarding.
        addSlowPhoto(to: phone, bytes: 3_000_000, delay: 0.05, seed: 53)
        var quirks = DeviceQuirks()
        quirks.drainLimit = 0.2
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        let session = try PhoneSession.open(transport: phone.makeTransport(), quirks: quirks, log: log)
        let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
        let download = Task { try await session.download(object, to: destination) }
        let started = await waitUntil { fileSize(destination) > 0 }
        #expect(started)
        download.cancel()
        do {
            _ = try await download.value
            Issue.record("The download should have failed")
        } catch let error as MTPError {
            #expect(error == .lostSynchronization)
        }
        // The session asked for a re-enumeration, which to the phone is an unplug.
        let ready = await session.isReady
        #expect(!ready)
        await session.close()
    }

    @Test func anUploadCancelledBeforeItStartsLeavesNothingBehind() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try SimulatedMedia.pseudoRandomBytes(count: 500_000, seed: 61).write(to: directory.appendingPathComponent("cancel-me.bin"))

        try await withSession(on: phone) { session in
            // Cancelled from its own first instruction, so the upload begins already cancelled.
            // Cancelling it from here instead would race with the task starting on another core.
            let upload = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await session.upload(fileAt: directory.appendingPathComponent("cancel-me.bin"))
            }
            await #expect(throws: MTPError.self) { try await upload.value }
            #expect(phone.objectCount == 0)
            let ready = await session.isReady
            #expect(ready)
        }
    }

    // MARK: Recovery

    @Test func takesOverASessionAnEarlierAppLeftOpen() async throws {
        let phone = SimulatedPhone()
        phone.leaveSessionOpenForNextConnection()
        try await withSession(on: phone) { session in
            let root = try await names(in: session)
            #expect(root.count == 4)
        }
    }

    @Test func ignoresRepliesLeftOverFromEarlierTransactions() async throws {
        let phone = SimulatedPhone()
        try await withSession(on: phone) { session in
            phone.sendStaleResponseBeforeNextRequest()
            let afterStrayResponse = try await names(in: session)
            #expect(afterStrayResponse.count == 4)

            // Leftover data ahead of a plain command is read and dropped.
            await session.invalidateListings()
            phone.sendLeftoverDataBeforeNextRequest()
            let afterLeftoverData = try await names(in: session)
            #expect(afterLeftoverData.count == 4)

            // It must not be mistaken for the data the next command is waiting for.
            let downloads = try await session.object(atPath: "Download")
            phone.sendLeftoverDataBeforeNextRequest()
            let inside = try await names(in: session, parent: downloads.handle)
            #expect(inside.contains("notes.txt"))
        }
    }

    @Test func turnsRefusalsIntoErrorsWithAdvice() async throws {
        let phone = SimulatedPhone()
        try await withSession(on: phone) { session in
            // Aimed at one operation: the first listing also asks which storage to use.
            phone.failNextRequests(of: .getObjectHandles, with: MTPResponseCode.storeFull.rawValue)
            do {
                _ = try await session.list()
                Issue.record("The phone's refusal should have been reported")
            } catch let error as MTPError {
                #expect(error == .deviceRejected(operation: "GetObjectHandles", code: MTPResponseCode.storeFull.rawValue))
                #expect(error.errorDescription == MTPResponseCode.storeFull.advice)
            }
            // A refusal isn't a failure of the connection.
            let root = try await names(in: session)
            #expect(root.count == 4)
        }
    }

    @Test func honoursQuirksForPhonesThatDifferFromTheSpecification() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.behavior.supportsRename = false
        phone.behavior.supportsMove = false
        let taken = Date(timeIntervalSince1970: 1_767_225_600)
        phone.addFile(atPath: "Download/a.txt", data: Data("a".utf8), modified: taken)

        try await withSession(on: phone) { session in
            let object = try await session.object(atPath: "Download/a.txt")
            await #expect(throws: MTPError.self) { try await session.rename(object, to: "b.txt") }
            await #expect(throws: MTPError.self) { try await session.move(object, toParent: 0) }
            #expect(phone.contains(path: "Download/a.txt"))
        }

        // With the quirk on, the same phone's timestamps read as UTC.
        var quirks = DeviceQuirks()
        quirks.datesAreUTC = true
        try await withSession(on: phone, quirks: quirks) { session in
            let object = try await session.object(atPath: "Download/a.txt")
            #expect(object.modified == MTPDateString.parse(object.info.dateModified, asUTC: true))
        }
    }

    @Test func cachesListingsUntilSomethingChanges() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("new".utf8).write(to: directory.appendingPathComponent("new.txt"))

        try await withSession(on: phone) { session in
            let before = try await session.list(parent: 0)
            // A listing already in hand isn't asked for again: a planted refusal goes unmet.
            phone.failNextRequests(1, with: MTPResponseCode.deviceBusy.rawValue)
            let again = try await session.list(parent: 0)
            #expect(again == before)
            phone.clearPlantedFailures()

            // A change made through the session drops the cached listing.
            try await session.upload(fileAt: directory.appendingPathComponent("new.txt"))
            let after = try await names(in: session)
            #expect(after.contains("new.txt"))
        }
    }
}
