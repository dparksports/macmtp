import CryptoKit
import Foundation
import Testing

import MTPKit
import SupportKit
import TransferKit

@Suite struct DiagnosticsExportTests {
    @Test func takesOutWhatWouldIdentifyAPerson() {
        let text = """
        opened /Users/alice/Pictures/IMG_0001.jpg
        wrote /var/folders/j9/9xj29wh56j32yhdjrk65p49m0000gn/T/macmtp-tests-123/x.macmtp-part
        saved to /Volumes/Alice's Backup/photos
        home is \(NSHomeDirectory())/Library/Application Support/MacMTP
        serial ABCDEF0123 here, and abcdef0123 which is not one
        an ab, too short to be worth hiding
        """
        let redacted = DiagnosticsExport.redacting(text, serials: ["ABCDEF0123", "ab"], volumeNames: ["Alice's Backup", "Time Machine"])
        #expect(redacted.contains("/Users/<user>/Pictures/IMG_0001.jpg"))
        #expect(redacted.contains("/var/folders/<temporary>/macmtp-tests-123/x.macmtp-part"))
        #expect(redacted.contains("/Volumes/<disk>/photos"))
        #expect(redacted.contains("home is ~/Library/Application Support/MacMTP"))
        #expect(redacted.contains("serial <serial> here"))
        #expect(!redacted.contains("ABCDEF0123"))
        #expect(redacted.contains("abcdef0123"))
        // File names stay: they're what makes a log useful.
        #expect(redacted.contains("IMG_0001.jpg"))
        // A disk that isn't mounted now can't be named exactly, so only a fragment of it is left.
        let gone = DiagnosticsExport.redacting("at /Volumes/Old Disk 4/photos", serials: [])
        #expect(gone == "at /Volumes/<disk> Disk 4/photos")
    }

    @Test func describesTheSituation() async throws {
        let phone = SimulatedPhone()
        let session = try PhoneSession.open(transport: phone.makeTransport(), log: DiagnosticsLog(echoToStderr: false))
        let link = PhoneConnector.Link.connected(session, .pretendPhone(registryID: 7))
        let device = USBDevice.pretendPhone(registryID: 9, serial: "SECRET0123", openIn: ["pid 431, ptpcamera"])
        let reference = PhoneFileReference(
            storageID: 1, folderPath: ["DCIM", "Camera"], name: "IMG_0001.jpg", size: 10, modified: nil, isDirectory: false
        )
        let transfer = Transfer(direction: .download, phone: reference, localURL: URL(fileURLWithPath: "/Users/alice/Photos/IMG_0001.jpg"))
        let log = DiagnosticsLog(echoToStderr: false)
        log.info("mtp", "Session open with \(session.info.model) serial SECRET0123")

        let text = DiagnosticsExport.text(
            .init(
                appVersion: "0.1.0",
                devices: [device],
                link: link,
                queue: [QueueEntry(transfer: transfer, state: .paused(.phoneDisconnected))],
                log: log.snapshot()
            ),
            volumeNames: []
        )
        #expect(text.hasPrefix("MacMTP diagnostics"))
        #expect(text.contains("MacMTP 0.1.0 on"))
        #expect(text.contains("USB devices: 1"))
        #expect(text.contains("open in ptpcamera"))
        #expect(text.contains("Connection: connected to Google Pixel 9 (pretend)"))
        #expect(text.contains("Transfers: 1"))
        #expect(text.contains("download DCIM/Camera/IMG_0001.jpg -> /Users/<user>/Photos/IMG_0001.jpg: paused: Waiting for the phone to be connected."))
        #expect(text.contains("/Users/<user>/Photos/IMG_0001.jpg"))
        // The serial number is nowhere in it, not in the device line and not in the log.
        #expect(!text.contains("SECRET0123"))
        await session.close()
    }

    @Test func describesEachWayATransferCanStand() {
        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        let lines: [(TransferState, String)] = [
            (.waiting, "waiting"),
            (.running(progress: 0.5, bytes: 50, total: 100), "50%, 50 of 100 bytes"),
            (.running(progress: 0, bytes: 50, total: nil), "0%, 50 of ? bytes"),
            (.paused(.phoneFull), "paused: The phone is out of space."),
            (.finished(.copied(bytes: 100, to: url)), "finished, 100 bytes to /tmp/a.jpg"),
            (.finished(.skipped(.alreadyOnPhone)), "skipped, the phone already had it"),
            (.failed(.localFileMissing), "failed: The file isn't on this Mac any more."),
            (.cancelled, "cancelled"),
        ]
        for (state, expected) in lines {
            #expect(DiagnosticsExport.describe(state) == expected)
        }
    }
}

