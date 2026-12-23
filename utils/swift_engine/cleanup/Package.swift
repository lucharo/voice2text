// swift-tools-version: 6.2
// The Swift engine with today's default cleanup, `Qwen3.5-0.8B-4bit` on MLX. Apart from the speech-only package so
// that one's size, memory and macOS version stand on their own: MLX needs macOS 14, and `xcodebuild` for its Metal
// shaders, see ../README.md.
import PackageDescription

let package = Package(
  name: "v2t-engine-cleanup",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(name: "swift_engine", path: ".."),
    .package(path: "../../../engine"),
    .package(path: "../../../ios/Packages/V2TKeyboardCore"),
    // the versions the phone bench measured Qwen3.5 with (utils/phone_bench/project.yml)
    .package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "efcedcd4cd245eb03b65050a6bd2c103d7252d42", traits: []),
    .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
    .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
  ],
  targets: [
    .executableTarget(
      name: "v2t-engine-cleanup",
      dependencies: [
        .product(name: "Engine", package: "swift_engine"),
        .product(name: "V2TCore", package: "engine"),
        .product(name: "V2TMac", package: "engine"),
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
