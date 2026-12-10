import Foundation
import Testing
@testable import MTPKit

/// Session behaviour the transfer layer leans on.
@Suite struct SessionRobustnessTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    @Test func closingASessionDoesntWaitOutATransferThatIsBlocked() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.behavior.sendDelay = 0.02
        phone.addFile(
            atPath: "DCIM/Camera/slow.jpg",
            data: SimulatedMedia.pseudoRandomBytes(count: 2_000_000, seed: 71),
            format: MTPObjectFormat.exifJPEG.rawValue
        )
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("slow.jpg")

        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        let object = try await session.object(atPath: "DCIM/Camera/slow.jpg")
        let download = Task { try await session.download(object, to: destination) }
        let started = await waitUntil { fileSize(destination) > 0 }
        #expect(started)

        // Sending the rest takes 0.6 s, so a close that waited for it would be obvious.
        let closedAt = Date()
        await session.close()
        let closingTime = Date().timeIntervalSince(closedAt)
        #expect(closingTime < 0.3)
        await #expect(throws: (any Error).self) { try await download.value }
        let ready = await session.isReady
        #expect(!ready)
    }

    @Test func createsAFolderPathThatIsMissing() async throws {
        let phone = SimulatedPhone()
        let before = phone.objectCount
        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        do {
            let folder = try await session.ensureFolder(atPath: "Download/MacMTP/2026")
            #expect(folder.isDirectory)
            #expect(phone.contains(path: "Download/MacMTP/2026"))
            // The "Download" that was already there was used, not duplicated.
            #expect(phone.objectCount == before + 2)

            // Asking again finds the same folder, whatever the case.
            let again = try await session.ensureFolder(atPath: "download/macmtp/2026")
            #expect(again.handle == folder.handle)
            #expect(phone.objectCount == before + 2)

            // The top level of a storage counts as a folder too.
            let root = try await session.ensureFolder(atPath: "")
            #expect(root.handle == PhoneObject.root)
            #expect(root.isDirectory)
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }
}

/// What the first real phone showed: https://github.com/dparksports/macmtp/releases/tag/v0.1.0
/// was built without one, and the first one attached had three things to teach.
@Suite struct WhatARealPhoneTaughtTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    @Test func usesTheStorageIDThePhoneSaysNotAGuess() async throws {
        // Android picks a random high half for storage IDs at boot and counts from one in the
        // low half. The first real phone sent that shape, and a guess of 1 was refused.
        #expect(SimulatedPhone.storageID != 1)
        try await withSession(on: SimulatedPhone()) { session in
            let storages = try await session.storages()
            #expect(storages.map(\.id) == [SimulatedPhone.storageID])
            // Not naming a storage means "the phone's main one", whatever its ID turns out to be.
            let root = try await session.list()
            #expect(Set(root.map(\.name)) == ["DCIM", "Pictures", "Music", "Download"])
            let notes = try await session.object(atPath: "Download/notes.txt")
            #expect(notes.storageID == SimulatedPhone.storageID)
            let downloads = try await session.list(storage: PhoneStorage.primary)
            #expect(downloads.count == 4)
        }
    }

    @Test func saysWhenThePhoneIsSharingNoStorage() async throws {
        let phone = SimulatedPhone(includeSampleContent: false)
        phone.sharedStorageID = nil
        try await withSession(on: phone) { session in
            // The session opens; it's the storage that's missing.
            let storages = try await session.storages()
            #expect(storages.isEmpty)
            do {
                _ = try await session.list()
                Issue.record("A phone with no storage shouldn't have listed anything")
            } catch let error as MTPError {
                #expect(error == .storageUnavailable)
                #expect(error.errorDescription?.contains("Unlock") == true)
            }
            do {
                _ = try await session.object(atPath: "DCIM/Camera/IMG_0001.jpg")
                Issue.record("Looking something up should have failed the same way")
            } catch let error as MTPError {
                #expect(error == .storageUnavailable)
            }
            // Once the phone is unlocked, the same session carries on without being reopened.
            phone.sharedStorageID = SimulatedPhone.storageID
            let root = try await session.list()
            #expect(root.isEmpty)
        }
    }

    @Test func carriesOnWithoutChangeNotificationsWhenTheEventPipeIsUnusable() async throws {
        let phone = SimulatedPhone()
        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        let ended = Recorder()
        let watcher = Task {
            for await _ in session.events {}
            ended.append("ended")
        }
        defer {
            watcher.cancel()
        }
        phone.breakEventPipe()
        let gaveUp = await waitUntil { log.snapshot().contains { $0.message.hasPrefix("Not listening") } }
        #expect(gaveUp)
        // The session is as good as before; only the announcements are gone.
        let ready = await session.isReady
        #expect(ready)
        #expect(ended.values.isEmpty)
        let root = try await session.list()
        #expect(root.count == 4)
        await session.close()
        let closedAfter = await waitUntil { !ended.values.isEmpty }
        #expect(closedAfter)
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        func append(_ value: String) {
            lock.lock()
            stored.append(value)
            lock.unlock()
        }
    }

    private func withSession(
        on phone: SimulatedPhone,
        _ body: (PhoneSession) async throws -> Void
    ) async throws {
        let session = try PhoneSession.open(transport: phone.makeTransport(), log: log)
        do {
            try await body(session)
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }
}
