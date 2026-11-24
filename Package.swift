// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Pearl",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "Pearl", targets: ["PearlApp"]),
        .executable(name: "pearl-cli", targets: ["PearlCLI"]),
        .library(name: "PearlCore", targets: ["PearlCore"]),
        .library(name: "PearlTools", targets: ["PearlTools"]),
        .library(name: "PearlVoice", targets: ["PearlVoice"]),
        .library(name: "PearlMemory", targets: ["PearlMemory"]),
        .library(name: "PearlMCP", targets: ["PearlMCP"])
    ],
    targets: [
        .target(
            name: "PearlCore",
            path: "Sources/PearlCore",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "PearlTools",
            dependencies: ["PearlCore", "PearlMemory"],
            path: "Sources/PearlTools"
        ),
        .target(
            name: "PearlVoice",
            dependencies: ["PearlCore"],
            path: "Sources/PearlVoice"
        ),
        .target(
            name: "PearlMemory",
            dependencies: ["PearlCore"],
            path: "Sources/PearlMemory",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "PearlMCP",
            dependencies: ["PearlCore", "PearlTools"],
            path: "Sources/PearlMCP"
        ),
        .executableTarget(
            name: "PearlApp",
            dependencies: ["PearlCore", "PearlTools", "PearlVoice", "PearlMemory"],
            path: "App",
            exclude: ["Pearl.entitlements"]
        ),
        .executableTarget(
            name: "PearlCLI",
            dependencies: ["PearlCore", "PearlTools", "PearlVoice", "PearlMemory", "PearlMCP"],
            path: "Sources/pearl-cli"
        ),
        .testTarget(
            name: "PearlCoreTests",
            dependencies: ["PearlCore"],
            path: "Tests/PearlCoreTests"
        ),
        .testTarget(
            name: "PearlToolsTests",
            dependencies: ["PearlCore", "PearlTools", "PearlMemory"],
            path: "Tests/PearlToolsTests"
        ),
        .testTarget(
            name: "PearlMemoryTests",
            dependencies: ["PearlCore", "PearlMemory", "PearlTools"],
            path: "Tests/PearlMemoryTests",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "PearlVoiceTests",
            dependencies: ["PearlCore", "PearlVoice"],
            path: "Tests/PearlVoiceTests"
        ),
        .testTarget(
            name: "PearlMCPTests",
            dependencies: ["PearlCore", "PearlTools", "PearlMCP"],
            path: "Tests/PearlMCPTests"
        )
    ]
)
