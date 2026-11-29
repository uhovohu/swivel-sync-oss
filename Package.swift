// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Swivel",
    platforms: [.macOS(.v13)],
    targets: [
        // All logic + UI lives here so the test target can reach it via
        // `@testable import SwivelCore`.
        .target(
            name: "SwivelCore",
            path: "Sources/SwivelCore"
        ),
        // Thin shell: just `main.swift` → `launchSwivel()`.
        .executableTarget(
            name: "Swivel",
            dependencies: ["SwivelCore"],
            path: "Sources/Swivel"
        ),
        .testTarget(
            name: "SwivelCoreTests",
            dependencies: ["SwivelCore"],
            path: "Tests/SwivelCoreTests"
        )
    ]
)
