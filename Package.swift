// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Osman",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "OsmanCore", targets: ["OsmanCore"]),
    ],
    targets: [
        .target(name: "OsmanCore"),
        .testTarget(name: "OsmanCoreTests", dependencies: ["OsmanCore"]),
    ]
)
