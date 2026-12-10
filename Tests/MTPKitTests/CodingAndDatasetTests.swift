import Foundation
import Testing
@testable import MTPKit

@Suite struct ByteCodingTests {
    @Test func roundTripsIntegersStringsAndArrays() throws {
        var writer = MTPByteWriter()
        writer.append(UInt8(0x12))
        writer.append(UInt16(0x1234))
        writer.append(UInt32(0x89AB_CDEF))
        writer.append(UInt64(0x0102_0304_0506_0708))
        writer.append(string: "DCIM/Camera 📷")
        writer.append(string: "")
        writer.append(uint16s: [0x1001, 0x1002])
        writer.append(uint32s: [1, 2, 3])

        var reader = MTPByteReader(writer.bytes)
        let byte = try reader.uint8()
        let short = try reader.uint16()
        let word = try reader.uint32()
        let wide = try reader.uint64()
        let text = try reader.string()
        let empty = try reader.string()
        let codes = try reader.uint16Array()
        let values = try reader.uint32Array()
        #expect(byte == 0x12)
        #expect(short == 0x1234)
        #expect(word == 0x89AB_CDEF)
        #expect(wide == 0x0102_0304_0506_0708)
        #expect(text == "DCIM/Camera 📷")
        #expect(empty == "")
        #expect(codes == [0x1001, 0x1002])
        #expect(values == [1, 2, 3])
        #expect(reader.isAtEnd)
    }

    @Test func littleEndianLayoutMatchesTheSpecification() {
        var writer = MTPByteWriter()
        writer.append(UInt16(0x1001))
        writer.append(UInt32(0x0102_0304))
        #expect(writer.bytes == [0x01, 0x10, 0x04, 0x03, 0x02, 0x01])

        // A string is a count of UTF-16 units including the terminator, the units, then a null unit.
        var text = MTPByteWriter()
        text.append(string: "Aé")
        #expect(text.bytes == [3, 0x41, 0, 0xE9, 0, 0, 0])
    }

    @Test func readingPastTheEndThrows() throws {
        var reader = MTPByteReader([0x01, 0x02])
        let pair = try reader.uint16()
        #expect(pair == 0x0201)
        #expect(throws: MTPDecodeError.self) { try reader.uint8() }
        #expect(throws: MTPDecodeError.self) { try reader.uint32() }
    }

    @Test func rejectsArrayCountsThatExceedTheData() {
        // Claims four 32-bit elements but carries none, as a confused phone might.
        var reader = MTPByteReader([4, 0, 0, 0])
        #expect(throws: MTPDecodeError.self) { try reader.uint32Array() }
    }

    @Test func longStringsAreCappedToWhatTheLengthByteCanHold() throws {
        var writer = MTPByteWriter()
        writer.append(string: String(repeating: "x", count: 400))
        var reader = MTPByteReader(writer.bytes)
        let text = try reader.string()
        #expect(text.count == 254)
        #expect(reader.isAtEnd)
    }
}

@Suite struct DatasetTests {
    /// A DeviceInfo dataset spelled out byte by byte from the specification's field order.
    private let deviceInfoBytes: [UInt8] = [
        100, 0,                                       // standard version
        6, 0, 0, 0,                                   // vendor extension ID
        100, 0,                                       // MTP version
        0,                                            // no extension string
        0, 0,                                         // functional mode
        2, 0, 0, 0, 1, 16, 2, 16,                     // operations: GetDeviceInfo, OpenSession
        1, 0, 0, 0, 2, 64,                            // events: ObjectAdded
        0, 0, 0, 0,                                   // no device properties
        0, 0, 0, 0,                                   // no capture formats
        0, 0, 0, 0,                                   // no playback formats
        7, 71, 0, 111, 0, 111, 0, 103, 0, 108, 0, 101, 0, 0, 0,   // "Google"
        6, 80, 0, 105, 0, 120, 0, 101, 0, 108, 0, 0, 0,           // "Pixel"
        4, 49, 0, 46, 0, 48, 0, 0, 0,                             // "1.0"
        4, 88, 0, 89, 0, 90, 0, 0, 0,                             // "XYZ"
    ]

    @Test func parsesDeviceInfo() throws {
        let info = try MTPDeviceInfo(Data(deviceInfoBytes))
        #expect(info.standardVersion == 100)
        #expect(info.vendorExtensionID == 6)
        #expect(info.functionalMode == 0)
        #expect(info.operations == [0x1001, 0x1002])
        #expect(info.events == [0x4002])
        #expect(info.manufacturer == "Google")
        #expect(info.model == "Pixel")
        #expect(info.deviceVersion == "1.0")
        #expect(info.serialNumber == "XYZ")
        #expect(info.supports(.openSession))
        #expect(!info.supports(.getObject))
    }

    @Test func refusesDeviceInfoThatIsCutShort() {
        #expect(throws: MTPDecodeError.self) { try MTPDeviceInfo(Data(deviceInfoBytes.dropLast(3))) }
    }

    @Test func parsesStorageInfoAndItsReadOnlyFlag() throws {
        func storageInfo(accessCapability: UInt16) throws -> MTPStorageInfo {
            var writer = MTPByteWriter()
            writer.append(UInt16(0x0004))        // storage type
            writer.append(UInt16(0x0002))        // file system type
            writer.append(accessCapability)
            writer.append(UInt64(200))
            writer.append(UInt64(120))
            writer.append(UInt32(50))
            writer.append(string: "Internal shared storage")
            writer.append(string: "")
            return try MTPStorageInfo(Data(writer.bytes))
        }

        let writable = try storageInfo(accessCapability: 0)
        #expect(writable.maxCapacity == 200)
        #expect(writable.freeSpace == 120)
        #expect(writable.description == "Internal shared storage")
        #expect(!writable.isReadOnly)

        let readOnly = try storageInfo(accessCapability: 2)
        #expect(readOnly.isReadOnly)
    }

