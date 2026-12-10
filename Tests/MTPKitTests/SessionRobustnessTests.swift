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
