// swift-tools-version:6.0
import PackageDescription

// Apple's Foundation Model as a Mac cleanup, timed and written as the iPhone bench's rows (#129).
let package = Package(
  name: "MacAFM",
  platforms: [.macOS("26.0")],
  targets: [.executableTarget(name: "mac-afm", path: "Sources/MacAFM")]
)
