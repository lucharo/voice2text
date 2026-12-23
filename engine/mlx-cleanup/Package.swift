// swift-tools-version: 6.2
// Cleanup with a language model on MLX. A package of its own because MLX needs macOS 14, and `xcodebuild` for its Metal
// shaders, which the rest of the engine does not.
import PackageDescription

let package = Package(
  name: "V2TMLXCleanup",
  platforms: [.macOS(.v14)],
  products: [.library(name: "V2TMLXCleanup", targets: ["V2TMLXCleanup"])],
  dependencies: [
    .package(path: ".."),
    .package(path: "../../ios/Packages/V2TKeyboardCore"),
    // the versions the phone bench measured Qwen3.5 with (utils/phone_bench/project.yml)
    .package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "efcedcd4cd245eb03b65050a6bd2c103d7252d42", traits: []),
    .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
    .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
  ],
  targets: [
    .target(
      name: "V2TMLXCleanup",
      dependencies: [
        .product(name: "V2TCore", package: "engine"),
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
        .product(name: "MLX", package: "mlx-swift"),
        .product(name: "Tokenizers", package: "swift-transformers"),
      ])
  ],
  swiftLanguageModes: [.v5]
)
