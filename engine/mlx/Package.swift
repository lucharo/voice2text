// swift-tools-version: 6.2
// The models that run on MLX: cleanup, and Qwen3-ASR. A package of its own because MLX needs macOS 14, and `xcodebuild` for its Metal
// shaders, which the rest of the engine does not.
import PackageDescription

let package = Package(
  name: "V2TMLX",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "V2TMLXCleanup", targets: ["V2TMLXCleanup"]),
    .library(name: "V2TMLXSpeech", targets: ["V2TMLXSpeech"]),
    .executable(name: "v2t", targets: ["v2t"]),
  ],
  dependencies: [
    .package(path: ".."),
    .package(path: "../../ios/Packages/V2TKeyboardCore"),
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    // the versions the phone bench measured Qwen3.5 with (utils/phone_bench/project.yml)
    .package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "efcedcd4cd245eb03b65050a6bd2c103d7252d42", traits: []),
    .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
    .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
    // v0.1.7, the last release for this MLX
    .package(url: "https://github.com/Blaizzy/mlx-audio-swift", revision: "6fd938669e45412f5c35e011e7086ecd20397dbd"),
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
        .product(name: "Hub", package: "swift-transformers"),
        .product(name: "Tokenizers", package: "swift-transformers"),
      ]),
    .target(
      name: "V2TMLXSpeech",
      dependencies: [
        .product(name: "V2TCore", package: "engine"),
        .product(name: "V2TPieces", package: "V2TKeyboardCore"),
        .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
        .product(name: "MLX", package: "mlx-swift"),
      ]),
    // the engine itself, here because it needs every model
    .executableTarget(
      name: "v2t",
      dependencies: [
        "V2TMLXCleanup", "V2TMLXSpeech",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "V2TCore", package: "engine"),
        .product(name: "V2TStore", package: "engine"),
        .product(name: "V2TCommands", package: "engine"),
        .product(name: "V2TDictation", package: "engine"),
        .product(name: "V2TMac", package: "engine"),
      ]),
  ],
  swiftLanguageModes: [.v5]
)
