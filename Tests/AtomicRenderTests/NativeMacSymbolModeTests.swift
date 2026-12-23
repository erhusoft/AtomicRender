import Testing
import AtomicRender
#if os(macOS)
import AppKit

/// Symbols drawn in each rendering mode.
@MainActor @Suite struct NativeMacSymbolModeTests {
    /// The RGBA bytes of `symbol` drawn at 2x in a 60 by 60 canvas.
    private func pixels(_ symbol: String, tint: RenderColor, mode: RenderSymbolMode) throws -> [UInt8] {
        let context = try #require(CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 480,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: 120)
        context.scaleBy(x: 2, y: -2)
        try NativeMacRenderer().render(.init(commands: [
            .image(.init(source: .systemSymbol(symbol, pointSize: 40, tint: tint, mode: mode)),
                   in: .init(x: 5, y: 5, width: 50, height: 50)),
        ]), in: context)
        let data = try #require(context.data).bindMemory(to: UInt8.self, capacity: 480 * 120)
        return Array(UnsafeBufferPointer(start: data, count: 480 * 120))
    }

    /// Whether any visible pixel has a color, not a gray.
    private func hasColor(_ bytes: [UInt8]) -> Bool {
        stride(from: 0, to: bytes.count, by: 4).contains { i in
            bytes[i + 3] > 200 && (max(bytes[i], bytes[i + 1], bytes[i + 2]) - min(bytes[i], bytes[i + 1], bytes[i + 2])) > 60
        }
    }

    @Test func aMonochromeSymbolIsDrawnInItsTint() throws {
        #expect(!hasColor(try pixels("cloud.sun.rain.fill", tint: .black, mode: .monochrome)))
    }

    @Test func aMulticolorSymbolKeepsItsOwnColors() throws {
        #expect(hasColor(try pixels("cloud.sun.rain.fill", tint: .black, mode: .multicolor)))
    }

    @Test func theLayersWithoutAColorTakeTheOpacityOfTheTint() throws {
        var image = RenderImage(source: .systemSymbol("folder.badge.plus", pointSize: 40, tint: .init(red: 0, green: 0, blue: 0, alpha: 0.5),
                                                      mode: .multicolor))
        image.symbolInk = .init(x: 0, y: 0, width: 1, height: 1)
        let context = try #require(CGContext(data: nil, width: 120, height: 120, bitsPerComponent: 8, bytesPerRow: 480,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        try NativeMacRenderer().render(.init(commands: [.image(image, in: .init(x: 0, y: 0, width: 120, height: 120))]), in: context)
        let data = try #require(context.data).bindMemory(to: UInt8.self, capacity: 480 * 120)
        let black = stride(from: 0, to: 480 * 120, by: 4).filter { data[$0 + 3] > 0 && data[$0] == 0 && data[$0 + 1] == 0 && data[$0 + 2] == 0 }
        #expect(black.count { abs(Int(data[$0 + 3]) - 128) < 2 } > black.count / 2)
    }

    @Test func aHierarchicalSymbolDrawsItsLayersInShadesOfTheTint() throws {
        let red = RenderColor(red: 1, green: 0, blue: 0, alpha: 1)
        let monochrome = try pixels("cloud.sun.rain.fill", tint: red, mode: .monochrome)
        let hierarchical = try pixels("cloud.sun.rain.fill", tint: red, mode: .hierarchical)
        #expect(monochrome != hierarchical)
        // Still red: no pixel with green or blue.
        #expect(stride(from: 0, to: hierarchical.count, by: 4).allSatisfy { hierarchical[$0 + 1] < 40 && hierarchical[$0 + 2] < 40 })
    }

    @Test func aPaletteSymbolUsesItsColorsInOrder() throws {
        let palette = try pixels("cloud.sun.rain.fill", tint: .black, mode: .palette([
            RenderColor(red: 0, green: 0, blue: 1, alpha: 1), RenderColor(red: 1, green: 0, blue: 0, alpha: 1),
        ]))
        #expect(hasColor(palette))
    }

    @Test func monochromeIsTheDefault() {
        let source = RenderImage.Source.systemSymbol("star", pointSize: 10, tint: nil)
        #expect(source == .systemSymbol("star", pointSize: 10, tint: nil, mode: .monochrome))
    }
}
#endif
