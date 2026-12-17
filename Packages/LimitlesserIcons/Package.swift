// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "LimitlesserIcons",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [
        .library(name: "LimitlesserIcons", targets: ["LimitlesserIcons"])
    ],
    targets: [
        .target(name: "LimitlesserIcons", resources: [.process("Previews"), .process("Marks")]),
        .testTarget(name: "LimitlesserIconsTests", dependencies: ["LimitlesserIcons"]),
    ]
)
