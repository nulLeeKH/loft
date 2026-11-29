// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "LOFT",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "LOFTCore", targets: ["LOFTCore"]),
        .library(name: "LOFTPlatform", targets: ["LOFTPlatform"]),
        .executable(name: "LOFT", targets: ["LOFT"]),
    ],
    targets: [
        .target(name: "LOFTCore"),
        .target(
            name: "LOFTPlatform",
            dependencies: ["LOFTCore"]
        ),
        .executableTarget(
            name: "LOFT",
            dependencies: ["LOFTCore", "LOFTPlatform"],
            resources: [.copy("Resources/icons")]
        ),
        .testTarget(
            name: "LOFTCoreTests",
            dependencies: ["LOFTCore"]
        ),
        .testTarget(
            name: "LOFTPlatformTests",
            dependencies: ["LOFTPlatform", "LOFTCore"]
        ),
        .testTarget(
            name: "LOFTTests",
            dependencies: ["LOFT", "LOFTCore", "LOFTPlatform"]
        ),
    ]
)
