import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@MainActor @Suite struct NativeMacRendererTests {
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        let offset = y * image.bytesPerRow + x * 4
        return (0..<4).map { Int(bytes[offset + $0]) }
    }

    private func encodedImage() throws -> Data {
        // Red top row, blue bottom row: an asymmetric fixture detects image inversion.
        let data = Data([255, 0, 0, 255, 255, 0, 0, 255, 0, 0, 255, 255, 0, 0, 255, 255])
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func aSymbolGivenByTheResolverIsPaintedInItsTint() throws {
        let shape = try NativeMacRenderer().image(RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 10, height: 20)), paint: .color(.black)),
        ]), width: 20, height: 20)
        let symbol = RenderImage(source: .systemSymbol("mine", pointSize: 20, tint: .init(red: 1, green: 0, blue: 0)))
        let image = try NativeMacRenderer(imageResolver: { _ in shape }).image(
            RenderDisplayList(commands: [.image(symbol, in: .init(x: 0, y: 0, width: 20, height: 20))]), width: 20, height: 20)
        #expect(try pixel(image, 4, 10) == [255, 0, 0, 255])
        #expect(try pixel(image, 16, 10) == [0, 0, 0, 0])
    }

    @Test func nativeSceneDrawsCurvesTextImageGradientAndNestedClips() throws {
        let red = RenderColor(red: 1, green: 0, blue: 0)
        let green = RenderColor(red: 0, green: 1, blue: 0)
        let blue = RenderColor(red: 0, green: 0, blue: 1)
        let curve = RenderPath(elements: [
            .move(.init(x: 5, y: 5)),
            .quad(control: .init(x: 35, y: 5), end: .init(x: 35, y: 35)),
            .cubic(control1: .init(x: 25, y: 35), control2: .init(x: 5, y: 25), end: .init(x: 5, y: 5)), .close,
        ])
        let scene = RenderDisplayList(commands: [
            .fill(curve, paint: .color(red)),
            .fill(.rect(.init(x: 45, y: 5, width: 70, height: 30)), paint: .linearGradient(
                stops: [.init(color: red, location: 0), .init(color: green, location: 0.5), .init(color: blue, location: 1)],
                start: .init(x: 45, y: 5), end: .init(x: 115, y: 5))),
            .text(.init("AtomicRender", fontSize: 16), in: .init(x: 5, y: 45, width: 140, height: 25)),
            .image(.init(source: .encoded(try encodedImage()), interpolation: .nearest), in: .init(x: 5, y: 80, width: 20, height: 20)),
            .save,
            .clip(.rect(.init(x: 45, y: 80, width: 20, height: 20))),
            .save,
            .clip(.rect(.init(x: 55, y: 80, width: 20, height: 20))),
            .fill(.rect(.init(x: 40, y: 75, width: 40, height: 30)), paint: .color(blue)),
            .restore, .restore,
            .fill(.rect(.init(x: 80, y: 80, width: 5, height: 5)), paint: .color(green)),
        ])
        let renderer = NativeMacRenderer()
        let image = try renderer.image(scene, width: 160, height: 115)
        #expect(try pixel(image, 25, 20)[0] > 200) // Inside the quadratic boundary.
        #expect(try pixel(image, 6, 34)[3] == 0) // Bounding-box fill would incorrectly paint here.
        #expect(try pixel(image, 80, 15)[1] > 240) // The middle gradient stop survives.
        #expect(try pixel(image, 10, 82)[0] > 240)
        #expect(try pixel(image, 10, 97)[2] > 240)
        #expect(try pixel(image, 50, 90)[3] == 0)
        #expect(try pixel(image, 60, 90)[2] > 240)
        #expect(try pixel(image, 70, 90)[3] == 0)
        #expect(try pixel(image, 82, 82)[1] > 240) // Restore removes both clips.
        var textPixels = 0
        for y in 45..<70 { for x in 5..<145 { if try pixel(image, x, y)[3] > 0 { textPixels += 1 } } }
        #expect(textPixels > 50)
        let scaled = try renderer.image(scene, width: 160, height: 115, scale: 2)
        #expect(scaled.width == 320 && scaled.height == 230)
        #expect(try pixel(scaled, 120, 180)[2] > 240)
        if let output = ProcessInfo.processInfo.environment["ATOMIC_RENDER_SCENE_PATH"] {
            let url = URL(fileURLWithPath: output)
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            let preview = try renderer.image(.init(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 160, height: 115)),
                      paint: .color(.init(red: 0.96, green: 0.97, blue: 0.98))),
            ] + scene.commands), width: 160, height: 115, scale: 2)
            CGImageDestinationAddImage(destination, preview, nil)
            #expect(CGImageDestinationFinalize(destination))
        }
    }

    @Test func aliasedClipLeavesNoPartiallyCoveredPixels() throws {
        let path = RenderPath.ellipse(in: .init(x: 1, y: 1, width: 8, height: 8))
        let canvas = RenderPath.rect(.init(x: 0, y: 0, width: 10, height: 10))
        let renderer = NativeMacRenderer()
        for clip in [RenderCommand.clip(path), .clipAliased(path)] {
            let image = try renderer.image(.init(commands: [
                .save, clip, .fill(canvas, paint: .color(.white)), .restore,
            ]), width: 10, height: 10)
            let alpha = try (0..<10).flatMap { y in try (0..<10).map { x in try pixel(image, x, y)[3] } }
            #expect(alpha.contains(0) && alpha.contains(255))
            #expect(alpha.contains { (1..<255).contains($0) } == (clip == .clip(path)))
        }
    }

    @Test func opacityCompositesTheWholeGroupAndMalformedScopesFail() throws {
        let path = RenderPath.rect(.init(x: 0, y: 0, width: 10, height: 10))
        let renderer = NativeMacRenderer()
        let image = try renderer.image(.init(commands: [
            .beginLayer(opacity: 0.5), .fill(path, paint: .color(.white)),
            .fill(path, paint: .color(.white)), .endLayer,
        ]), width: 10, height: 10)
        #expect(try abs(pixel(image, 5, 5)[3] - 128) <= 1)
        #expect(throws: RenderError.unbalancedState) {
            try renderer.image(.init(commands: [.save, .beginLayer(), .restore, .endLayer]), width: 10, height: 10)
        }
        #expect(throws: RenderError.invalidGradient) {
            try renderer.image(.init(commands: [.fill(path, paint: .linearGradient(stops: [], start: .init(x: 0, y: 0), end: .init(x: 10, y: 0)))]), width: 10, height: 10)
        }
        #expect(throws: RenderError.imageUnavailable) {
            try renderer.image(.init(commands: [.image(.init(source: .encoded(Data())), in: .init(x: 0, y: 0, width: 10, height: 10))]), width: 10, height: 10)
        }
    }
}
#endif
