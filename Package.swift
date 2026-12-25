// swift-tools-version: 6.0
import PackageDescription

// On the Mac it draws with the frameworks of the system, and on Windows with those that take their place.
#if os(Windows)
let platformPackages: [Package.Dependency] = [.package(path: "../AtomicGraphics"), .package(path: "../AtomicText")]
let platformDependencies: [Target.Dependency] = [
    .product(name: "AtomicGraphics", package: "AtomicGraphics"), .product(name: "AtomicText", package: "AtomicText"),
]
#else
let platformPackages: [Package.Dependency] = []
let platformDependencies: [Target.Dependency] = []
#endif

let package = Package(
    name: "AtomicRender",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AtomicRender", targets: ["AtomicRender"])],
    dependencies: platformPackages,
    targets: [
        .target(name: "AtomicRender", dependencies: platformDependencies),
        .testTarget(name: "AtomicRenderTests", dependencies: ["AtomicRender"], exclude: ["Fixtures"]),
    ]
)
