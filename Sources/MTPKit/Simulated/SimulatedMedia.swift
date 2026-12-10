import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generates the pictures and filler bytes the simulated phone holds. Public so that other
/// targets' tests and the demo can stock a phone the same way.
public enum SimulatedMedia {
    private static let exifFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    /// A gradient picture with a capture timestamp written into its EXIF, like a camera photo.
    public static func image(as type: UTType, width: Int, height: Int, hue: CGFloat, taken: Date) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return Data()
        }
        let colors = [
            rgb(hue: hue, saturation: 0.7, brightness: 1),
            rgb(hue: hue + 0.12, saturation: 0.8, brightness: 0.45),
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: width, y: height), options: [])
        }
        guard let image = context.makeImage() else { return Data() }

        let stamp = exifFormatter.string(from: taken)
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFDateTime: stamp],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: stamp,
                kCGImagePropertyExifDateTimeDigitized: stamp,
                kCGImagePropertyExifPixelXDimension: width,
                kCGImagePropertyExifPixelYDimension: height,
            ],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return output as Data
    }

    /// Deterministic, evenly mixed bytes, so a transfer that loses or repeats a block is caught.
    public static func pseudoRandomBytes(count: Int, seed: UInt32) -> Data {
        var state = seed == 0 ? 0x9E37_79B9 : seed
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        return Data(bytes)
    }

    private static func rgb(hue: CGFloat, saturation: CGFloat, brightness: CGFloat) -> CGColor {
        let sector = hue.truncatingRemainder(dividingBy: 1) * 6
        let chroma = saturation * brightness
        let secondary = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let remainder = brightness - chroma
        let (red, green, blue): (CGFloat, CGFloat, CGFloat)
        switch sector {
        case ..<1: (red, green, blue) = (chroma, secondary, 0)
        case ..<2: (red, green, blue) = (secondary, chroma, 0)
        case ..<3: (red, green, blue) = (0, chroma, secondary)
        case ..<4: (red, green, blue) = (0, secondary, chroma)
        case ..<5: (red, green, blue) = (secondary, 0, chroma)
        default: (red, green, blue) = (chroma, 0, secondary)
        }
        return CGColor(red: red + remainder, green: green + remainder, blue: blue + remainder, alpha: 1)
    }
}
