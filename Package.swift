// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "BraceBox",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BraceBox", targets: ["BraceBox"]),
        .executable(name: "BraceBoxQuickLook", targets: ["BraceBoxQuickLook"]),
    ],
    targets: [
        .executableTarget(
            name: "BraceBox",
            path: "Sources/BraceBox",
            swiftSettings: [.unsafeFlags(["-Ounchecked", "-enforce-exclusivity=unchecked"], .when(configuration: .release))]
        ),
        // Quick Look for .todo files: an app extension, packaged into BraceBox.app/Contents/PlugIns
        // by the build scripts (Support/QuickLook-Info.plist, Support/QuickLook.entitlements).
        .executableTarget(
            name: "BraceBoxQuickLook",
            path: "Sources/BraceBoxQuickLook",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-Xlinker", "-application_extension"]),
                .linkedFramework("QuickLookUI"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
