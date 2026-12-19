// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GuaCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "GuaCore",
            targets: ["GuaCore"]
        )
    ],
    targets: [
        .target(
            name: "GuaCore",
            path: "Sources/GuaCore"
        ),
        .testTarget(
            name: "GuaCoreTests",
            dependencies: ["GuaCore"],
            path: "Tests/GuaCoreTests"
        )
    ]
)
