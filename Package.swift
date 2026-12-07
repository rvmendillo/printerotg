// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WordCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "WordCore", targets: ["WordCore"]),
    ],
    targets: [
        .target(name: "WordCore"),
        .testTarget(name: "WordCoreTests", dependencies: ["WordCore"], exclude: ["Corpus"]),
    ]
)
