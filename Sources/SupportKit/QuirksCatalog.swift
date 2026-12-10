import CryptoKit
import Foundation

import MTPKit

/// One way a family of phones differs from the specification, and which phones it applies to.
public struct QuirkRule: Codable, Sendable, Equatable {
    public var vendorID: UInt16?
    public var productID: UInt16?
    /// Matched anywhere in the model the phone reports for itself, ignoring case: "Pixel 8".
    public var model: String?
    public var quirks: DeviceQuirks
    /// Which phone showed the behaviour and what was seen. Every rule should have one.
    public var note: String?

    public init(vendorID: UInt16? = nil, productID: UInt16? = nil, model: String? = nil, quirks: DeviceQuirks, note: String? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.model = model
        self.quirks = quirks
        self.note = note
    }

    /// A rule with nothing set applies to every phone.
    public func matches(device: USBDevice?, info: MTPDeviceInfo) -> Bool {
        if let vendorID {
            guard let device, device.vendorID == vendorID else { return false }
        }
        if let productID {
            guard let device, device.productID == productID else { return false }
        }
        if let model, info.model.range(of: model, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
            return false
        }
        return true
    }
}

/// The table of rules in use.
public struct QuirksCatalog: Codable, Sendable, Equatable {
    public var version: Int
    public var issued: Date
    /// After this, a newer catalog should be fetched. One past it is still used in the meantime.
    public var goodUntil: Date?
    public var rules: [QuirkRule]

    public init(version: Int, issued: Date, goodUntil: Date? = nil, rules: [QuirkRule]) {
        self.version = version
        self.issued = issued
        self.goodUntil = goodUntil
        self.rules = rules
    }

    /// What ships with the app. Empty on purpose.
    ///
    /// A rule belongs here only once the behaviour has been seen on the actual phone, with a
    /// note saying which phone and what was seen. Guesses about models nobody has tried make
    /// things worse for exactly the people a quirks table is meant to help.
    public static let builtIn = QuirksCatalog(version: 1, issued: Date(timeIntervalSince1970: 0), rules: [])

    /// Everything that applies to this phone, in the order the rules are listed, so a later
    /// rule can build on an earlier one.
    public func quirks(for device: USBDevice?, info: MTPDeviceInfo) -> DeviceQuirks {
        rules.filter { $0.matches(device: device, info: info) }.reduce(DeviceQuirks()) { $0.merging($1.quirks) }
    }

    public var isStale: Bool {
        goodUntil.map { Date() > $0 } ?? false
    }
}

/// A catalog and the signature over its exact bytes.
///
/// The signature covers the bytes as they're carried here, so nothing depends on two programs
/// formatting JSON the same way: a byte that changes is a signature that stops matching.
public struct SignedQuirksCatalog: Codable, Equatable, Sendable {
    /// Base64 of the catalog's JSON, exactly as signed.
    public let payload: Data
    /// Base64 of an Ed25519 signature over those bytes.
    public let signature: Data

    public init(payload: Data, signature: Data) {
        self.payload = payload
        self.signature = signature
    }
}

public enum QuirksSignatureError: Error, Equatable, LocalizedError {
    /// Not an envelope at all, or not a catalog inside.
    case unreadable
    /// Signed, but not by the key this app trusts.
    case notSignedProperly

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "The quirks table isn't in a form this version can read."
        case .notSignedProperly: return "The quirks table wasn't signed with the key MacMTP trusts, so it was ignored."
        }
    }
}

public enum QuirksStoreError: Error, Equatable, LocalizedError {
    /// This build has no public key, so there's nothing to check a signature against.
    case noPublicKey
    case couldNotFetch(Int)

    public var errorDescription: String? {
        switch self {
        case .noPublicKey: return "This build can't check signed quirks tables."
        case .couldNotFetch(let status): return "The quirks table couldn't be fetched (HTTP \(status))."
        }
    }
}

