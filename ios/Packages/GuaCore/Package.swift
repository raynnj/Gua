// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GuaCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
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
