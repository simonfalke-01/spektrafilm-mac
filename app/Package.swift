// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Spektrafilm",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: "../../spektrafilm-swift")],
    targets: [
        .executableTarget(
            name: "Spektrafilm",
            dependencies: [.product(name: "SpektraEngine", package: "spektrafilm-swift")],
            path: "Sources/Spektrafilm",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "SpektrafilmTests", dependencies: ["Spektrafilm", .product(name: "SpektraEngine", package: "spektrafilm-swift")])
    ]
)
