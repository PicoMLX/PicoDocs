// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PicoDocsMLXOCR",
    platforms: [.macOS(.v15)],
    products: [.library(name: "PicoDocsMLXOCR", targets: ["PicoDocsMLXOCR"])],
    dependencies: [
        .package(name: "PicoDocs", path: "../.."),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface", exact: "1.0.1"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
        .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.7.6"),
    ],
    targets: [
        .target(
            name: "PicoDocsMLXOCR",
            dependencies: [
                .product(name: "PicoDocs", package: "PicoDocs"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "SwiftSoup", package: "SwiftSoup"),
            ]
        ),
        .testTarget(name: "PicoDocsMLXOCRTests", dependencies: ["PicoDocsMLXOCR"]),
    ]
)
