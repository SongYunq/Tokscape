// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HereUsage",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "HereUsageCore",
            targets: ["HereUsageCore"]
        ),
        .executable(
            name: "HereUsage",
            targets: ["HereUsageApp"]
        )
    ],
    targets: [
        .target(
            name: "HereUsageCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "HereUsageApp",
            dependencies: ["HereUsageCore"]
        ),
        .testTarget(
            name: "HereUsageCoreTests",
            dependencies: ["HereUsageCore"]
        )
    ]
)
