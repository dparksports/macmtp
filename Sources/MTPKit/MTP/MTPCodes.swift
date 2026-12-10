import Foundation

/// The four container types that travel over the bulk pipes.
public enum MTPContainerType: UInt16, Sendable {
    case command = 1
    case data = 2
    case response = 3
    case event = 4
}

/// MTP operations (request codes) this app sends. Values follow the MTP and PTP specifications.
public enum MTPOperation: UInt16, Sendable, CaseIterable {
    case getDeviceInfo = 0x1001
    case openSession = 0x1002
    case closeSession = 0x1003
    case getStorageIDs = 0x1004
    case getStorageInfo = 0x1005
    case getObjectHandles = 0x1007
    case getObjectInfo = 0x1008
    case getObject = 0x1009
    case getThumb = 0x100A
    case deleteObject = 0x100B
    case sendObjectInfo = 0x100C
    case sendObject = 0x100D
    case moveObject = 0x1019
    case copyObject = 0x101A
    case getPartialObject = 0x101B
    case getObjectPropValue = 0x9803
    case setObjectPropValue = 0x9804

    public var name: String {
        switch self {
        case .getDeviceInfo: return "GetDeviceInfo"
        case .openSession: return "OpenSession"
        case .closeSession: return "CloseSession"
        case .getStorageIDs: return "GetStorageIDs"
        case .getStorageInfo: return "GetStorageInfo"
        case .getObjectHandles: return "GetObjectHandles"
        case .getObjectInfo: return "GetObjectInfo"
        case .getObject: return "GetObject"
        case .getThumb: return "GetThumb"
        case .deleteObject: return "DeleteObject"
        case .sendObjectInfo: return "SendObjectInfo"
        case .sendObject: return "SendObject"
        case .moveObject: return "MoveObject"
        case .copyObject: return "CopyObject"
        case .getPartialObject: return "GetPartialObject"
        case .getObjectPropValue: return "GetObjectPropValue"
        case .setObjectPropValue: return "SetObjectPropValue"
        }
    }
}

public enum MTPResponseCode: UInt16, Sendable {
    case ok = 0x2001
    case generalError = 0x2002
    case sessionNotOpen = 0x2003
    case invalidTransactionID = 0x2004
    case operationNotSupported = 0x2005
    case parameterNotSupported = 0x2006
    case incompleteTransfer = 0x2007
    case invalidStorageID = 0x2008
    case invalidObjectHandle = 0x2009
    case invalidObjectFormatCode = 0x200B
    case storeFull = 0x200C
    case objectWriteProtected = 0x200D
    case storeReadOnly = 0x200E
    case accessDenied = 0x200F
    case noThumbnailPresent = 0x2010
    case noValidObjectInfo = 0x2015
    case partialDeletion = 0x2012
    case deviceBusy = 0x2019
    case invalidParentObject = 0x201A
    case invalidParameter = 0x201D
    case sessionAlreadyOpen = 0x201E
    case transactionCancelled = 0x201F
    case objectTooLarge = 0xA809

    public var name: String {
        switch self {
        case .ok: return "OK"
        case .generalError: return "GeneralError"
        case .sessionNotOpen: return "SessionNotOpen"
        case .invalidTransactionID: return "InvalidTransactionID"
        case .operationNotSupported: return "OperationNotSupported"
        case .parameterNotSupported: return "ParameterNotSupported"
        case .incompleteTransfer: return "IncompleteTransfer"
        case .invalidStorageID: return "InvalidStorageID"
        case .invalidObjectHandle: return "InvalidObjectHandle"
        case .invalidObjectFormatCode: return "InvalidObjectFormatCode"
        case .storeFull: return "StoreFull"
        case .objectWriteProtected: return "ObjectWriteProtected"
        case .storeReadOnly: return "StoreReadOnly"
        case .accessDenied: return "AccessDenied"
        case .noThumbnailPresent: return "NoThumbnailPresent"
        case .noValidObjectInfo: return "NoValidObjectInfo"
        case .partialDeletion: return "PartialDeletion"
        case .deviceBusy: return "DeviceBusy"
        case .invalidParentObject: return "InvalidParentObject"
        case .invalidParameter: return "InvalidParameter"
        case .sessionAlreadyOpen: return "SessionAlreadyOpen"
        case .transactionCancelled: return "TransactionCancelled"
        case .objectTooLarge: return "ObjectTooLarge"
        }
    }

