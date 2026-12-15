// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Spektrafilm",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "Spektrafilm",
            path: "Sources/Spektrafilm",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
