// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Dombay",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DombayCore", targets: ["DombayCore"]),
        .executable(name: "Dombay", targets: ["Dombay"]),
    ],
    targets: [
        .target(name: "DombayCore"),
        // What the screens show and do, without any views, so it can be tested.
        .target(name: "DombayUI", dependencies: ["DombayCore"]),
        // The app itself: only views, menus and quitting.
        .executableTarget(name: "Dombay", dependencies: ["DombayCore", "DombayUI"]),
        .testTarget(name: "DombayCoreTests", dependencies: ["DombayCore"]),
        .testTarget(name: "DombayUITests", dependencies: ["DombayUI", "DombayCore"]),
    ]
)