    /// What the person using the app can do about it, where there is something to do.
    public var advice: String? {
        switch self {
        case .deviceBusy: return "The phone is busy. Wait a moment and try again."
        case .storeFull: return "The phone is out of storage space."
        case .storeReadOnly, .objectWriteProtected: return "The phone's storage is read-only right now."
        case .accessDenied: return "The phone refused access. Unlock it and try again."
        case .invalidObjectHandle: return "The file is no longer on the phone. Refresh and try again."
        case .sessionNotOpen, .sessionAlreadyOpen, .invalidTransactionID, .incompleteTransfer:
            return "The connection to the phone got out of step. Reconnect it."
        default: return nil
        }
    }

    public static func name(for code: UInt16) -> String {
        MTPResponseCode(rawValue: code)?.name ?? String(format: "0x%04X", code)
    }
}

public enum MTPEventCode: UInt16, Sendable {
    case cancelTransaction = 0x4001
    case objectAdded = 0x4002
    case objectRemoved = 0x4003
    case storeAdded = 0x4004
    case storeRemoved = 0x4005
    case objectInfoChanged = 0x4007
}

/// Standard object property codes.
public enum MTPPropertyCode: UInt16, Sendable {
    case storageID = 0xDC01
    case objectFormat = 0xDC02
    case objectSize = 0xDC04
    case associationType = 0xDC05
    case filename = 0xDC07
    case dateCreated = 0xDC08
    case dateModified = 0xDC09
    case parentObject = 0xDC0B
}

/// Object format codes as Android reports them (see MtpConstants.java in AOSP).
public enum MTPObjectFormat: UInt16, Sendable {
    case undefined = 0x3000
    case association = 0x3001
    case text = 0x3004
    case html = 0x3005
    case wav = 0x3008
    case mp3 = 0x3009
    case avi = 0x300A
    case mpeg = 0x300B
    case asf = 0x300C
    case defined = 0x3800
    case exifJPEG = 0x3801
    case tiffEP = 0x3802
    case bmp = 0x3804
    case gif = 0x3807
    case jfif = 0x3808
    case png = 0x380B
    case tiff = 0x380D
    case dng = 0x3811
    case heif = 0x3812
    case undefinedAudio = 0xB900
    case wma = 0xB901
    case ogg = 0xB902
    case aac = 0xB903
    case flac = 0xB906
    case undefinedVideo = 0xB980
    case wmv = 0xB981
    case mp4Container = 0xB982
    case mp2 = 0xB983
    case threeGPContainer = 0xB984
    case undefinedDocument = 0xBA80
    case xmlDocument = 0xBA82
    case msWordDocument = 0xBA83
    case msExcelSpreadsheet = 0xBA85
    case msPowerPointPresentation = 0xBA86

    public enum Kind: Sendable, Equatable {
        case folder, image, video, audio, document, other
    }

    private static let imageCodes: Set<UInt16> = [
        MTPObjectFormat.exifJPEG, .tiffEP, .bmp, .gif, .jfif, .png, .tiff, .dng, .heif,
    ].map(\.rawValue).reduce(into: Set<UInt16>()) { $0.insert($1) }

    private static let videoCodes: Set<UInt16> = [
        MTPObjectFormat.avi, .mpeg, .asf, .undefinedVideo, .wmv, .mp4Container, .mp2, .threeGPContainer,
    ].map(\.rawValue).reduce(into: Set<UInt16>()) { $0.insert($1) }

