import Foundation
import Testing

import MTPKit
import TransferKit

@Suite struct TransferModelTests {
    @Test func numbersDuplicatesTheWayFinderDoes() {
        let taken: Set<String> = ["Photo 2.jpg", "Photo 3.jpg"]
        #expect(numberedName("Photo.jpg", isTaken: taken.contains) == "Photo 4.jpg")
        #expect(numberedName("notes", isTaken: { _ in false }) == "notes 2")
        // A name that is all extension, like ".gitignore", stays that way.
        #expect(numberedName(".hidden", isTaken: { _ in false }) == ".hidden 2")

        let url = URL(fileURLWithPath: "/tmp/Photos/IMG_0001.jpg")
        let free = url.numberedDuplicate(isTaken: { _ in false })
        #expect(free == URL(fileURLWithPath: "/tmp/Photos/IMG_0001 2.jpg"))
        let next = url.numberedDuplicate(isTaken: { $0.lastPathComponent == "IMG_0001 2.jpg" })
        #expect(next == URL(fileURLWithPath: "/tmp/Photos/IMG_0001 3.jpg"))
    }

    @Test func aTransferSurvivesBeingSavedAndRestored() throws {
        let reference = PhoneFileReference(
            storageID: SimulatedPhone.storageID,
            folderPath: ["DCIM", "Camera"],
            name: "IMG_0001.jpg",
            size: 1_234,
            modified: "20260101T090000",
            isDirectory: false
        )
        #expect(reference.path == "DCIM/Camera/IMG_0001.jpg")
        let transfer = Transfer(
            direction: .download,
            phone: reference,
            localURL: URL(fileURLWithPath: "/Users/example/Pictures/IMG_0001.jpg")
        )
        let data = try JSONEncoder().encode(transfer)
        let restored = try JSONDecoder().decode(Transfer.self, from: data)
        #expect(restored == transfer)
        // Meant to be readable by a person with a text editor.
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("IMG_0001.jpg"))
    }

    @Test func anUnreadableSavedListIsKeptAsideAndStartsEmpty() throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("MacMTP/queue.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: file)

        let store = QueueStore(fileURL: file, log: DiagnosticsLog(echoToStderr: false))
        #expect(store.load().isEmpty)
        // The unreadable file is kept next to where it was, not written over.
        let aside = file.appendingPathExtension("unreadable")
        let kept = try String(contentsOf: aside, encoding: .utf8)
        #expect(kept == "{not json")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
