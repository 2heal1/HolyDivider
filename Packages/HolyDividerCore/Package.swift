// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HolyDividerCore",
    platforms: [
        .macOS("26.0"),
        .iOS("26.0")
    ],
    products: [
        .library(
            name: "HolyDividerCore",
            targets: ["HolyDividerCore"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", from: "0.2.2"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", from: "1.0.1"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.4.0"),
        .package(url: "https://github.com/k2-fsa/sherpa-onnx.git", exact: "2.0.3")
    ],
    targets: [
        .target(
            name: "HolyDividerCore",
            dependencies: [
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "Hub", package: "swift-transformers"),
                .product(name: "sherpa-onnx", package: "sherpa-onnx")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "HolyDividerCoreTests",
            dependencies: ["HolyDividerCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
