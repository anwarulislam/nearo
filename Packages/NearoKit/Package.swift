// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NearoKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "NearoKit", targets: ["NearoAPI", "NearoCore"])],
    targets: [
        .target(name: "NearoAPI"),
        .target(name: "NearoCore", dependencies: ["NearoAPI"]),
        .testTarget(name: "NearoCoreTests", dependencies: ["NearoAPI", "NearoCore"])
    ]
)
