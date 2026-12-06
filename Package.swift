// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenScribe",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "OpenScribe", targets: ["OpenScribe"]),
        .executable(name: "OpenScribeInstaller", targets: ["OpenScribeInstaller"]),
        .executable(name: "openscribe-mcp", targets: ["OpenScribeMCP"]),
        .library(name: "OpenScribeContext", targets: ["OpenScribeContext"]),
        .library(name: "OpenScribeInsights", targets: ["OpenScribeInsights"]),
    ],
    dependencies: [
        // Over-the-air updates (EdDSA-signed appcast). See docs/UPDATES.md.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        // On-device speaker diarization and voice embeddings (CoreML, Apache-2.0). See docs/MEETING-INTELLIGENCE.md.
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.4"),
    ],
    targets: [
        .target(
            name: "OpenScribeObjC",
            path: "Sources/OpenScribeObjC"
        ),
        .executableTarget(
            name: "OpenScribe",
            dependencies: ["OpenScribeObjC", "OpenScribeContext", "OpenScribeInsights",
                           .product(name: "Sparkle", package: "Sparkle"), .product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/OpenScribe",
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "OpenScribeInstaller",
            path: "Sources/OpenScribeInstaller"
        ),
        .target(
            name: "OpenScribeContext",
            path: "Sources/OpenScribeContext"
        ),
        // Foundation-only: ACP harness, meeting insights, memory, decisions and ticket connectors.
        // Kept free of Apple frameworks so it can be compiled and tested on Linux as well.
        .target(
            name: "OpenScribeInsights",
            dependencies: ["OpenScribeContext"],
            path: "Sources/OpenScribeInsights"
        ),
        .executableTarget(
            name: "OpenScribeMCP",
            dependencies: ["OpenScribeContext", "OpenScribeInsights"],
            path: "Sources/OpenScribeMCP"
        ),
        .testTarget(
            name: "OpenScribeTests",
            dependencies: ["OpenScribe", "OpenScribeContext", "OpenScribeInsights"],
            path: "Tests/OpenScribeTests"
        ),
        .testTarget(
            name: "OpenScribeInsightsTests",
            dependencies: ["OpenScribeInsights", "OpenScribeContext"],
            path: "Tests/OpenScribeInsightsTests"
        ),
        .testTarget(
            name: "OpenScribeContextTests",
            dependencies: ["OpenScribeContext", "OpenScribeMCP"],
            path: "Tests/OpenScribeContextTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
