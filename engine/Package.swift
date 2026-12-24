// swift-tools-version: 6.0
// The Mac engine in Swift (#370), which takes over from v2t's Python part by part. See README.md.
import PackageDescription

let package = Package(
  name: "V2TEngine",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "V2TCore", targets: ["V2TCore"]),
    .library(name: "V2TStore", targets: ["V2TStore"]),
    .library(name: "V2TDictation", targets: ["V2TDictation"]),
    .library(name: "V2TCommands", targets: ["V2TCommands"]),
    .library(name: "V2TMac", targets: ["V2TMac"]),
  ],
  dependencies: [
    // the cleanup prompt and word guard, and where a recording is cut, shared with the iPhone app
    .package(path: "../ios/Packages/V2TKeyboardCore"),
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
  ],
  targets: [
    // These use Foundation and SQLite only: CI builds and tests them on Linux too
    .target(
      name: "V2TCore",
      dependencies: [
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
        .product(name: "V2TPieces", package: "V2TKeyboardCore"),
      ]),
    .testTarget(name: "V2TCoreTests", dependencies: ["V2TCore"], resources: [.copy("golden.json")]),
    // Sources/V2TStore/Shared links to the files the Mac and iPhone apps compile, in v2t/native/dictionary
    .target(name: "V2TStore", dependencies: ["CSQLite"]),
    .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
    .target(
      name: "V2TDictation",
      dependencies: [
        "V2TCore", "V2TStore",
        .product(name: "V2TCleanup", package: "V2TKeyboardCore"),
        .product(name: "V2TPieces", package: "V2TKeyboardCore"),
      ]),
    .testTarget(name: "V2TDictationTests", dependencies: ["V2TDictation"]),
    .testTarget(name: "V2TStoreTests", dependencies: ["V2TStore"], resources: [.copy("golden.json")]),
    .target(
      name: "V2TCommands", dependencies: ["V2TCore", "V2TDictation", "V2TStore", .product(name: "ArgumentParser", package: "swift-argument-parser")]),
    .testTarget(name: "V2TCommandsTests", dependencies: ["V2TCommands"], resources: [.copy("golden.json")]),
    // the models on Core ML
    .target(
      name: "V2TMac", dependencies: ["V2TCore", "V2TDictation", .product(name: "V2TPieces", package: "V2TKeyboardCore")],
      resources: [.embedInCode("short-windows.lzma")]),
    .testTarget(name: "V2TMacTests", dependencies: ["V2TMac"]),
  ]
)

#if canImport(Darwin)
  // the iPhone app's speech models, through FluidAudio
  package.dependencies.append(.package(path: "../ios/Packages/V2TSpeech"))
  package.targets.first { $0.name == "V2TMac" }?.dependencies.append(.product(name: "V2TSpeech", package: "V2TSpeech"))
#else
  // Apple's CryptoKit, elsewhere
  package.dependencies.append(.package(url: "https://github.com/apple/swift-crypto", from: "5.0.0"))
  package.targets.first { $0.name == "V2TCore" }?.dependencies.append(.product(name: "Crypto", package: "swift-crypto"))
  package.products.removeAll { $0.name == "V2TMac" }
  package.targets.removeAll { $0.name.hasPrefix("V2TMac") }
#endif
