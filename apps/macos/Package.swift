// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repositoryRoot = packageDirectory.deletingLastPathComponent().deletingLastPathComponent()
// scripts/package points this at target/universal-apple-darwin/release; a plain
// `swift build` uses the debug static library.
let coreLibraryDirectory = ProcessInfo.processInfo.environment["FLASH_CORE_LIB_DIR"]
    ?? repositoryRoot.appendingPathComponent("target/debug").path

let package = Package(
    name: "Flash",
    // Releases are arm64-only (D20). SwiftPM takes the host slice; scripts/package
    // picks arm64 explicitly with `swift build --arch arm64` and checks lipo.
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "FlashApp", targets: ["FlashApp"]),
        .executable(name: "flash-app-test", targets: ["FlashAppTest"]),
    ],
    dependencies: [
        // Updates only: Sparkle signs, serves and installs appcasts (D19).
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1"),
    ],
    targets: [
        .target(
            name: "CFlashCore",
            path: "Sources/CFlashCore",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L", coreLibraryDirectory]),
                .linkedLibrary("flash_core"),
            ]
        ),
        .target(name: "Shared"),
        .target(name: "Design", dependencies: ["Shared"]),
        .target(name: "CoreBridge", dependencies: ["CFlashCore", "Shared"]),
        .target(name: "Notch", dependencies: ["Shared", "Design"]),
        .target(name: "Overlay", dependencies: ["Shared", "Design"]),
        .target(name: "Session", dependencies: ["Shared"]),
        .target(name: "Voice", dependencies: ["Shared"]),
        .target(name: "Tools", dependencies: ["Shared"]),
        .target(
            name: "Updates",
            dependencies: ["Shared", .product(name: "Sparkle", package: "Sparkle")]
        ),
        .target(name: "Settings", dependencies: ["Shared", "Design", "Updates"]),
        .target(name: "Onboarding", dependencies: ["Shared", "Design"]),
        .executableTarget(
            name: "FlashApp",
            dependencies: [
                "Shared", "Design", "CoreBridge", "Updates",
                "Notch", "Overlay", "Session", "Voice", "Tools", "Settings", "Onboarding",
            ]
        ),
        .executableTarget(
            name: "FlashAppTest",
            dependencies: [
                "Shared", "Design", "CoreBridge", "Updates",
                "Notch", "Overlay", "Session", "Voice", "Tools", "Settings", "Onboarding",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
