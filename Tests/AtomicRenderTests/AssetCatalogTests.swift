import Foundation
import Testing
@testable import AtomicRender

/// The colors and images of an asset catalog read from its folder, as SwiftPM copies it where nothing compiles it.
///
/// What is expected is what the Mac gives for the same catalog compiled by `actool` (macOS 15): `NSColor(named:bundle:)`
/// in extended sRGB, in aqua and darkAqua, and `Bundle.image(forResource:)` with its size and the file drawn for each
/// scale and appearance.
@Suite("AssetCatalogTests")
struct AssetCatalogTests {
    static let bundle = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Catalog").path

    /// Light and dark, in red, green, blue and alpha; nil where the Mac finds nothing.
    static let colors: [(String, [Double]?, [Double]?)] = [
        ("Hex", [0.8, 0.4, 0.2, 1], nil),
        ("Float", [0.8, 0.4, 0.2, 0.5], nil),
        ("Int8", [0.8, 0.4, 0.2, 1], nil),
        ("IntOne", [0.0039, 0, 0, 0.0039], nil),
        ("P3", [1.0931, -0.2268, -0.1501, 1], nil),
        ("P3Mid", [0.1430, 0.6088, 0.9252, 1], nil),
        ("ExtSRGB", [1.2, -0.1, 0.5, 1], nil),
        ("ExtLinear", [0.7354, 0.4845, 0.2478, 1], nil),
        ("Gray", [0.5, 0.5, 0.5, 1], nil),
        ("ExtGray", [0.5, 0.5, 0.5, 0.8], nil),
        ("NoSpace", [0.8596, 0.3704, 0.1235, 1], nil),
        ("Dark", [0.8, 0.4, 0.2, 1], [0.2, 0.4, 0.8, 0.5]),
        ("LightDark", [0.9, 0.9, 0.9, 0.0039], [0.5, 0.5, 0.5, 0.0039]),
        ("MacIdiom", [0, 0.0039, 0, 0.0039], nil),
        ("Contrast", [0.5, 0, 0, 0.0039], nil),
        ("OnlyDark", nil, nil),
        ("Spaced Name", [0.25, 0.5, 0.75, 0.0039], nil),
        ("Group/InGroup", nil, nil),
        ("InGroup", [0, 0.5, 0, 0.0039], nil),
        ("Space/InSpace", [0.5, 0, 0.5, 0.0039], nil),
        ("InSpace", nil, nil),
        ("hex", nil, nil),
        ("Missing", nil, nil),
    ]

    @Test func colorsAreThoseOfTheMac() throws {
        for (name, light, dark) in Self.colors {
            let found = AssetCatalogs.color(named: name, bundle: Self.bundle)
            guard let light else {
                #expect(found == nil, "\(name)")
                continue
            }
            let color = try #require(found, "\(name)")
            func parts(_ color: RenderColor) -> [Double] { [color.red, color.green, color.blue, color.alpha] }
            #expect(zip(parts(color.light), light).allSatisfy { abs($0 - $1) < 0.0005 }, "\(name): \(parts(color.light))")
            let darkParts = parts(color.dark ?? color.light)
            #expect(zip(darkParts, dark ?? light).allSatisfy { abs($0 - $1) < 0.0005 }, "\(name) dark: \(darkParts)")
            #expect(color.systemName == nil)
        }
    }

    @Test func colorsOfTheSystemAreTold() {
        #expect(AssetCatalogs.color(named: "SysBlue", bundle: Self.bundle)?.systemName == "systemBlueColor")
        #expect(AssetCatalogs.color(named: "SysLabel", bundle: Self.bundle)?.systemName == "labelColor")
        #expect(AssetCatalogs.color(named: "SysAccent", bundle: Self.bundle)?.systemName == "systemRedColor")
    }