    private static let audioCodes: Set<UInt16> = [
        MTPObjectFormat.wav, .mp3, .undefinedAudio, .wma, .ogg, .aac, .flac,
    ].map(\.rawValue).reduce(into: Set<UInt16>()) { $0.insert($1) }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "jpe", "heic", "heif", "png", "gif", "webp", "dng", "bmp", "tif", "tiff"]
    private static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "3gp", "3gpp", "mkv", "webm", "avi", "mpg", "mpeg"]
    private static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "ogg", "wav", "opus", "wma"]

    /// Classifies an object from its format code, falling back to the file name when the phone
    /// reports a generic code (Android does this for anything outside its own table).
    public static func kind(of code: UInt16, fileName: String) -> Kind {
        if code == MTPObjectFormat.association.rawValue { return .folder }
        if imageCodes.contains(code) { return .image }
        if videoCodes.contains(code) { return .video }
        if audioCodes.contains(code) { return .audio }
        let ext = fileName.split(separator: ".").last.map { $0.lowercased() } ?? ""
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        return .other
    }

    /// The format code to announce when uploading, chosen the way Android's own table does.
    public static func uploadCode(forFileName fileName: String) -> UInt16 {
        let ext = fileName.split(separator: ".").last.map { $0.lowercased() } ?? ""
        switch ext {
        case "jpg", "jpeg", "jpe": return MTPObjectFormat.exifJPEG.rawValue
        case "gif": return MTPObjectFormat.gif.rawValue
        case "png": return MTPObjectFormat.png.rawValue
        case "bmp": return MTPObjectFormat.bmp.rawValue
        case "tif", "tiff": return MTPObjectFormat.tiff.rawValue
        case "dng": return MTPObjectFormat.dng.rawValue
        case "heic", "heif": return MTPObjectFormat.heif.rawValue
        case "mp3": return MTPObjectFormat.mp3.rawValue
        case "wav": return MTPObjectFormat.wav.rawValue
        case "aac": return MTPObjectFormat.aac.rawValue
        case "flac": return MTPObjectFormat.flac.rawValue
        case "ogg": return MTPObjectFormat.ogg.rawValue
        case "wma": return MTPObjectFormat.wma.rawValue
        case "mp4", "m4v": return MTPObjectFormat.mp4Container.rawValue
        case "3gp", "3gpp": return MTPObjectFormat.threeGPContainer.rawValue
        case "avi": return MTPObjectFormat.avi.rawValue
        case "mpg", "mpeg": return MTPObjectFormat.mpeg.rawValue
        case "wmv": return MTPObjectFormat.wmv.rawValue
        case "asf": return MTPObjectFormat.asf.rawValue
        case "txt": return MTPObjectFormat.text.rawValue
        case "html", "htm": return MTPObjectFormat.html.rawValue
        case "xml": return MTPObjectFormat.xmlDocument.rawValue
        case "doc": return MTPObjectFormat.msWordDocument.rawValue
        case "xls": return MTPObjectFormat.msExcelSpreadsheet.rawValue
        case "ppt": return MTPObjectFormat.msPowerPointPresentation.rawValue
        default: return MTPObjectFormat.undefined.rawValue
        }
    }
}

/// PTP timestamps: "YYYYMMDDThhmmss", optionally with fractions and a trailing Z for UTC.
public enum MTPDateString {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter
    }()

    private static let utcFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss"
        return formatter
    }()

    public static func parse(_ value: String, asUTC: Bool = false) -> Date? {
        guard value.count >= 15 else { return nil }
        let digits = value.prefix(15)
        guard digits.dropFirst(8).first == "T", digits.filter({ !$0.isNumber && $0 != "T" }).isEmpty else { return nil }
        if asUTC || value.hasSuffix("Z") {
            return utcFormatter.date(from: String(digits))
        }
        return formatter.date(from: String(digits))
    }

    public static func format(_ date: Date) -> String {
        formatter.string(from: date)
    }
}
