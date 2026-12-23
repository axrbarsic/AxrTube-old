// swift-tools-version:6.2
import PackageDescription

/// Слои снизу вверх: каждый видит только те, что под ним.
let layers = ["AxrModels", "AxrNetwork", "AxrYouTube", "AxrStreaming", "iPocketTubeCore", "iPocketTube"]
let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "iPocketTube",
    // macOS нужен только для запуска тестов.
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [
        // Без экранов, для расширений.
        .library(name: "iPocketTubeCore", targets: ["iPocketTubeCore"]),
        .library(name: "iPocketTube", targets: ["iPocketTube"]),
    ],
    targets: layers.enumerated().map { place, layer in
        .target(name: layer, dependencies: layers[..<place].suffix(1).map { .init(stringLiteral: $0) }, swiftSettings: swift6)
    } + [
        .testTarget(
            name: "iPocketTubeTests",
            dependencies: layers.map { .init(stringLiteral: $0) },
            resources: [.copy("Fixtures/progressive-audio.m4a"), .copy("Fixtures/YouTube")],
            swiftSettings: swift6
        ),
    ]
)
