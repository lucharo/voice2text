// swift-tools-version: 6.2
// piece-bench: the iPhone app's two ways of transcribing a dictation, compared on the Mac with the phone's
// FluidAudio and models: whole-file after Stop (the app up to build 3) and in pieces while recording
// (V2TPieces, #112). See main.swift.
import PackageDescription

let package = Package(
  name: "PieceBench",
  platforms: [.macOS("15.0")],
  dependencies: [
    // the revision ios/project.yml pins; no traits: ASR only
    .package(url: "https://github.com/FluidInference/FluidAudio.git", revision: "21da845be254c736aa7f02e68e0b5e129f8deb6f", traits: []),
    .package(path: "../../Packages/V2TKeyboardCore"),
  ],
  targets: [
    .executableTarget(
      name: "piece-bench",
      dependencies: [
        .product(name: "FluidAudio", package: "FluidAudio"),
        .product(name: "V2TPieces", package: "V2TKeyboardCore"),
      ],
      path: "Sources"
    )
  ]
)
