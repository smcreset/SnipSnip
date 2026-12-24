// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SnipSnip",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SnipSnipCore", targets: ["SnipSnipCore"]),
        .executable(name: "snip", targets: ["snip"]),
        .executable(name: "SnipSnip", targets: ["SnipSnip"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.12.1"),
    ],
    targets: [
        .target(name: "SnipSnipCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "snip", dependencies: ["SnipSnipCore"]),
        .executableTarget(
            name: "SnipSnip", dependencies: ["SnipSnipCore"],
            swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "SnipSnipCoreTests", dependencies: ["SnipSnipCore"]),
    ]
)
