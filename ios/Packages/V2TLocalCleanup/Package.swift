// swift-tools-version: 6.0
// Cleanup with a downloaded language model on the Neural Engine (#343): the model's manifest, its download,
// checksum and extraction, which cleanup runs, and the Core ML loop that keeps the prompt's KV cache between
// chunks. Linked by the v2t app only: the keyboard extension cannot hold the ~800 MB the model takes while it
// cleans. Tested on the Mac with `swift test`.
import PackageDescription

let package = Package(
  name: "V2TLocalCleanup",
  platforms: [.iOS("26.0"), .macOS("15.0")],
  products: [
    .library(name: "V2TLocalCleanup", targets: ["V2TLocalCleanup"]),
  ],
  dependencies: [
    // the prompt and examples (CleanupPrompt), shared with Apple's model's cleanup
    .package(path: "../V2TKeyboardCore"),
    // the tokenizer and chat template from the model's tokenizer.json and tokenizer_config.json; 1.3.5 is the
    // version the phone bench measured the model with (utils/phone_bench/project.yml on pi/v2t-phone-cleanup)
    .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
  ],
  targets: [
    .target(
      name: "V2TLocalCleanup",
      dependencies: [
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
        .product(name: "Tokenizers", package: "swift-transformers"),
      ]),
    .testTarget(name: "V2TLocalCleanupTests", dependencies: ["V2TLocalCleanup"]),
  ]
)
