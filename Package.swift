// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "BraceBox",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BraceBox", targets: ["BraceBox"]),
    ],
    targets: [
        .executableTarget(
            name: "BraceBox",
            path: "Sources/BraceBox",
            swiftSettings: [.unsafeFlags(["-Ounchecked", "-enforce-exclusivity=unchecked"], .when(configuration: .release))]
        ),
    ],
    swiftLanguageModes: [.v5]
)
