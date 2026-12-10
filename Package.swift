// swift-tools-version: 6.0
import Foundation
import PackageDescription

// MacMTP: move photos and files between an Android phone (USB/MTP) and a Mac.

// The Command Line Tools ship Swift Testing's macro plugin but don't always register it with
// the compiler, so point the compiler at it directly when it's the one in use.
let testingPlugin = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
let testSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: testingPlugin)
    ? [.unsafeFlags(["-load-plugin-library", testingPlugin])]
    : []

let package = Package(
    name: "macmtp",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MTPKit", targets: ["MTPKit"]),
        .library(name: "TransferKit", targets: ["TransferKit"]),
    ],
    targets: [
        .target(name: "CUSBTransport"),
        .target(name: "MTPKit", dependencies: ["CUSBTransport"]),
        .target(name: "TransferKit", dependencies: ["MTPKit"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit"], swiftSettings: testSettings),
        .testTarget(name: "TransferKitTests", dependencies: ["TransferKit"], swiftSettings: testSettings),
    ],
    swiftLanguageModes: [.v5]
)
