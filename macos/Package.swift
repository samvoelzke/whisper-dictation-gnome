// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "WhisperDictation",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "WhisperDictation", targets: ["WhisperDictation"])
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.1"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.5"),
    ],
    targets: [
        .executableTarget(
            name: "WhisperDictation",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/WhisperDictation",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .defaultIsolation(MainActor.self)
            ]
        )
    ]
)
