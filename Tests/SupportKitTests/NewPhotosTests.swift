import Foundation
import Testing

import MTPKit
import SupportKit

@Suite struct NewPhotosTests {
    private let log = DiagnosticsLog(echoToStderr: false)

    @Test func gathersThePhotoFoldersOneLevelDeep() async throws {
        let session = try PhoneSession.open(transport: SimulatedPhone().makeTransport(), log: log)
        let candidates = try await NewPhotos.gather(from: session)
        await session.close()

        // Ten photos and a video in DCIM/Camera, and a screenshot in Pictures/Screenshots. The
        // phone's hidden thumbnail folder is passed over.
        #expect(candidates.count == 12)
        let folders = Set(candidates.map { $0.folderPath.joined(separator: "/") })
        #expect(folders == ["DCIM/Camera", "Pictures/Screenshots"])
        let allAreMedia = candidates.allSatisfy { $0.object.isImage || $0.object.isVideo }
        #expect(allAreMedia)
    }

    @Test func picksWhatHasntBeenBroughtOverOldestFirst() async throws {
        let session = try PhoneSession.open(transport: SimulatedPhone().makeTransport(), log: log)
        let candidates = try await NewPhotos.gather(from: session)
        await session.close()

        var index = PhotoIndex()
        let everything = NewPhotos.select(candidates, importedBy: index, phone: "one phone")
        #expect(everything.count == 12)
        let dates = everything.compactMap { $0.object.modified }
        #expect(dates.count == 12)
        let oldestFirst = zip(dates, dates.dropFirst()).allSatisfy { $0 <= $1 }
        #expect(oldestFirst)
        let photosOnly = NewPhotos.select(candidates, importedBy: index, phone: "one phone", includeVideos: false)
        #expect(photosOnly.count == 11)

        // Once three have been brought over, they aren't new any more.
        index.markImported(everything.prefix(3).map { $0.object.fingerprint }, from: "one phone")
        #expect(index.count(for: "one phone") == 3)
        let rest = NewPhotos.select(candidates, importedBy: index, phone: "one phone")
        #expect(rest.count == 9)
        // The same photos on another phone are that phone's to bring over.
        let elsewhere = NewPhotos.select(candidates, importedBy: index, phone: "other phone")
        #expect(elsewhere.count == 12)
        index.forget("one phone")
        #expect(NewPhotos.select(candidates, importedBy: index, phone: "one phone").count == 12)
    }

    @Test func remembersAcrossLaunches() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try PhoneSession.open(transport: SimulatedPhone().makeTransport(), log: log)
        let candidates = try await NewPhotos.gather(from: session)
        await session.close()

        var index = PhotoIndex()
        index.markImported(candidates.prefix(5).map { $0.object.fingerprint }, from: "phone")
        let data = try JSONEncoder().encode(index)
        let restored = try JSONDecoder().decode(PhotoIndex.self, from: data)
        #expect(restored == index)

        let store = PhotoIndexStore(fileURL: directory.appendingPathComponent("MacMTP/photos.json"))
        store.save(index)
        let fromDisk = store.load()
        #expect(fromDisk == index)
        #expect(NewPhotos.select(candidates, importedBy: fromDisk, phone: "phone").count == 7)
        // A missing or unreadable file starts clean rather than failing.
        #expect(PhotoIndexStore(fileURL: directory.appendingPathComponent("nowhere.json")).load() == PhotoIndex())
    }

    @Test func labelsAPhoneWithoutNamingIt() {
        let label = PhotoIndex.phoneLabel(vendorID: 0x18D1, productID: 0x4EE1, model: "Pixel 9", serial: "ABC123")
        #expect(label.count == 16)
        #expect(label == PhotoIndex.phoneLabel(vendorID: 0x18D1, productID: 0x4EE1, model: "Pixel 9", serial: "ABC123"))
        #expect(label != PhotoIndex.phoneLabel(vendorID: 0x18D1, productID: 0x4EE1, model: "Pixel 9", serial: "ABC124"))
        #expect(!label.contains("ABC123"))
    }
}
