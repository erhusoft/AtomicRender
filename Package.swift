// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AtomicRender",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AtomicRender", targets: ["AtomicRender"])],
    targets: [
        .target(name: "AtomicRender"),
        .testTarget(name: "AtomicRenderTests", dependencies: ["AtomicRender"], exclude: ["Fixtures"]),
    ]
)
