// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "UsageInsight",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "UsageInsight",
            targets: ["UsageInsight"]
        )
    ],
    targets: [
        .executableTarget(
            name: "UsageInsight"
        )
    ]
)
