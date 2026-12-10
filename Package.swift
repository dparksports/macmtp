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
        .library(name: "SupportKit", targets: ["SupportKit"]),
        .executable(name: "macmtp", targets: ["macmtp-cli"]),
        // Not "MacMTP": each product gets a folder of its own, and on a case-insensitive disk,
        // which is macOS's default, "MacMTP" and "macmtp" are the same folder and the same
        // built file, so the two would overwrite each other. Scripts/make-app.sh copies this
        // binary into MacMTP.app under the app's name.
        .executable(name: "MacMTPApp", targets: ["MacMTPApp"]),
    ],
    targets: [
        .target(name: "CUSBTransport"),
        .target(name: "MTPKit", dependencies: ["CUSBTransport"]),
        .target(name: "TransferKit", dependencies: ["MTPKit"]),
        .target(name: "SupportKit", dependencies: ["MTPKit", "TransferKit"]),
        .testTarget(name: "MTPKitTests", dependencies: ["MTPKit"], swiftSettings: testSettings),
        .testTarget(name: "TransferKitTests", dependencies: ["TransferKit"], swiftSettings: testSettings),
        .executableTarget(name: "macmtp-cli", dependencies: ["MTPKit", "TransferKit", "SupportKit"]),
        .executableTarget(name: "MacMTPApp", dependencies: ["MTPKit", "TransferKit", "SupportKit"]),
        .testTarget(name: "SupportKitTests", dependencies: ["SupportKit"], swiftSettings: testSettings),
        .testTarget(name: "MacMTPAppTests", dependencies: [.target(name: "MacMTPApp")], swiftSettings: testSettings),
    ],
    swiftLanguageModes: [.v5]
)
