// swift-tools-version: 6.2
import PackageDescription

// The Mac is here only so that `swift test` runs without a simulator.
let package = Package(
    name: "DoomCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "DoomCore", targets: ["DoomCore"])],
    targets: [
        .target(name: "DoomCore", resources: [.copy("Resources/land.bin"), .copy("Resources/cities.tsv")]),
        .testTarget(name: "DoomCoreTests", dependencies: ["DoomCore"]),
    ],
    swiftLanguageModes: [.v6]
)
