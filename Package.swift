// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Dombay",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DombayCore", targets: ["DombayCore"]),
    ],
    targets: [
        .target(name: "DombayCore"),
        .testTarget(name: "DombayCoreTests", dependencies: ["DombayCore"]),
    ]
)
