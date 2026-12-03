// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "LocalScribe", platforms: [.macOS(.v15)],
    products: [.executable(name: "LocalScribe", targets: ["LocalScribe"])],
    dependencies: [.package(path: "Core"), .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.14.0")],
    targets: [.executableTarget(name: "LocalScribe", dependencies: [.product(name: "LocalScribeCore", package: "Core"), .product(name: "FluidAudio", package: "FluidAudio")])],
    swiftLanguageModes: [.v5]
)
