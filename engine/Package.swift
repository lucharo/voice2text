// swift-tools-version: 6.0
// The Mac engine in Swift (#370), which takes over from v2t's Python part by part. See README.md.
import PackageDescription

let package = Package(
  name: "V2TEngine",
  platforms: [.macOS(.v13)],
  products: [.library(name: "V2TCore", targets: ["V2TCore"])],
  dependencies: [
    // the cleanup prompt and word guard, and where a recording is cut, shared with the iPhone app
    .package(path: "../ios/Packages/V2TKeyboardCore")
  ],
  targets: [
    // Foundation only: CI builds and tests it on Linux too
    .target(
      name: "V2TCore",
      dependencies: [
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
        .product(name: "V2TPieces", package: "V2TKeyboardCore"),
      ]),
    .testTarget(name: "V2TCoreTests", dependencies: ["V2TCore"], resources: [.copy("golden.json")]),
  ]
)
