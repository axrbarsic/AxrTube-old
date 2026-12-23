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
        // Ядро без экранов: вместе с ним видны и слои под ним.
        .library(
            name: "iPocketTubeCore",
            targets: ["iPocketTubeCore"]
        ),
        // Экраны и службы приложения для iPhone и iPad. macOS нужен только для запуска тестов.
        .library(name: "iPocketTube", targets: ["iPocketTube"]),
    ],
    targets: [
        // MARK: Слои, снизу вверх. Каждый видит только нижние.
        .target(
            name: "AxrModels",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AxrNetwork",
            dependencies: ["AxrModels"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AxrYouTube",
            dependencies: ["AxrNetwork"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "AxrStreaming",
            dependencies: ["AxrYouTube"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "iPocketTubeCore",
            dependencies: ["AxrStreaming"],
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
            dependencies: ["AxrModels", "AxrNetwork", "AxrYouTube", "AxrStreaming", "iPocketTubeCore", "iPocketTube"],
            path: "Tests/iPocketTubeTests",
            resources: [
                .copy("Fixtures/progressive-audio.m4a"),
                .copy("Fixtures/YouTube"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
