// swift-tools-version: 6.0
// The app's on-device speech engine: which model a device gets, where its files live, downloading and loading it,
// and 16 kHz mono samples to text, through FluidAudio on the Neural Engine. No UIKit. Linked by the v2t app; other
// apps depend on it through the repository's root Package.swift. Tested on the Mac with `swift test`.
import PackageDescription

let package = Package(
  name: "V2TSpeech",
  platforms: [.iOS("26.0"), .macOS("26.0")],
  products: [
    .library(name: "V2TSpeech", targets: ["V2TSpeech"]),
  ],
  dependencies: [
    // 7e73ea3 (0.18.8): the revision the speech grid runs (utils/asr_grid/fa_helper), checked against the one before it
    // on the app's two models (utils/asr_grid/README.md). The root Package.swift pins the same revision (ManifestTests
    // checks); the phone bench keeps the older one its results were measured with.
    .package(url: "https://github.com/FluidInference/FluidAudio", revision: "7e73ea3099706a21cf06e478c4440d1e9cdd0830"),
  ],
  targets: [
    .target(name: "V2TSpeech", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]),
    .testTarget(name: "V2TSpeechTests", dependencies: ["V2TSpeech", .product(name: "FluidAudio", package: "FluidAudio")]),
  ]
)
