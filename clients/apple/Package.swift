// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MyRSSKit",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "MyRSSKit", targets: ["MyRSSKit"]),
        .library(name: "MyRSSSharedUI", targets: ["MyRSSSharedUI"]),
        .library(name: "MyRSSMacUI", targets: ["MyRSSMacUI"]),
        .library(name: "MyRSSiOSUI", targets: ["MyRSSiOSUI"]),
        .library(name: "MyRSSUI", targets: ["MyRSSUI"]),
    ],
    targets: [
        .target(name: "MyRSSKit"),
        .target(name: "MyRSSSharedUI", dependencies: ["MyRSSKit"]),
        .target(name: "MyRSSMacUI", dependencies: ["MyRSSKit", "MyRSSSharedUI"], path: "Sources/MyRSSMacUI"),
        .target(name: "MyRSSiOSUI", dependencies: ["MyRSSKit", "MyRSSSharedUI"], path: "Sources/MyRSSiOSUI"),
        .target(name: "MyRSSUI", dependencies: ["MyRSSKit", "MyRSSSharedUI",
                .target(name: "MyRSSMacUI", condition: .when(platforms: [.macOS])),
                .target(name: "MyRSSiOSUI", condition: .when(platforms: [.iOS]))]),
        .testTarget(name: "MyRSSKitTests", dependencies: ["MyRSSKit", "MyRSSSharedUI", "MyRSSUI",
                .target(name: "MyRSSMacUI", condition: .when(platforms: [.macOS]))], resources: [.copy("Fixtures")]),
    ]
)
