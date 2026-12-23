// swift-tools-version: 5.9
// Today's default Mac speech engine (v2t/coreml.py) in Swift, to compare with the Python one (#370). Core ML only,
// macOS 13 like the Mac app; the shorter encoder windows need macOS 15, as in Python. Not shipped.
import PackageDescription

let package = Package(
  name: "v2t-engine",
  platforms: [.macOS(.v13)],
  products: [.library(name: "Engine", targets: ["Engine"])],
  dependencies: [.package(path: "../../engine"), .package(path: "../../ios/Packages/V2TKeyboardCore")],
  targets: [
    .target(
      name: "Engine",
      dependencies: [
        .product(name: "V2TCore", package: "engine"), .product(name: "V2TPieces", package: "V2TKeyboardCore"),
      ]),
    .executableTarget(name: "v2t-engine", dependencies: ["Engine"]),
    .testTarget(name: "EngineTests", dependencies: ["Engine"]),
  ]
)
