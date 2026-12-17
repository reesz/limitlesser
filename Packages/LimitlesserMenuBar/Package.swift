// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "LimitlesserMenuBar",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "LimitlesserMenuBar", targets: ["LimitlesserMenuBar"])
    ],
    dependencies: [
        .package(path: "../LimitlesserIcons")
    ],
    targets: [
        .target(name: "MenuBarCore", dependencies: ["LimitlesserIcons"]),
        .executableTarget(name: "LimitlesserMenuBar", dependencies: ["MenuBarCore", "LimitlesserIcons"]),
        .testTarget(name: "MenuBarCoreTests", dependencies: ["MenuBarCore"]),
    ]
)
