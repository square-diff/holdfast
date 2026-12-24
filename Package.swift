// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Holdfast",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CHoldfast", cSettings: [.unsafeFlags(["-O3"])]),
        .target(
            name: "HoldfastCore",
            dependencies: ["CHoldfast"],
            linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("IOKit"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(name: "Holdfast", dependencies: ["HoldfastCore"]),
        .testTarget(name: "HoldfastCoreTests", dependencies: ["HoldfastCore", "Holdfast"]),
    ]
)
