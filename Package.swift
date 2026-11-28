// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "LxPilot",
    // The app is macOS only; the library also builds for iOS, where a client of its own may reuse it.
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .executable(name: "LxPilot", targets: ["LxPilot"]),
        .library(name: "LxPilotCore", targets: ["LxPilotCore"]),
    ],
    targets: [
        // Everything that needs neither a window nor macOS services: models, config building,
        // import, the Clash API and lxd clients. Foundation only.
        .target(
            name: "LxPilotCore",
            path: "Sources/LxPilotCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "LxPilot",
            dependencies: ["LxPilotCore"],
            path: "Sources/LxPilot",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "LxPilotCoreTests",
            dependencies: ["LxPilotCore"],
            path: "Tests/LxPilotCoreTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
