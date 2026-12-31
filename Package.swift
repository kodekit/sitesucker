// swift-tools-version: 6.0
import PackageDescription

var targets: [Target] = [
    .target(name: "SiteSpoolCore"),
    .testTarget(
        name: "SiteSpoolCoreTests",
        dependencies: ["SiteSpoolCore"],
        exclude: ["fixture_server.py"]
    ),
]

// The engine also builds on Linux so it can be tested without a Mac. The app is macOS only.
#if os(macOS)
targets.append(.executableTarget(
    name: "SiteSpool",
    dependencies: ["SiteSpoolCore"],
    swiftSettings: [.swiftLanguageMode(.v5)]   // AppKit's document callbacks predate Swift concurrency
))
#endif

let package = Package(
    name: "SiteSpool",
    platforms: [.macOS(.v15)],
    products: [.library(name: "SiteSpoolCore", targets: ["SiteSpoolCore"])],
    targets: targets
)