    /// The size in points, and the file drawn at 1x and 2x in light and dark; nil where the Mac finds nothing.
    static let images: [(String, (Double, Double)?, [String])] = [
        ("Scales", (10, 8), ["a.png", "a.png", "a@2x.png", "a@2x.png"]),
        ("Only2x", (10, 8), ["b@2x.png", "b@2x.png", "b@2x.png", "b@2x.png"]),
        ("Only3x", nil, []),
        ("Single", (7, 5), ["d.png", "d.png", "d.png", "d.png"]),
        ("DarkImg", (4, 4), ["e.png", "e-dark.png", "e.png", "e-dark.png"]),
        ("MacImg", (6, 6), ["f-mac.png", "f-mac.png", "f-mac.png", "f-mac.png"]),
        ("Template", (4, 4), ["g.png", "g.png", "g.png", "g.png"]),
        ("Space/SpacedImg", (3, 3), ["i.png", "i.png", "i.png", "i.png"]),
        ("SpacedImg", nil, []),
        ("GroupedImg", (3, 3), ["j.png", "j.png", "j.png", "j.png"]),
        ("Group/GroupedImg", nil, []),
        ("OnlyDarkImg", (4, 4), ["k.png", "k.png", "k.png", "k.png"]),
        ("Mixed2x1x", (10, 10), ["m.png", "m.png", "m@2x.png", "m@2x.png"]),
        ("scales", nil, []),
        ("Missing", nil, []),
    ]

    @Test func imagesAreThoseOfTheMac() throws {
        for (name, size, files) in Self.images {
            let found = AssetCatalogs.imageSize(named: name, bundle: Self.bundle)
            guard let size else {
                #expect(found == nil, "\(name)")
                #expect(AssetCatalogs.image(named: name, bundle: Self.bundle, scale: 1, isDark: false) == nil, "\(name)")
                continue
            }
            let points = try #require(found, "\(name)")
            #expect(points.width == size.0 && points.height == size.1, "\(name): \(points)")
            let chosen = [(1.0, false), (1, true), (2, false), (2, true)].map {
                AssetCatalogs.image(named: name, bundle: Self.bundle, scale: $0.0, isDark: $0.1)?.url.lastPathComponent ?? "-"
            }
            #expect(chosen == files, "\(name)")
        }
    }

    @Test func aNamedSourceBecomesItsFile() {
        let source = RenderImage.Source.named("Scales", bundlePath: Self.bundle)
        guard case .file(let url) = AssetCatalogs.resolved(source, scale: 2, isDark: false) else {
            Issue.record("not resolved")
            return
        }
        #expect(url.lastPathComponent == "a@2x.png")
        let loose = RenderImage.Source.named("NotInACatalog", bundlePath: Self.bundle)
        #expect(AssetCatalogs.resolved(loose, scale: 1, isDark: false) == loose)
    }

    #if os(Windows)
    /// The renderer draws the file of the scale and appearance: red at 1x, blue at 2x, green in dark.
    @MainActor @Test func theRendererDrawsTheFileForTheScaleAndAppearance() throws {
        func middle(_ name: String, scale: Double, isDark: Bool) throws -> [UInt8] {
            var image = RenderImage(source: .named(name, bundlePath: Self.bundle))
            image.isDark = isDark
            let list = RenderDisplayList(commands: [.image(image, in: RenderRect(x: 0, y: 0, width: 4, height: 4))])
            let side = Int(4 * scale)
            let pixels = try WindowsRenderer().pixels(of: list, width: side, height: side, scale: scale)
            let at = ((side / 2) * side + side / 2) * 4
            return [pixels[at + 2], pixels[at + 1], pixels[at]]
        }
        #expect(try middle("Scales", scale: 1, isDark: false) == [255, 0, 0])
        #expect(try middle("Scales", scale: 2, isDark: false) == [0, 0, 255])
        #expect(try middle("DarkImg", scale: 1, isDark: false) == [255, 0, 0])
        #expect(try middle("DarkImg", scale: 1, isDark: true) == [0, 255, 0])
    }
    #endif
}