@Suite struct QuirksCatalogTests {
    private func deviceInfo(model: String) throws -> MTPDeviceInfo {
        var writer = MTPByteWriter()
        writer.append(UInt16(100))
        writer.append(UInt32(6))
        writer.append(UInt16(100))
        writer.append(string: "microsoft.com: 1.0;")
        writer.append(UInt16(0))
        writer.append(uint16s: [0x1001, 0x1002])
        writer.append(uint16s: [])
        writer.append(uint16s: [])
        writer.append(uint16s: [])
        writer.append(uint16s: [])
        writer.append(string: "Google")
        writer.append(string: model)
        writer.append(string: "1.0")
        writer.append(string: "XYZ")
        return try MTPDeviceInfo(Data(writer.bytes))
    }

    @Test func appliesTheRulesThatMatchThisPhone() throws {
        var slow = DeviceQuirks()
        slow.responseTimeout = 60
        var utc = DeviceQuirks()
        utc.datesAreUTC = true
        let catalog = QuirksCatalog(version: 3, issued: Date(timeIntervalSince1970: 1_767_225_600), rules: [
            QuirkRule(vendorID: 0x18D1, quirks: slow, note: "seen on a Pixel 9"),
            QuirkRule(model: "pixel 8", quirks: utc, note: "seen on a Pixel 8 Pro"),
            QuirkRule(vendorID: 0x04E8, quirks: DeviceQuirks(), note: "seen on a Galaxy"),
        ])
        let pixel = USBDevice.pretendPhone()

        let eight = catalog.quirks(for: pixel, info: try deviceInfo(model: "Pixel 8 Pro"))
        #expect(eight.responseTimeout == 60)
        #expect(eight.datesAreUTC)
        let nine = catalog.quirks(for: pixel, info: try deviceInfo(model: "Pixel 9"))
        #expect(nine.responseTimeout == 60)
        #expect(!nine.datesAreUTC)
        // Without a registry entry, a rule that needs one can't apply.
        let unknown = catalog.quirks(for: nil, info: try deviceInfo(model: "Pixel 8"))
        #expect(unknown.responseTimeout == nil)
        #expect(unknown.datesAreUTC)

        // Nothing ships as a rule until it has been seen on a real phone.
        #expect(QuirksCatalog.builtIn.rules.isEmpty)
        #expect(QuirksCatalog.builtIn.quirks(for: pixel, info: try deviceInfo(model: "Pixel 9")) == DeviceQuirks())
    }

    @Test func onlyTrustsATableThatWasSignedAndUntouched() throws {
        let (secret, publicKey) = QuirksKeys.makePair()
        let verifier = QuirksVerifier(publicKey: publicKey)
        let catalog = QuirksCatalog(
            version: 2,
            issued: Date(timeIntervalSince1970: 1_767_225_600),
            goodUntil: Date(timeIntervalSince1970: 1_800_000_000),
            rules: [QuirkRule(model: "Pixel", quirks: DeviceQuirks(), note: "example")]
        )
        let envelope = try QuirksVerifier.signedEnvelope(for: catalog, privateKey: secret)
        let opened = try verifier.catalog(fromEnvelope: envelope)
        #expect(opened == catalog)

        // One byte changed anywhere in the table.
        let sealed = try JSONDecoder().decode(SignedQuirksCatalog.self, from: envelope)
        var payload = sealed.payload
        payload[payload.startIndex] ^= 0x01
        let resealed = try JSONEncoder().encode(SignedQuirksCatalog(payload: payload, signature: sealed.signature))
        #expect(throws: QuirksSignatureError.notSignedProperly) { try verifier.catalog(fromEnvelope: resealed) }

        // Signed, but by someone else.
        let (stranger, _) = QuirksKeys.makePair()
        let foreign = try QuirksVerifier.signedEnvelope(for: catalog, privateKey: stranger)
        #expect(throws: QuirksSignatureError.notSignedProperly) { try verifier.catalog(fromEnvelope: foreign) }

        #expect(throws: QuirksSignatureError.unreadable) { try verifier.catalog(fromEnvelope: Data("not json".utf8)) }
    }

    @Test func keysSurviveBeingWrittenAsHex() throws {
        let (secret, publicKey) = QuirksKeys.makePair()
        let hex = QuirksKeys.hex(publicKey.rawRepresentation)
        #expect(hex.count == 64)
        let restored = try Curve25519.Signing.PublicKey(rawRepresentation: QuirksKeys.data(fromHex: hex) ?? Data())
        let verifier = QuirksVerifier(publicKey: restored)
        let catalog = QuirksCatalog(version: 1, issued: Date(timeIntervalSince1970: 0), rules: [])
        let envelope = try QuirksVerifier.signedEnvelope(for: catalog, privateKey: secret)
        let verified = try verifier.catalog(fromEnvelope: envelope)
        #expect(verified == catalog)
        #expect(QuirksKeys.data(fromHex: "abc") == nil)
        #expect(QuirksKeys.data(fromHex: "zz") == nil)
    }

