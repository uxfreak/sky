// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "sky",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "sky", targets: ["sky"]),
    .library(name: "SkyKit", targets: ["SkyKit"]),
  ],
  targets: [
    .target(name: "SkyKit", linkerSettings: [.linkedLibrary("sqlite3")]),
    .executableTarget(name: "sky", dependencies: ["SkyKit"]),
    .executableTarget(name: "sky-tests", dependencies: ["SkyKit"]),
  ],
  swiftLanguageModes: [.v5]
)
