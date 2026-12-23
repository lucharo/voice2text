// swift-tools-version: 6.2
// The Swift engine with MLX's models: cleanup, and Qwen3-ASR. Apart from the speech-only package so that one's size, memory and macOS version stand on
// their own: MLX needs macOS 14, and `xcodebuild` for its Metal shaders, see ../README.md.
import PackageDescription

let package = Package(
  name: "v2t-engine-cleanup",
  platforms: [.macOS(.v14)],
  dependencies: [
    .package(name: "swift_engine", path: ".."),
    .package(path: "../../../engine"),
    .package(path: "../../../engine/mlx"),
    .package(path: "../../../ios/Packages/V2TKeyboardCore"),
  ],
  targets: [
    .executableTarget(
      name: "v2t-engine-cleanup",
      dependencies: [
        .product(name: "Engine", package: "swift_engine"),
        .product(name: "V2TCore", package: "engine"),
        .product(name: "V2TMac", package: "engine"),
        .product(name: "V2TMLXCleanup", package: "mlx"),
        .product(name: "V2TMLXSpeech", package: "mlx"),
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
      ])
  ],
  swiftLanguageModes: [.v5]
)
