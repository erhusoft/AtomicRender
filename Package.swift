// swift-tools-version: 6.0
import PackageDescription

// On the Mac it draws with the frameworks of the system, and on Windows with those that take their place. Images are
// decoded with AtomicGraphics on both.
#if os(Windows)
let platformPackages: [Package.Dependency] = [.package(path: "../AtomicGraphics"), .package(path: "../AtomicText")]
let platformDependencies: [Target.Dependency] = [
    .product(name: "AtomicGraphics", package: "AtomicGraphics"),
    .product(name: "AtomicText", package: "AtomicText"),
    .product(name: "CSkia", package: "AtomicGraphics"),
]
#else
let platformPackages: [Package.Dependency] = [.package(path: "../AtomicGraphics")]
// Skia draws on the GPU of the Mac, when it is built (AtomicGraphics/Scripts/build-skia.sh).
let platformDependencies: [Target.Dependency] = [
    .product(name: "AtomicGraphics", package: "AtomicGraphics"), .product(name: "CSkia", package: "AtomicGraphics"),
]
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
