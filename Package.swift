// swift-tools-version: 6.2

import PackageDescription

let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "Relay",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
        .tvOS(.v18),
        .watchOS(.v11),
    ],
    products: [
        .library(
            name: "Relay",
            targets: ["Relay"],
        ),
        .library(
            name: "RelayTesting",
            targets: ["RelayTesting"],
        ),
    ],
    targets: [
        .target(
            name: "Relay",
            swiftSettings: swiftSettings,
        ),
        .target(
            name: "RelayTesting",
            swiftSettings: swiftSettings,
        ),
        .testTarget(
            name: "RelayTests",
            dependencies: [
                "Relay",
                "RelayTesting",
            ],
            swiftSettings: swiftSettings,
        ),
    ],
)
