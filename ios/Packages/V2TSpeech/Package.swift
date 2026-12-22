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
    // 21da845: the revision the phone bench (utils/phone_bench/project.yml) and the speech grid run, checked against
    // the one before it on the app's two models (utils/asr_grid/README.md). The root Package.swift pins the same
    // revision (ManifestTests checks).
    .package(url: "https://github.com/FluidInference/FluidAudio", revision: "21da845be254c736aa7f02e68e0b5e129f8deb6f"),
  ],
  targets: [
    .target(name: "V2TSpeech", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]),
    .testTarget(name: "V2TSpeechTests", dependencies: ["V2TSpeech", .product(name: "FluidAudio", package: "FluidAudio")]),
  ]
)
