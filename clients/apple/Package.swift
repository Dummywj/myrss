// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyRSSKit",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MyRSSKit", targets: ["MyRSSKit"]),
        .library(name: "MyRSSUI", targets: ["MyRSSUI"]),
    ],
    targets: [
        .target(name: "MyRSSKit"),
        .target(name: "MyRSSUI", dependencies: ["MyRSSKit"]),
        .testTarget(name: "MyRSSKitTests", dependencies: ["MyRSSKit", "MyRSSUI"], resources: [.copy("Fixtures")]),
    ]
)
