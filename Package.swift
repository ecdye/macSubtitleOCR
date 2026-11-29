// swift-tools-version: 6.0

import Foundation
import PackageDescription

let hasFFmpeg = ProcessInfo.processInfo.environment["USE_FFMPEG"] == "1"

#if arch(arm64)
let includePath = "-I/opt/homebrew/include"
let libPath = "-L/opt/homebrew/lib"
#else
let includePath = "-I/usr/local/include"
let libPath = "-L/usr/local/lib"
#endif
let cSettings: [CSetting] = (hasFFmpeg ? [CSetting.unsafeFlags([includePath])] : [CSetting.unsafeFlags([])])
let linkerSettings: [LinkerSetting] = (hasFFmpeg ? [LinkerSetting.unsafeFlags([libPath])] : [LinkerSetting.unsafeFlags([])])
let swiftSettings: [SwiftSetting] = hasFFmpeg ? [.define("FFMPEG")] : []

// Swift Build in Swift 6.4 registers the Command Line Tools as two toolchains and picks one at random on each
// build. One of them leaves the swift-testing macro plugin directory off the test target, so those builds fail
// with "plugin for module 'TestingMacros' not found" (swiftlang/swift-build#1870, fixed in Swift 6.5).
// Passing the directory here makes every build find the plugin. The manifest runs on the toolchain's own
// PackageDescription library, which tells which toolchain is building.
#if compiler(<6.5)
let manifestAPISuffix = "/usr/lib/swift/pm/ManifestAPI/libPackageDescription.dylib"
let toolchainDir = (0 ..< _dyld_image_count()).lazy
    .compactMap { _dyld_get_image_name($0).map { String(cString: $0) } }
    .first { $0.hasSuffix(manifestAPISuffix) }
    .map { String($0.dropLast(manifestAPISuffix.count)) }
let testingPluginDir = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSwiftSettings: [SwiftSetting] = toolchainDir == "/Library/Developer/CommandLineTools"
    && FileManager.default.fileExists(atPath: testingPluginDir)
    ? swiftSettings + [.unsafeFlags(["-plugin-path", testingPluginDir])] : swiftSettings
#else
let testSwiftSettings = swiftSettings
#endif

let package = Package(
    name: "macSubtitleOCR",
    platforms: [
        .macOS("14.0")
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.7.1")
    ],
    targets: [
        .executableTarget(
            name: "macSubtitleOCR",
            dependencies: [
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ] + (hasFFmpeg ? ["CFFmpeg"] : []),
            cSettings: cSettings,
            swiftSettings: swiftSettings,
            linkerSettings: linkerSettings),
        .testTarget(
            name: "macSubtitleOCRTests",
            dependencies: [
                .target(name: "macSubtitleOCR"),
                .product(name: "ArgumentParser", package: "swift-argument-parser")
            ] + (hasFFmpeg ? ["CFFmpeg"] : []),
            resources: [
                .process("Resources")
            ],
            cSettings: cSettings,
            swiftSettings: testSwiftSettings,
            linkerSettings: linkerSettings)
    ] + (hasFFmpeg ? [
        .systemLibrary(
            name: "CFFmpeg",
            pkgConfig: "libavformat libavcodec libavutil",
            providers: [
                .brew(["ffmpeg"])
            ])
    ] : []))
