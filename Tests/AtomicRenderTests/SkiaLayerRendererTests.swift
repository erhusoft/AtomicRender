#if os(macOS)
import CoreGraphics
import Testing
@testable import AtomicRender

/// Skia draws a list as CoreGraphics does: what it draws itself, and what it gives CoreGraphics to draw apart.
@Suite(.serialized) @MainActor
struct SkiaLayerRendererTests {
    /// The RGBA pixels, premultiplied, that CoreGraphics and Skia draw for `list` at `scale`.
    private func pixels(_ list: RenderDisplayList, width: Int, height: Int,
                        scale: Double = 1) throws -> (native: [UInt8], skia: [UInt8]) {
        let image = try NativeMacRenderer().image(list, width: Double(width), height: Double(height), scale: scale)
        let w = Int(Double(width) * scale), h = Int(Double(height) * scale)
        var native = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        native.withUnsafeMutableBytes { raw in
            let bitmap = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            bitmap?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let read = try #require(renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0),
                                                       frame: CGRect(x: 0, y: 0, width: width, height: height), scale: scale))
        #expect(read.width == w)
        // BGRA to RGBA.
        var skia = read.pixels
        for index in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(index, index + 2) }
        return (native, skia)
    }

    /// How far apart two drawings are: the mean difference, and the part of the values that differ by more than 48.
    private func difference(_ one: [UInt8], _ other: [UInt8]) -> (mean: Double, far: Double) {
        var total = 0, far = 0
        for (a, b) in zip(one, other) {
            let d = abs(Int(a) - Int(b))
            total += d
            if d > 48 { far += 1 }
        }
        return (Double(total) / Double(one.count), Double(far) / Double(one.count))
    }

    private let red = RenderColor(red: 1, green: 0, blue: 0)
    private let blue = RenderColor(red: 0, green: 0, blue: 1)

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func shapesAreDrawnAsCoreGraphicsDrawsThem() throws {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 4, y: 4, width: 40, height: 20)), paint: .color(red)),
            .fill(.ellipse(in: .init(x: 50, y: 4, width: 30, height: 30)), paint: .color(blue)),
            .stroke(.line(from: .init(x: 4, y: 40), to: .init(x: 90, y: 56)), paint: .color(.init(red: 0, green: 0.5, blue: 0)),
                    style: .init(width: 3, lineCap: .round)),
            .save,
            .transform(.init(a: 1, b: 0, c: 0, d: 1, tx: 10, ty: 0)),
            .opacity(0.5),
            .fill(.roundedRect(.init(x: 60, y: 40, width: 30, height: 20), radius: 6), paint: .color(red)),
            .restore,
        ])
        for scale in [1.0, 2.0] {
            let (native, skia) = try pixels(list, width: 100, height: 64, scale: scale)
            let apart = difference(native, skia)
            #expect(apart.mean < 2 && apart.far < 0.01, "scale \(scale): \(apart)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func whatSkiaDoesNotDrawIsDrawnByCoreGraphicsInItsPlace() throws {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 64)), paint: .color(.init(red: 1, green: 1, blue: 1))),
            .beginBlur(radius: 3, bounds: .init(x: 0, y: 0, width: 100, height: 64)),
            .fill(.rect(.init(x: 20, y: 16, width: 60, height: 30)), paint: .color(red)),
            .endBlur,
        ])
        let (native, skia) = try pixels(list, width: 100, height: 64, scale: 2)
        let apart = difference(native, skia)
        #expect(apart.mean < 1 && apart.far == 0, "\(apart)")
    }

    private let stops: [RenderGradientStop] = [
        .init(color: .init(red: 1, green: 0, blue: 0), location: 0),
        .init(color: .init(red: 0, green: 1, blue: 0, alpha: 0.5), location: 0.4),
        .init(color: .init(red: 0, green: 0, blue: 1), location: 1),
    ]

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func gradientsArePaintedAsCoreGraphicsPaintsThem() throws {
        let box = RenderPath.rect(.init(x: 4, y: 4, width: 92, height: 56))
        let paints: [(String, RenderPaint, Double)] = [
            ("linear", .linearGradient(stops: stops, start: .init(x: 20, y: 10), end: .init(x: 80, y: 50)), 1),
            ("radial", .radialGradient(stops: stops, center: .init(x: 50, y: 32), startRadius: 4, endRadius: 30), 1),
            ("elliptic", .radialGradient(stops: stops, center: .init(x: 50, y: 32), startRadius: 0, endRadius: 40,
                                         heightScale: 0.5), 1),
            // CoreGraphics has no conic gradient: it paints 360 wedges of one color each.
            // Its wedges cover some pixels twice, so a translucent color would be more opaque there.
            ("conic", .conicGradient(stops: stops.map { .init(color: .init(red: $0.color.red, green: $0.color.green,
                                                                          blue: $0.color.blue), location: $0.location) },
                                     center: .init(x: 50, y: 32), angle: 0.7), 3),
        ]
        for (name, paint, limit) in paints {
            let (native, skia) = try pixels(RenderDisplayList(commands: [.fill(box, paint: paint)]), width: 100, height: 64, scale: 2)
            let apart = difference(native, skia)
            #expect(apart.mean < limit && apart.far < 0.002, "\(name): \(apart)")
        }
        let stroked = RenderDisplayList(commands: [
            .opacity(0.7),
            .stroke(.ellipse(in: .init(x: 10, y: 8, width: 80, height: 48)),
                    paint: .linearGradient(stops: stops, start: .init(x: 10, y: 0), end: .init(x: 90, y: 0)),
                    style: .init(width: 6)),
        ])
        let (native, skia) = try pixels(stroked, width: 100, height: 64, scale: 2)
        let apart = difference(native, skia)
        #expect(apart.mean < 1 && apart.far < 0.005, "stroke: \(apart)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func aShadowFallsWhereCoreGraphicsCastsIt() throws {
        for scale in [1.0, 2.0] {
            let list = RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 120, height: 80)), paint: .color(.white)),
                .beginLayer(opacity: 0.9, shadow: RenderShadow(offset: .init(x: 6, y: 8), blur: 10,
                                                               color: .init(red: 0, green: 0, blue: 0, alpha: 0.5))),
                .fill(.roundedRect(.init(x: 20, y: 14, width: 60, height: 36), radius: 8), paint: .color(red)),
                .endLayer,
            ])
            let (native, skia) = try pixels(list, width: 120, height: 80, scale: scale)
            let apart = difference(native, skia)
            #expect(apart.mean < 2 && apart.far < 0.002, "scale \(scale): \(apart)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func aShadowTurnsAndGrowsWithWhatCastsIt() throws {
        // A quarter turn, one and a half times as large.
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 120, height: 100)), paint: .color(.white)),
            .save,
            .transform(.init(a: 0, b: 1.5, c: -1.5, d: 0, tx: 100, ty: 10)),
            .beginLayer(shadow: RenderShadow(offset: .init(x: 4, y: 6), blur: 6, color: .init(red: 0, green: 0, blue: 0.4, alpha: 0.6))),
            .fill(.rect(.init(x: 10, y: 10, width: 40, height: 24)), paint: .color(red)),
            .endLayer,
            .restore,
        ])
        let (native, skia) = try pixels(list, width: 120, height: 100, scale: 2)
        let apart = difference(native, skia)
        #expect(apart.mean < 2 && apart.far < 0.002, "\(apart)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func aLineOfTextIsDrawnWhereCoreGraphicsDrawsIt() throws {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 160, height: 30)), paint: .color(.init(red: 1, green: 1, blue: 1))),
            .text(.init("Atomic graph", fontSize: 14), in: .init(x: 6, y: 6, width: 150, height: 18)),
        ])
        let (native, skia) = try pixels(list, width: 160, height: 30, scale: 2)
        // Only the edges of the letters are smoothed apart.
        let apart = difference(native, skia)
        #expect(apart.mean < 6 && apart.far < 0.045, "\(apart)")
    }
}
#endif
