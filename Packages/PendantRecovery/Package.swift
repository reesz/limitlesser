// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "PendantRecovery",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
    ],
    products: [
        .library(name: "PendantProtocol", targets: ["PendantProtocol"]),
        .library(name: "PendantCapture", targets: ["PendantCapture"]),
        .library(name: "PendantBLE", targets: ["PendantBLE"]),
        .executable(name: "pendant-tool", targets: ["pendant-tool"]),
    ],
    targets: [
        .target(name: "PendantProtocol"),
        .target(name: "PendantCapture", dependencies: ["PendantProtocol"]),
        .target(name: "PendantBLE", dependencies: ["PendantCapture", "PendantProtocol"]),
        .executableTarget(name: "pendant-tool", dependencies: ["PendantCapture", "PendantProtocol"]),
        .target(name: "TestSupport", dependencies: ["PendantProtocol"], path: "Tests/TestSupport"),
        .testTarget(name: "PendantProtocolTests", dependencies: ["PendantProtocol", "TestSupport"]),
        .testTarget(
            name: "PendantCaptureTests",
            dependencies: ["PendantCapture", "TestSupport", "pendant-tool"]
        ),
        .testTarget(name: "PendantBLETests", dependencies: ["PendantBLE", "TestSupport"]),
    ]
)
