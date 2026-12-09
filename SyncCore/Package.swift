// swift-tools-version: 6.0
// The sync engine and its tests. The app and the native host are built by BookmarkSync.xcodeproj,
// which uses the SyncCore library from here.
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "SyncCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SyncCore", targets: ["SyncCore"]),
    ],
    targets: [
        .target(name: "SyncCore", swiftSettings: v5),
        .executableTarget(name: "bookmark-sync-plan", dependencies: ["SyncCore"], swiftSettings: v5),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"], swiftSettings: v5),
    ]
)