    @Test func objectInfoSurvivesARoundTrip() throws {
        let taken = Date(timeIntervalSince1970: 1_767_225_600)
        var info = MTPObjectInfo(storageID: 1, format: 0x3801, size: 1_234, parent: 0, filename: "IMG_0001.jpg", created: taken, modified: taken)
        info.imageWidth = 320
        info.imageHeight = 240
        info.imageBitDepth = 24
        let decoded = try MTPObjectInfo(info.encoded())
        #expect(decoded == info)
        #expect(!decoded.isTruncated)
    }

    @Test func objectInfoWithoutTimestampsIsStillUsable() throws {
        var writer = MTPByteWriter()
        writer.append(UInt32(1))          // storage
        writer.append(UInt16(0x3001))     // format: association
        writer.append(UInt16(0))          // protection status
        writer.append(UInt32(0))          // size
        writer.append(UInt16(0))          // thumbnail format
        writer.append(UInt32(0))          // thumbnail size
        writer.append(UInt32(0))          // thumbnail width
        writer.append(UInt32(0))          // thumbnail height
        writer.append(UInt32(0))          // image width
        writer.append(UInt32(0))          // image height
        writer.append(UInt32(0))          // image bit depth
        writer.append(UInt32(0))          // parent
        writer.append(UInt16(1))          // association type: folder
        writer.append(UInt32(0))          // association description
        writer.append(UInt32(0))          // sequence number
        writer.append(string: "DCIM")     // name; the phone stops here

        let info = try MTPObjectInfo(Data(writer.bytes))
        #expect(info.filename == "DCIM")
        #expect(info.associationType == 1)
        #expect(info.dateCreated.isEmpty)
        #expect(info.isTruncated)
    }

    @Test func datesParseTheWayPhonesWriteThem() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let local = try #require(MTPDateString.parse("20260105T101500"))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: local)
        #expect(parts.year == 2026)
        #expect(parts.month == 1)
        #expect(parts.day == 5)
        #expect(parts.hour == 10)
        #expect(parts.minute == 15)
        #expect(parts.second == 0)

        // A trailing Z marks UTC, which some cameras write.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let marked = try #require(MTPDateString.parse("20260105T101500.123Z"))
        #expect(utc.component(.hour, from: marked) == 10)

        // Without the mark, the same text can be read as UTC through a quirk.
        let byQuirk = try #require(MTPDateString.parse("20260105T101500", asUTC: true))
        #expect(utc.component(.hour, from: byQuirk) == 10)

        #expect(MTPDateString.parse("not a date") == nil)
        #expect(MTPDateString.parse("2026010") == nil)
    }

    @Test func formatRoundTripsThroughText() {
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        let text = MTPDateString.format(date)
        #expect(text.count == 15)
        #expect(MTPDateString.parse(text, asUTC: false).map { abs($0.timeIntervalSince(date)) < 1 } == true)
    }

    @Test func classifiesObjectsByFormatCodeThenFileExtension() {
        typealias Format = MTPObjectFormat
        #expect(Format.kind(of: 0x3001, fileName: "anything") == .folder)
        #expect(Format.kind(of: 0x3801, fileName: "IMG_0001.jpg") == .image)
        #expect(Format.kind(of: 0xB982, fileName: "clip.mp4") == .video)
        // Android reports a generic code for anything outside its own table.
        #expect(Format.kind(of: 0x3000, fileName: "clip.webm") == .video)
        #expect(Format.kind(of: 0x3800, fileName: "shot.heic") == .image)
        #expect(Format.kind(of: 0x3000, fileName: "notes.pdf") == .other)
    }

    @Test func picksUploadFormatCodesTheWayAndroidDoes() {
        typealias Format = MTPObjectFormat
        #expect(Format.uploadCode(forFileName: "photo.JPG") == Format.exifJPEG.rawValue)
        #expect(Format.uploadCode(forFileName: "clip.mp4") == Format.mp4Container.rawValue)
        #expect(Format.uploadCode(forFileName: "song.mp3") == Format.mp3.rawValue)
        #expect(Format.uploadCode(forFileName: "page.html") == Format.html.rawValue)
        #expect(Format.uploadCode(forFileName: "mystery.xyz") == Format.undefined.rawValue)
        #expect(Format.uploadCode(forFileName: "noextension") == Format.undefined.rawValue)
    }

    @Test func refusalsCarryAdviceWhenThereIsSomethingToDo() {
        #expect(MTPResponseCode.storeFull.advice == "The phone is out of storage space.")
        #expect(MTPResponseCode.ok.advice == nil)
        #expect(MTPResponseCode.name(for: 0x2001) == "OK")
        #expect(MTPResponseCode.name(for: 0xBEEF) == "0xBEEF")
    }

    @Test func phoneNamesDropWhatAndroidRejects() {
        #expect(PhoneName.sanitized("a/b.jpg") == "a-b.jpg")
        #expect(PhoneName.sanitized("..") == "file")
        #expect(PhoneName.sanitized("") == "file")
        #expect(PhoneName.sanitized("photo 1.jpg") == "photo 1.jpg")
    }
}
