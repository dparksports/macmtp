import Foundation
import Testing

import MTPKit
import TransferKit

/// Drives the transfer queue against the simulated phone.
@Suite struct TransferQueueTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    private func open(_ phone: SimulatedPhone) throws -> PhoneSession {
        try PhoneSession.open(transport: phone.makeTransport(), log: log)
    }

    private func withQueue(
        on phone: SimulatedPhone,
        options: TransferQueue.Options = TransferQueue.Options(),
        store: QueueStore? = nil,
        _ body: (TransferQueue, PhoneSession) async throws -> Void
    ) async throws {
        let session = try open(phone)
        let queue = TransferQueue(options: options, store: store, log: log)
        await queue.attach(session)
        do {
            try await body(queue, session)
        } catch {
            await queue.detach()
            await session.close()
            throw error
        }
        await queue.detach()
        await session.close()
    }

    private func state(_ queue: TransferQueue, at index: Int = 0) async -> TransferState? {
        let items = await queue.items
        return items.dropFirst(index).first?.state
    }

    /// Files a failed or cancelled transfer might have left in `directory`.
    private func leftovers(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".macmtp-part") }
    }

    private func addSlowPhoto(to phone: SimulatedPhone, bytes: Int = 1_500_000, delay: TimeInterval = 0.02) -> Data {
        phone.behavior.sendDelay = delay
        let payload = SimulatedMedia.pseudoRandomBytes(count: bytes, seed: 41)
        phone.addFile(atPath: "DCIM/Camera/slow.jpg", data: payload, format: MTPObjectFormat.exifJPEG.rawValue)
        return payload
    }

    // MARK: Downloads

    @Test func downloadsEveryPhotoIntactAndKeepsItsDate() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withQueue(on: phone) { queue, session in
            let camera = try await session.object(atPath: "DCIM/Camera")
            let photos = try await session.list(parent: camera.handle)
            for photo in photos {
                let reference = PhoneFileReference(photo, in: ["DCIM", "Camera"])
                #expect(reference.path == "DCIM/Camera/\(photo.name)")
                #expect(reference.size == photo.size)
                await queue.add(.download(photo, in: ["DCIM", "Camera"], to: directory.appendingPathComponent(photo.name)))
            }
            let idle = await queue.waitUntilIdle()
            #expect(idle)

            let items = await queue.items
            #expect(items.count == photos.count)
            let allSettled = items.allSatisfy { $0.state.isSettled && !$0.state.canBeRetried }
            #expect(allSettled)
            for item in items {
                let url = directory.appendingPathComponent(item.name)
                let stored = try Data(contentsOf: url)
                let expected = try #require(phone.data(atPath: "DCIM/Camera/\(item.name)"))
                #expect(stored == expected, "\(item.name)")
                if let taken = item.transfer.phone.modified.flatMap({ MTPDateString.parse($0) }) {
                    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                    let copied = attributes[.modificationDate] as? Date
                    let keptTheDate = copied.map { abs($0.timeIntervalSince(taken)) < 2 } ?? false
                    #expect(keptTheDate, "\(item.name)")
                }
            }
            let left = try leftovers(in: directory)
            #expect(left.isEmpty)
        }
    }

    /// Runs one download of the phone's "Download/report.txt" under `policy`, with `existing`
    /// already sitting at the destination.
    private func downloadOnce(
        _ policy: CollisionPolicy,
        on phone: SimulatedPhone,
        to destination: URL,
        existing: String,
        existingDate: Date? = nil
    ) async throws -> TransferState? {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(existing.utf8).write(to: destination)
        if let existingDate {
            try FileManager.default.setAttributes([.modificationDate: existingDate], ofItemAtPath: destination.path)
        }
        var options = TransferQueue.Options()
        options.downloads = policy
        let session = try open(phone)
        let queue = TransferQueue(options: options, log: log)
        await queue.attach(session)
        let object = try await session.object(atPath: "Download/report.txt")
        await queue.add(.download(object, in: ["Download"], to: destination))
        _ = await queue.waitUntilIdle()
        let state = await state(queue)
        await queue.detach()
        await session.close()
        return state
    }

    @Test func handlesNameCollisionsOnTheMac() async throws {
        let taken = Date(timeIntervalSince1970: 1_767_225_600)
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.addFile(atPath: "Download/report.txt", data: Data("new".utf8), modified: taken)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func destination(_ policy: CollisionPolicy) -> URL {
            directory.appendingPathComponent(policy.rawValue).appendingPathComponent("report.txt")
        }
        func contents(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8)
        }

        // Keeping both leaves the old file alone and numbers the new one.
        let kept = try await downloadOnce(.keepBoth, on: phone, to: destination(.keepBoth), existing: "old")
        let numbered = directory.appendingPathComponent("keepBoth/report 2.txt")
        #expect(kept == .finished(.copied(bytes: 3, to: numbered)))
        let oldFile = try contents(destination(.keepBoth))
        let newFile = try contents(numbered)
        #expect(oldFile == "old")
        #expect(newFile == "new")

        let replaced = try await downloadOnce(.overwrite, on: phone, to: destination(.overwrite), existing: "old and longer")
        #expect(replaced == .finished(.replaced(bytes: 3, at: destination(.overwrite))))
        let afterReplacing = try contents(destination(.overwrite))
        #expect(afterReplacing == "new")

        let skipped = try await downloadOnce(.skip, on: phone, to: destination(.skip), existing: "old")
        #expect(skipped == .finished(.skipped(.alreadyThere(destination(.skip)))))
        let afterSkipping = try contents(destination(.skip))
        #expect(afterSkipping == "old")

        // For imports: the same file, by size and date, is left alone; anything else is kept too.
        let same = try await downloadOnce(.skipIfSame, on: phone, to: destination(.skipIfSame), existing: "new", existingDate: taken)
        #expect(same == .finished(.skipped(.sameFile(destination(.skipIfSame)))))
        let differs = try await downloadOnce(.skipIfSame, on: phone, to: destination(.skipIfSame), existing: "other", existingDate: taken)
        #expect(differs == .finished(.copied(bytes: 3, to: directory.appendingPathComponent("skipIfSame/report 2.txt"))))
    }

    @Test func putsACollisionToThePersonWhenAsked() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.addFile(atPath: "Download/report.txt", data: Data("new".utf8))
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("report.txt")
        try Data("old".utf8).write(to: destination)

        let asked = Recorder<URL?>()
        var options = TransferQueue.Options()
        options.ask = { _, existing in
            asked.append(existing)
            return .skip
        }
        try await withQueue(on: phone, options: options) { queue, session in
            let object = try await session.object(atPath: "Download/report.txt")
            await queue.add(.download(object, in: ["Download"], to: destination))
            _ = await queue.waitUntilIdle()
            let state = await state(queue)
            #expect(state == .finished(.skipped(.alreadyThere(destination))))
            #expect(asked.values == [destination])
        }
    }

    // MARK: Uploads

    @Test func uploadsInOrderAndCreatesTheFolder() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("first".utf8).write(to: directory.appendingPathComponent("first.txt"))
        try Data("second".utf8).write(to: directory.appendingPathComponent("second.txt"))

        try await withQueue(on: phone) { queue, _ in
            await queue.add([
                .upload(directory.appendingPathComponent("first.txt"), to: ["Download", "MacMTP"]),
                .upload(directory.appendingPathComponent("second.txt"), to: ["Download", "MacMTP"]),
            ])
            let idle = await queue.waitUntilIdle()
            #expect(idle)
        }
        #expect(phone.data(atPath: "Download/MacMTP/first.txt") == Data("first".utf8))
        #expect(phone.data(atPath: "Download/MacMTP/second.txt") == Data("second".utf8))
        #expect(phone.contains(path: "Download/MacMTP"))
    }

    /// Runs one upload of `source` into the phone's Download folder under `policy`. The phone
    /// already has "Download/notes.txt".
    private func uploadOnce(_ policy: CollisionPolicy, on phone: SimulatedPhone, source: URL) async throws -> TransferState? {
        var options = TransferQueue.Options()
        options.uploads = policy
        let session = try open(phone)
        let queue = TransferQueue(options: options, log: log)
        await queue.attach(session)
        await queue.add(.upload(source, to: ["Download"]))
        _ = await queue.waitUntilIdle()
        let state = await state(queue)
        await queue.detach()
        await session.close()
        return state
    }

    @Test func handlesNameCollisionsOnThePhone() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: source)
        let original = Data("Meeting notes\n".utf8)
        let before = phone.objectCount

        let kept = try await uploadOnce(.keepBoth, on: phone, source: source)
        #expect(kept == .finished(.copied(bytes: 4, to: source)))
        #expect(phone.data(atPath: "Download/notes.txt") == original)
        #expect(phone.data(atPath: "Download/notes 2.txt") == Data("mine".utf8))

        let replaced = try await uploadOnce(.overwrite, on: phone, source: source)
        #expect(replaced == .finished(.copied(bytes: 4, to: source)))
        #expect(phone.data(atPath: "Download/notes.txt") == Data("mine".utf8))

        let skipped = try await uploadOnce(.skip, on: phone, source: source)
        #expect(skipped == .finished(.skipped(.alreadyOnPhone)))
        // One file more than at the start: the numbered copy.
        #expect(phone.objectCount == before + 1)
    }

    @Test func aFullPhoneStopsTheUploadsBehindIt() async throws {
        // Sample content, so that Download exists and it's the upload itself that gets refused.
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("one".utf8).write(to: directory.appendingPathComponent("one.txt"))
        try Data("two".utf8).write(to: directory.appendingPathComponent("two.txt"))
        phone.failNextRequests(of: .sendObjectInfo, with: MTPResponseCode.storeFull.rawValue)

        try await withQueue(on: phone) { queue, _ in
            await queue.add([
                .upload(directory.appendingPathComponent("one.txt"), to: ["Download"]),
                .upload(directory.appendingPathComponent("two.txt"), to: ["Download"]),
            ])
            _ = await queue.waitUntilIdle()
            let first = await state(queue)
            let second = await state(queue, at: 1)
            #expect(first == .failed(.phoneFull))
            #expect(second == .paused(.phoneFull))

            // Once there's room again, the one that waited goes ahead.
            let items = await queue.items
            let waiting = try #require(items.last)
            await queue.retry(id: waiting.id)
            _ = await queue.waitUntilIdle()
            let retried = await state(queue, at: 1)
            #expect(retried == .finished(.copied(bytes: 3, to: directory.appendingPathComponent("two.txt"))))
        }
        #expect(phone.contains(path: "Download/two.txt"))
        #expect(!phone.contains(path: "Download/one.txt"))
    }

    @Test func saysWhenAFileIsNoLongerThere() async throws {
        let phone = SimulatedPhone()
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withQueue(on: phone) { queue, session in
            let notes = try await session.object(atPath: "Download/notes.txt")
            await queue.add(.download(notes, in: ["Download"], to: directory.appendingPathComponent("notes.txt")))

            let source = directory.appendingPathComponent("upload.txt")
            try Data("gone soon".utf8).write(to: source)
            await queue.add(.upload(source, to: ["Download"]))
            try FileManager.default.removeItem(at: source)

            // Taken off the phone by something on it since the folder was listed.
            phone.removeFile(atPath: "Download/notes.txt")

            _ = await queue.waitUntilIdle()
            let first = await state(queue)
            let second = await state(queue, at: 1)
            #expect(first == .failed(.phoneFileMissing))
            #expect(second == .failed(.localFileMissing))
        }
    }

    // MARK: Interruptions

    @Test func picksUpAgainWhenThePhoneComesBack() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        let payload = addSlowPhoto(to: phone)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        let queue = TransferQueue(log: log)
        let first = try open(phone)
        await queue.attach(first)
        let object = try await first.object(atPath: "DCIM/Camera/slow.jpg")
        await queue.add(.download(object, in: ["DCIM", "Camera"], to: destination))
        let started = await eventually { await state(queue)?.isRunning == true }
        #expect(started)

        phone.unplug()
        let paused = await eventually { await state(queue) == .paused(.phoneDisconnected) }
        #expect(paused)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let left = try leftovers(in: directory)
        #expect(left.isEmpty)
        await queue.detach()
        await first.close()

        // A new cable and a new session: the download starts over from the top and finishes.
        phone.behavior.sendDelay = 0
        let second = try open(phone)
        await queue.attach(second)
        let idle = await queue.waitUntilIdle()
        #expect(idle)
        let finished = await state(queue)
        #expect(finished == .finished(.copied(bytes: UInt64(payload.count), to: destination)))
        let stored = try Data(contentsOf: destination)
        #expect(stored == payload)
        await queue.detach()
        await second.close()
    }

    @Test func cancellingADownloadLeavesNothingBehindAndTheRestCarriesOn() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        _ = addSlowPhoto(to: phone)
        let quick = SimulatedMedia.pseudoRandomBytes(count: 9_000, seed: 5)
        phone.addFile(atPath: "Download/quick.bin", data: quick)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withQueue(on: phone) { queue, session in
            let slow = try await session.object(atPath: "DCIM/Camera/slow.jpg")
            let fast = try await session.object(atPath: "Download/quick.bin")
            await queue.add(.download(slow, in: ["DCIM", "Camera"], to: directory.appendingPathComponent("slow.jpg")))
            await queue.add(.download(fast, in: ["Download"], to: directory.appendingPathComponent("quick.bin")))
            let started = await eventually { await state(queue)?.isRunning == true }
            #expect(started)

            let items = await queue.items
            let first = try #require(items.first)
            await queue.cancel(id: first.id)
            let idle = await queue.waitUntilIdle()
            #expect(idle)

            let cancelled = await state(queue)
            let carriedOn = await state(queue, at: 1)
            #expect(cancelled == .cancelled)
            #expect(carriedOn == .finished(.copied(bytes: 9_000, to: directory.appendingPathComponent("quick.bin"))))
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("slow.jpg").path))
            let left = try leftovers(in: directory)
            #expect(left.isEmpty)

            // A cancelled transfer can be started again, and finishes this time.
            phone.behavior.sendDelay = 0
            await queue.retry(id: first.id)
            _ = await queue.waitUntilIdle()
            let again = await state(queue)
            #expect(again == .finished(.copied(bytes: 1_500_000, to: directory.appendingPathComponent("slow.jpg"))))
        }
    }

    @Test func pauseAndResumeAreThePersonsCall() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        _ = addSlowPhoto(to: phone)
        phone.addFile(atPath: "Download/quick.bin", data: SimulatedMedia.pseudoRandomBytes(count: 9_000, seed: 5))
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try await withQueue(on: phone) { queue, session in
            let slow = try await session.object(atPath: "DCIM/Camera/slow.jpg")
            await queue.add(.download(slow, in: ["DCIM", "Camera"], to: directory.appendingPathComponent("slow.jpg")))
            _ = await eventually { await state(queue)?.isRunning == true }

            await queue.pause()
            let paused = await eventually { await state(queue) == .paused(.user) }
            #expect(paused)

            // Something added while paused waits too, and doesn't start by itself.
            let quick = try await session.object(atPath: "Download/quick.bin")
            await queue.add(.download(quick, in: ["Download"], to: directory.appendingPathComponent("quick.bin")))
            try await Task.sleep(for: .milliseconds(150))
            let addedWhilePaused = await state(queue, at: 1)
            #expect(addedWhilePaused == .paused(.user))

            phone.behavior.sendDelay = 0
            await queue.resume()
            let idle = await queue.waitUntilIdle()
            #expect(idle)
            let first = await state(queue)
            let second = await state(queue, at: 1)
            #expect(first == .finished(.copied(bytes: 1_500_000, to: directory.appendingPathComponent("slow.jpg"))))
            #expect(second == .finished(.copied(bytes: 9_000, to: directory.appendingPathComponent("quick.bin"))))
        }
    }

    @Test func reportsProgressAsItGoes() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        _ = addSlowPhoto(to: phone, bytes: 3_000_000, delay: 0.01)
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        let queue = TransferQueue(log: log)
        let session = try open(phone)
        await queue.attach(session)
        let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
        let seen = Recorder<TransferState>()
        let observer = Task {
            for await items in queue.updates {
                if let state = items.first?.state { seen.append(state) }
            }
        }
        await queue.add(.download(object, in: ["DCIM", "Camera"], to: destination))
        let idle = await queue.waitUntilIdle()
        observer.cancel()
        #expect(idle)

        let running = seen.values.filter { $0.isRunning }
        #expect(running.count >= 2)
        let bytes = running.compactMap { state -> UInt64? in
            if case .running(_, let bytes, _) = state { return bytes }
            return nil
        }
        let grows = zip(bytes, bytes.dropFirst()).allSatisfy { $0 < $1 }
        #expect(grows)
        let furthest = running.last?.progress ?? 0
        #expect(furthest > 0.5)
        let ended = seen.values.last?.isSettled == true
        #expect(ended)
        await queue.detach()
        await session.close()
    }

    @Test func remembersUnfinishedTransfersForNextTime() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = QueueStore(fileURL: directory.appendingPathComponent("state/queue.json"), log: log)
        let reference = PhoneFileReference(
            storageID: SimulatedPhone.storageID,
            folderPath: ["DCIM", "Camera"],
            name: "IMG_0001.jpg",
            size: 12_345,
            modified: "20260101T090000",
            isDirectory: false
        )
        let unfinished = Transfer(direction: .download, phone: reference, localURL: directory.appendingPathComponent("photos/IMG_0001.jpg"))

        // With no phone attached, it waits.
        let first = TransferQueue(store: store, log: log)
        await first.add(unfinished)
        let beforeQuitting = await state(first)
        #expect(beforeQuitting == .paused(.phoneDisconnected))

        // The file a download was writing when the app was killed.
        let photos = directory.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let halfWritten = photos.appendingPathComponent(".\(unfinished.id.uuidString.prefix(8)).macmtp-part")
        try Data("half a photo".utf8).write(to: halfWritten)

        let second = TransferQueue(store: store, log: log)
        let restored = await second.items
        #expect(restored.map(\.transfer) == [unfinished])
        let states = restored.map(\.state)
        #expect(states == [.paused(.interrupted)])
        #expect(!FileManager.default.fileExists(atPath: halfWritten.path))

        // Once it's done there's nothing left to remember.
        let phone = SimulatedPhone()
        let session = try open(phone)
        await second.attach(session)
        let idle = await second.waitUntilIdle()
        #expect(idle)
        let expected = try #require(phone.data(atPath: "DCIM/Camera/IMG_0001.jpg"))
        let stored = try Data(contentsOf: unfinished.localURL)
        #expect(stored == expected)
        await second.detach()
        await session.close()

        let third = TransferQueue(store: store, log: log)
        let remembered = await third.items
        #expect(remembered.isEmpty)
    }
}
