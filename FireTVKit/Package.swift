// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FireTVKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FireTVKit", targets: ["FireTVKit"]),
        .executable(name: "firetv", targets: ["firetv"]),
    ],
    targets: [
        .target(name: "FireTVKit", swiftSettings: [.unsafeFlags(["-Ounchecked", "-wmo"], .when(configuration: .release))]),
        .executableTarget(name: "firetv", dependencies: ["FireTVKit"]),
        .testTarget(name: "FireTVKitTests", dependencies: ["FireTVKit"]),
    ]
)