/// Checks that a quirks table really came from whoever holds the private key.
public struct QuirksVerifier: Sendable {
    public let publicKey: Curve25519.Signing.PublicKey

    public init(publicKey: Curve25519.Signing.PublicKey) {
        self.publicKey = publicKey
    }

    /// The catalog inside `envelope`, if it was signed by the holder of the private key and
    /// nothing in it has changed since.
    public func catalog(fromEnvelope envelope: Data) throws -> QuirksCatalog {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let signed = try? decoder.decode(SignedQuirksCatalog.self, from: envelope) else {
            throw QuirksSignatureError.unreadable
        }
        guard publicKey.isValidSignature(signed.signature, for: signed.payload) else {
            throw QuirksSignatureError.notSignedProperly
        }
        guard let catalog = try? decoder.decode(QuirksCatalog.self, from: signed.payload) else {
            throw QuirksSignatureError.unreadable
        }
        return catalog
    }

    /// Makes an envelope for `catalog`. For whoever publishes catalogs, never shipped in the app.
    public static func signedEnvelope(for catalog: QuirksCatalog, privateKey: Curve25519.Signing.PrivateKey) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(catalog)
        let signature = try privateKey.signature(for: payload)
        return try encoder.encode(SignedQuirksCatalog(payload: payload, signature: signature))
    }
}

/// Key handling for whoever publishes catalogs. The private half stays with them.
public enum QuirksKeys {
    public static func makePair() -> (secret: Curve25519.Signing.PrivateKey, public: Curve25519.Signing.PublicKey) {
        let secret = Curve25519.Signing.PrivateKey()
        return (secret, secret.publicKey)
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func data(fromHex text: String) -> Data? {
        guard text.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}

/// Holds the quirks table in use, and swaps in a newer one that's been signed properly.
public actor QuirksStore {
    private var current: QuirksCatalog
    private let builtIn: QuirksCatalog
    private let verifier: QuirksVerifier?
    private let fileURL: URL?
    private let log: DiagnosticsLog

    /// With no `verifier`, signed updates can't be checked and only `builtIn` is ever used.
    public init(
        builtIn: QuirksCatalog = .builtIn,
        verifier: QuirksVerifier? = nil,
        fileURL: URL? = nil,
        log: DiagnosticsLog = .shared
    ) {
        current = builtIn
        self.builtIn = builtIn
        self.verifier = verifier
        self.fileURL = fileURL
        self.log = log

        // A table accepted earlier was checked when it was accepted. Check it again in case the
        // file was changed on disk since.
        guard let fileURL, let verifier, let envelope = try? Data(contentsOf: fileURL) else { return }
        do {
            let saved = try verifier.catalog(fromEnvelope: envelope)
            guard saved.version >= builtIn.version else { return }
            current = saved
        } catch {
            log.warning("quirks", "Ignored the saved quirks table: \(error.localizedDescription)")
        }
    }

    public var catalog: QuirksCatalog { current }

    public func quirks(for device: USBDevice?, info: MTPDeviceInfo) -> DeviceQuirks {
        current.quirks(for: device, info: info)
    }

    /// Fetches `url`, checks the signature, and adopts the table if it's newer than this one.
    /// Returns whether anything changed.
    @discardableResult
    public func update(from url: URL, session: URLSession = .shared) async throws -> Bool {
        guard let verifier else { throw QuirksStoreError.noPublicKey }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw QuirksStoreError.couldNotFetch(http.statusCode)
        }
        let fetched = try verifier.catalog(fromEnvelope: data)
        // Older isn't taken even when signed: one that's been replaced was replaced for a reason.
        guard fetched.version > current.version else { return false }
        current = fetched
        if let fileURL {
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                log.error("quirks", "Couldn't save the quirks table: \(error.localizedDescription)")
            }
        }
        log.info("quirks", "Adopted quirks table version \(fetched.version) with \(fetched.rules.count) rule(s)")
        return true
    }
}