    @Test func adoptsANewerSignedTableAndRemembersIt() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (secret, publicKey) = QuirksKeys.makePair()
        let verifier = QuirksVerifier(publicKey: publicKey)
        let file = directory.appendingPathComponent("MacMTP/quirks.json")
        let log = DiagnosticsLog(echoToStderr: false)
        let issued = Date(timeIntervalSince1970: 1_767_225_600)

        func served(_ version: Int) throws -> URL {
            var utc = DeviceQuirks()
            utc.datesAreUTC = true
            let catalog = QuirksCatalog(version: version, issued: issued, rules: [QuirkRule(quirks: utc, note: "example")])
            let envelope = try QuirksVerifier.signedEnvelope(for: catalog, privateKey: secret)
            let url = directory.appendingPathComponent("served-\(version)-\(UUID().uuidString).json")
            try envelope.write(to: url)
            return url
        }

        let store = QuirksStore(verifier: verifier, fileURL: file, log: log)
        let adopted = try await store.update(from: served(2))
        let afterAdopting = await store.catalog
        #expect(adopted)
        #expect(afterAdopting.version == 2)
        #expect(afterAdopting.rules.first?.quirks.datesAreUTC == true)

        // The same table again changes nothing, and an older one is refused even when signed.
        let same = try await store.update(from: served(2))
        let older = try await store.update(from: served(1))
        let unchanged = await store.catalog
        #expect(!same)
        #expect(!older)
        #expect(unchanged.version == 2)

        // A newer table signed by someone else is an error, and changes nothing.
        let (stranger, _) = QuirksKeys.makePair()
        let forged = try QuirksVerifier.signedEnvelope(
            for: QuirksCatalog(version: 9, issued: issued, rules: []),
            privateKey: stranger
        )
        let forgedURL = directory.appendingPathComponent("forged.json")
        try forged.write(to: forgedURL)
        await #expect(throws: QuirksSignatureError.self) { try await store.update(from: forgedURL) }
        let stillOurs = await store.catalog
        #expect(stillOurs.version == 2)

        // What was adopted is on disk, and is what the next launch starts from.
        let relaunched = QuirksStore(verifier: verifier, fileURL: file, log: log)
        let remembered = await relaunched.catalog
        #expect(remembered.version == 2)
        let quirks = await relaunched.quirks(for: .pretendPhone(), info: try deviceInfo(model: "Pixel 9"))
        #expect(quirks.datesAreUTC)
    }

    @Test func fallsBackToWhatShipsWhenTheSavedTableIsNoGood() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (secret, publicKey) = QuirksKeys.makePair()
        let verifier = QuirksVerifier(publicKey: publicKey)
        let file = directory.appendingPathComponent("quirks.json")
        let issued = Date(timeIntervalSince1970: 1_767_225_600)

        // A proper table that was accepted earlier is what the next launch starts from.
        let catalog = QuirksCatalog(version: 5, issued: issued, rules: [])
        try QuirksVerifier.signedEnvelope(for: catalog, privateKey: secret).write(to: file)
        let relaunched = QuirksStore(verifier: verifier, fileURL: file, log: DiagnosticsLog(echoToStderr: false))
        let pickedUp = await relaunched.catalog
        #expect(pickedUp == catalog)

        // One changed on the disk since then isn't.
        let envelope = try QuirksVerifier.signedEnvelope(for: catalog, privateKey: secret)
        let opened = try JSONDecoder().decode(SignedQuirksCatalog.self, from: envelope)
        var payload = opened.payload
        payload[payload.startIndex] ^= 0x01
        try JSONEncoder().encode(SignedQuirksCatalog(payload: payload, signature: opened.signature)).write(to: file)
        let refused = QuirksStore(verifier: verifier, fileURL: file, log: DiagnosticsLog(echoToStderr: false))
        let fellBack = await refused.catalog
        #expect(fellBack == .builtIn)

        // Nor is a file that isn't a table at all.
        try Data("garbage".utf8).write(to: file)
        let none = QuirksStore(verifier: verifier, fileURL: file, log: DiagnosticsLog(echoToStderr: false))
        let clean = await none.catalog
        #expect(clean == .builtIn)
    }

    @Test func withoutAKeyThereIsNothingToCheckAgainst() async throws {
        let directory = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (secret, _) = QuirksKeys.makePair()
        let envelope = try QuirksVerifier.signedEnvelope(
            for: QuirksCatalog(version: 9, issued: Date(timeIntervalSince1970: 1_767_225_600), rules: []),
            privateKey: secret
        )
        let url = directory.appendingPathComponent("quirks.json")
        try envelope.write(to: url)
        let store = QuirksStore(log: DiagnosticsLog(echoToStderr: false))
        await #expect(throws: QuirksStoreError.noPublicKey) { try await store.update(from: url) }
    }
}
