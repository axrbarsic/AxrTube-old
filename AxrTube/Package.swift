// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "iPocketTube",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v26),
        .macOS(.v14),
    ],
    products: [
        // Cross-platform core: models + InnerTube/SponsorBlock services (Foundation only).
        .library(
            name: "iPocketTubeCore",
            targets: ["iPocketTubeCore"]
        ),
        // Экраны и службы приложения для iPhone и iPad. macOS нужен только для запуска тестов.
        .library(name: "iPocketTube", targets: ["iPocketTube"]),
    ],
    targets: [
        // MARK: Core (Foundation only)
        .target(
            name: "iPocketTubeCore",
            dependencies: [],
            path: "Sources/iPocketTubeCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // MARK: UI (SwiftUI)
        .target(
            name: "iPocketTube",
            dependencies: ["iPocketTubeCore"],
            path: "Sources/iPocketTube",
            resources: [
                .process("Localizable.xcstrings"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // MARK: Tests
        .testTarget(
            name: "iPocketTubeTests",
            dependencies: ["iPocketTubeCore", "iPocketTube"],
            path: "Tests/iPocketTubeTests",
            resources: [
                .copy("Fixtures/progressive-audio.m4a"),
                .copy("Fixtures/YouTube"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
