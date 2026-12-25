// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Tokscape",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "TokscapeCore",
            targets: ["TokscapeCore"]
        ),
        .executable(
            name: "Tokscape",
            targets: ["TokscapeApp"]
        )
    ],
    targets: [
        .target(
            name: "TokscapeCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "TokscapeApp",
            dependencies: ["TokscapeCore"]
        ),
        .testTarget(
            name: "TokscapeCoreTests",
            dependencies: ["TokscapeCore"]
        )
    ]
)
