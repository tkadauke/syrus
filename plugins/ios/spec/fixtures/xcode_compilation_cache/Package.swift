// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "MixedCacheFixture",
  platforms: [.macOS(.v15)],
  products: [.executable(name: "MixedCacheFixture", targets: ["MixedCacheFixture"])],
  targets: [
    .target(name: "ObjCHelper", publicHeadersPath: "include"),
    .executableTarget(name: "MixedCacheFixture", dependencies: ["ObjCHelper"])
  ]
)
