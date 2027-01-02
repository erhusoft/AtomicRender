#if os(macOS)
import AppKit
import CoreGraphics
import Foundation
import ImageIO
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
        // Controls wider than the bitmap cache limit (> 600 pt) fall back to CoreGraphics apart.
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 640, height: 64)), paint: .color(.init(red: 1, green: 1, blue: 1))),
            .control(RenderControl(.pushButton), in: .init(x: 10, y: 18, width: 620, height: 24)),
        ])
        let (native, skia) = try pixels(list, width: 640, height: 64, scale: 1)
        let apart = difference(native, skia)
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        _ = renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0), frame: CGRect(x: 0, y: 0, width: 640, height: 64), scale: 1)
        #expect(renderer.drawnApart == 1 && renderer.apartBreakdown["control(pushButton)"] == 1 && apart.mean < 1 && apart.far == 0,
                "\(apart), breakdown: \(renderer.apartBreakdown)")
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
        #expect(apart.mean < 2.5 && apart.far < 0.025, "\(apart)")
    }

    private func textPixels(_ text: RenderText, width: Double, height: Double) throws -> (mean: Double, far: Double) {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: width, height: height)), paint: .color(.white)),
            .text(text, in: .init(x: 4, y: 4, width: width - 8, height: height - 8)),
        ])
        let (native, skia) = try pixels(list, width: Int(width), height: Int(height), scale: 2)
        return difference(native, skia)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func textOfManyStylesIsSetAsCoreGraphicsSetsIt() throws {
        var text = RenderText("Plain bold italic red mono", fontSize: 15)
        var bold = RenderTextRun(location: 6, length: 4)
        bold.weight = 700
        var italic = RenderTextRun(location: 11, length: 6)
        italic.isItalic = true
        italic.fontSize = 19
        var red = RenderTextRun(location: 18, length: 3)
        red.color = .init(red: 0.9, green: 0.1, blue: 0.1)
        var mono = RenderTextRun(location: 22, length: 4)
        mono.design = .monospaced
        text.runs = [bold, italic, red, mono]
        let apart = try textPixels(text, width: 260, height: 34)
        #expect(apart.mean < 3 && apart.far < 0.025, "\(apart)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func textOfManyLinesAndCutShortIsSetAsCoreGraphicsSetsIt() throws {
        let words = "Skia draws the letters CoreText sets, line by line, as CoreGraphics would draw them here."
        var wrapped = RenderText(words, fontSize: 13, alignment: .center)
        wrapped.lineLimit = 3
        let lines = try textPixels(wrapped, width: 180, height: 70)
        #expect(lines.mean < 4 && lines.far < 0.04, "lines: \(lines)")
        var cut = RenderText(words, fontSize: 13)
        cut.lineLimit = 1
        let short = try textPixels(cut, width: 140, height: 26)
        #expect(short.mean < 3 && short.far < 0.03, "cut short: \(short)")
    }

    /// How far apart CoreGraphics and Skia draw `text` at `y`, and how many runs Skia gave CoreGraphics to draw apart.
    private func decoratedPixels(_ text: RenderText, width: Double, height: Double, y: Double = 4,
                                 scale: Double) throws -> (mean: Double, far: Double, drawnApart: Int) {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: width, height: height)), paint: .color(.white)),
            .text(text, in: .init(x: 4, y: y, width: width - 8, height: height - 8)),
        ])
        let (native, skia) = try pixels(list, width: Int(width), height: Int(height), scale: scale)
        let apart = difference(native, skia)
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        _ = renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0), frame: CGRect(x: 0, y: 0, width: width, height: height),
                                   scale: scale)
        return (apart.mean, apart.far, renderer.drawnApart)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func textWithBackgroundsAndLinesUnderAndThroughIsDrawnAsCoreGraphicsDrawsIt() throws {
        var underlined = RenderText("Underlined with descenders gjpqy", fontSize: 14)
        underlined.isUnderlined = true
        var struck = RenderText("Struck through all along", fontSize: 15)
        struck.isStrikethrough = true
        var parts = RenderText("Plain marked under dashed through blue", fontSize: 13)
        var marked = RenderTextRun(location: 6, length: 6)
        marked.background = .init(red: 1, green: 0.9, blue: 0.2)
        var under = RenderTextRun(location: 13, length: 5)
        under.isUnderlined = true
        under.underlineStyle = .init(color: .init(red: 0.9, green: 0.1, blue: 0.1))
        var dashed = RenderTextRun(location: 19, length: 14)
        dashed.isStrikethrough = true
        dashed.strikethroughStyle = .init(pattern: .dash)
        dashed.weight = 700
        var blue = RenderTextRun(location: 34, length: 4)
        blue.isStrikethrough = true
        blue.strikethroughStyle = .init(color: .init(red: 0.1, green: 0.2, blue: 0.9))
        blue.fontSize = 18
        parts.runs = [marked, under, dashed, blue]
        var lines = RenderText("Lines under every line of a text that is long enough to wrap", fontSize: 12, alignment: .center)
        lines.isUnderlined = true
        lines.lineLimit = 3
        var large = RenderText("Large", fontSize: 30)
        large.isUnderlined = true
        large.isStrikethrough = true
        let cases: [(String, RenderText, Double, Double, Double)] = [
            ("underlined", underlined, 240, 30, 4), ("underlined, half a pixel down", underlined, 240, 30, 4.25),
            ("struck", struck, 220, 30, 4), ("parts", parts, 300, 34, 4), ("lines", lines, 180, 64, 4),
            ("large", large, 120, 50, 4.5),
        ]
        for (name, text, width, height, y) in cases {
            // Letters of single pixels are smoothed further apart.
            // Large letters have more edges: alone they differ by 3.8.
            for (scale, mean, far) in [(1.0, 4.5, 0.04), (2.0, name == "large" ? 4 : 3, 0.03)] {
                let apart = try decoratedPixels(text, width: width, height: height, y: y, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < mean && apart.far < far, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func lettersOfAGradientArePaintedAsCoreGraphicsPaintsThem() throws {
        let stops: [RenderGradientStop] = [.init(color: .init(red: 0.9, green: 0.1, blue: 0.3), location: 0),
                                           .init(color: .init(red: 0.1, green: 0.3, blue: 0.9), location: 1)]
        var linear = RenderText("A gradient over the letters", fontSize: 18)
        linear.gradient = .init(.linearGradient(stops: stops, start: .init(x: 0, y: 0), end: .init(x: 1, y: 0)))
        var radial = RenderText("Round, in two lines of letters", fontSize: 16)
        radial.gradient = .init(.radialGradient(stops: stops, center: .init(x: 0.5, y: 0.5), startRadius: 0, endRadius: 0.6),
                                isElliptical: true)
        var part = RenderText("Only these words are colored", fontSize: 15)
        var colored = RenderTextRun(location: 5, length: 11)
        colored.gradient = .init(.linearGradient(stops: stops, start: .init(x: 0, y: 0), end: .init(x: 0, y: 1)))
        colored.weight = 700
        part.runs = [colored]
        let cases: [(String, RenderText, Double, Double)] = [
            ("linear", linear, 260, 34), ("radial", radial, 150, 60), ("part", part, 240, 30),
        ]
        for (name, text, width, height) in cases {
            // The gradient is mixed a little apart over the letters: 3.3 where plain ones of one color are 2.3.
            for (scale, mean) in [(1.0, 4.5), (2.0, 3.5)] {
                let apart = try decoratedPixels(text, width: width, height: height, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < mean && apart.far < 0.04, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func gradientsOverDecoratedLettersMatchCoreGraphics() throws {
        let stops: [RenderGradientStop] = [.init(color: .init(red: 0.9, green: 0.1, blue: 0.2), location: 0),
                                           .init(color: .init(red: 0.1, green: 0.3, blue: 0.95), location: 1)]
        let linear = RenderTextGradient(.linearGradient(stops: stops, start: RenderPoint(x: 0, y: 0), end: RenderPoint(x: 1, y: 0)))
        var underlined = RenderText("Underlined gjpqy gradient", fontSize: 16)
        underlined.gradient = linear
        underlined.isUnderlined = true
        var ownUnderline = underlined
        ownUnderline.underlineStyle = .init(pattern: .solid, color: .init(red: 0.1, green: 0.7, blue: 0.2))
        var struck = RenderText("Struck through gradient", fontSize: 16)
        struck.gradient = linear
        struck.isStrikethrough = true
        var ownStrike = struck
        ownStrike.strikethroughStyle = .init(pattern: .dash, color: .init(red: 0.9, green: 0.5, blue: 0.0))
        var mixed = RenderText("Plain gradient underlined and struck", fontSize: 15)
        var bg = RenderTextRun(location: 6, length: 19)
        bg.background = .init(red: 1, green: 0.92, blue: 0.6)
        bg.gradient = linear
        bg.isUnderlined = true
        var struckPart = RenderTextRun(location: 26, length: 10)
        struckPart.gradient = linear
        struckPart.isStrikethrough = true
        mixed.runs = [bg, struckPart]
        let cases: [(String, RenderText, Double, Double)] = [
            ("underlined", underlined, 240, 32),
            ("own underline", ownUnderline, 240, 32),
            ("struck", struck, 240, 32),
            ("own strike", ownStrike, 240, 32),
            ("mixed", mixed, 180, 56),
        ]
        for (name, text, width, height) in cases {
            for (scale, mean) in [(1.0, 4.5), (2.0, 3.5)] {
                let apart = try decoratedPixels(text, width: width, height: height, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < mean && apart.far < 0.04, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func textWithInlineImagesMatchesCoreGraphics() throws {
        let native = try picture()
        let stops: [RenderGradientStop] = [.init(color: .init(red: 0.9, green: 0.1, blue: 0.2), location: 0),
                                           .init(color: .init(red: 0.1, green: 0.3, blue: 0.95), location: 1)]
        let linear = RenderTextGradient(.linearGradient(stops: stops, start: RenderPoint(x: 0, y: 0), end: RenderPoint(x: 1, y: 0)))
        var withSymbol = RenderText("Star \u{FFFC} here", fontSize: 16)
        var symRun = RenderTextRun(location: 5, length: 1)
        symRun.image = RenderTextRun.Image(source: .systemSymbol("star.fill", pointSize: 16, tint: nil))
        symRun.color = .init(red: 0.9, green: 0.5, blue: 0.1)
        withSymbol.runs = [symRun]

        var withBitmap = RenderText("Pic \u{FFFC} end", fontSize: 16)
        var bmpRun = RenderTextRun(location: 4, length: 1)
        bmpRun.image = RenderTextRun.Image(source: .bitmap(.init(native: native)), width: 20, height: 15)
        withBitmap.runs = [bmpRun]

        var withGradient = RenderText("Glow \u{FFFC} text", fontSize: 16)
        withGradient.gradient = linear
        withGradient.isUnderlined = true
        var gradSym = RenderTextRun(location: 5, length: 1)
        gradSym.image = RenderTextRun.Image(source: .systemSymbol("heart.fill", pointSize: 16, tint: nil))
        withGradient.runs = [gradSym]

        let cases: [(String, RenderText, Double, Double)] = [
            ("symbol", withSymbol, 160, 32),
            ("bitmap", withBitmap, 160, 32),
            ("gradient symbol", withGradient, 180, 32),
        ]
        for (name, text, width, height) in cases {
            for (scale, mean) in [(1.0, 4.5), (2.0, 3.5)] {
                let apart = try decoratedPixels(text, width: width, height: height, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < mean && apart.far < 0.04, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func dottedAndDashedLinesUnderLettersAreDrawnAsCoreTextDrawsThem() throws {
        var dotted = RenderText("Dotted under gjpqy", fontSize: 14)
        dotted.isUnderlined = true
        dotted.underlineStyle = .init(pattern: .dot)
        var dashed = RenderText("Dashed under, blue", fontSize: 14)
        dashed.isUnderlined = true
        dashed.underlineStyle = .init(pattern: .dash, color: .init(red: 0.1, green: 0.2, blue: 0.9))
        for (name, text) in [("dotted", dotted), ("dashed", dashed)] {
            let apart = try decoratedPixels(text, width: 180, height: 30, scale: 2)
            #expect(apart.drawnApart == 0 && apart.mean < 3 && apart.far < 0.03, "\(name): \(apart)")
        }
    }

    /// How far apart CoreGraphics and Skia draw `commands` over a backdrop of colors, and how many runs Skia drew apart.
    private func effectPixels(_ commands: [RenderCommand], width: Int = 120, height: Int = 80,
                              scale: Double = 2) throws -> (mean: Double, far: Double, drawnApart: Int) {
        let backdrop: [RenderCommand] = [
            .fill(.rect(.init(x: 0, y: 0, width: Double(width), height: Double(height))),
                  paint: .linearGradient(stops: [.init(color: .init(red: 0.95, green: 0.9, blue: 0.3), location: 0),
                                                 .init(color: .init(red: 0.2, green: 0.6, blue: 0.9), location: 1)],
                                         start: .init(x: 0, y: 0), end: .init(x: Double(width), y: 0))),
            .fill(.ellipse(in: .init(x: 10, y: 30, width: 40, height: 40)), paint: .color(.init(red: 0.9, green: 0.2, blue: 0.5, alpha: 0.8))),
        ]
        let list = RenderDisplayList(commands: backdrop + commands)
        let (native, skia) = try pixels(list, width: width, height: height, scale: scale)
        let apart = difference(native, skia)
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        _ = renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0), frame: CGRect(x: 0, y: 0, width: width, height: height),
                                   scale: scale)
        return (apart.mean, apart.far, renderer.drawnApart)
    }

    /// Shapes of several colors, some of them translucent, and a line of text.
    private var shapes: [RenderCommand] {
        [.fill(.roundedRect(.init(x: 20, y: 10, width: 50, height: 34), radius: 8), paint: .color(red)),
         .fill(.ellipse(in: .init(x: 55, y: 25, width: 40, height: 40)), paint: .color(.init(red: 0.1, green: 0.7, blue: 0.3, alpha: 0.7))),
         .text(.init("Effects", fontSize: 15), in: .init(x: 24, y: 50, width: 80, height: 20))]
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func scrollingBlitsAlreadyPaintedPixelsAndMatchesFullRedraw() throws {
        let viewport = RenderRect(x: 10, y: 10, width: 180, height: 140)
        func scrollList(offsetY: Double, withGradientBackdrop: Bool = false) -> RenderDisplayList {
            var cmds: [RenderCommand] = []
            if withGradientBackdrop {
                cmds.append(.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)),
                                  paint: .linearGradient(stops: stops, start: .init(x: 0, y: 0), end: .init(x: 0, y: 160))))
            } else {
                cmds.append(.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white)))
            }
            cmds.append(.save)
            cmds.append(.clip(.rect(viewport)))
            for row in 0..<20 {
                let y = viewport.y + Double(row) * 24 - offsetY
                let color = RenderColor(red: Double(row % 5) * 0.18 + 0.1, green: 0.35, blue: 0.8 - Double(row % 4) * 0.15)
                cmds.append(.fill(.roundedRect(.init(x: viewport.x + 6, y: y + 2, width: 156, height: 20), radius: 4),
                                  paint: .color(color)))
                cmds.append(.text(.init("Row \(row)", fontSize: 12, color: .white),
                                  in: .init(x: viewport.x + 12, y: y + 4, width: 120, height: 16)))
            }
            cmds.append(.restore)
            // Moving scrollbar thumb over the right edge of the viewport.
            let thumbY = viewport.y + 4 + offsetY * 0.25
            cmds.append(.fill(.roundedRect(.init(x: viewport.x + viewport.width - 8, y: thumbY, width: 6, height: 32), radius: 3),
                              paint: .color(.init(red: 0.3, green: 0.3, blue: 0.3, alpha: 0.6))))
            return RenderDisplayList(commands: cmds)
        }

        for scale in [1.0, 2.0] {
            let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
            let frame = CGRect(x: 0, y: 0, width: 200, height: 160)
            let origin = RenderPoint(x: 0, y: 0)
            _ = try #require(renderer.renderAndRead(scrollList(offsetY: 0), origin: origin, frame: frame, scale: scale))

            // Scroll down 20 pt, then scroll back up 12 pt.
            for (nextOffset, expectedDy) in [(20.0, -20.0), (8.0, 12.0)] {
                let next = scrollList(offsetY: nextOffset)
                let read = try #require(renderer.renderAndRead(next, origin: origin, frame: frame, scale: scale))
                var skia = read.pixels
                for idx in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(idx, idx + 2) }
                let (native, fresh) = try pixels(next, width: 200, height: 160, scale: scale)
                let vsNative = difference(native, skia)
                let vsFresh = difference(fresh, skia)
                #expect(renderer.scrolledLastFrame?.dy == expectedDy, "expected scroll blit dy=\(expectedDy) at \(scale)×")
                #expect(renderer.drawnAgain != nil && vsNative.mean < 2 && vsNative.far < 0.01 && vsFresh.mean < 0.5 && vsFresh.far == 0,
                        "scroll offset=\(nextOffset) at \(scale)×: vsNative=\(vsNative), vsFresh=\(vsFresh)")
            }

            // Origin shift with identical list.
            let staticList = scrollList(offsetY: 0)
            let originRenderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
            _ = try #require(originRenderer.renderAndRead(staticList, origin: .init(x: 0, y: 0), frame: frame, scale: scale))
            let moved = try #require(originRenderer.renderAndRead(staticList, origin: .init(x: 0, y: 16), frame: frame, scale: scale))
            var movedSkia = moved.pixels
            for idx in stride(from: 0, to: movedSkia.count, by: 4) { movedSkia.swapAt(idx, idx + 2) }
            let freshOriginRenderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
            let freshRead = try #require(freshOriginRenderer.renderAndRead(staticList, origin: .init(x: 0, y: 16), frame: frame, scale: scale))
            var freshOrigin = freshRead.pixels
            for idx in stride(from: 0, to: freshOrigin.count, by: 4) { freshOrigin.swapAt(idx, idx + 2) }
            let originDiff = difference(freshOrigin, movedSkia)
            #expect(originRenderer.scrolledLastFrame?.dy == -16 && originDiff.mean < 0.5 && originDiff.far == 0,
                    "origin shift at \(scale)×: \(originDiff)")
        }

        // Gradient backdrop behind a transparent scroll view must NOT blit the gradient.
        let gradRenderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let frame = CGRect(x: 0, y: 0, width: 200, height: 160)
        _ = try #require(gradRenderer.renderAndRead(scrollList(offsetY: 0, withGradientBackdrop: true),
                                                    origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        let nextGrad = scrollList(offsetY: 20, withGradientBackdrop: true)
        let readGrad = try #require(gradRenderer.renderAndRead(nextGrad, origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        var gradSkia = readGrad.pixels
        for idx in stride(from: 0, to: gradSkia.count, by: 4) { gradSkia.swapAt(idx, idx + 2) }
        let (gradNative, _) = try pixels(nextGrad, width: 200, height: 160, scale: 2)
        let gradDiff = difference(gradNative, gradSkia)
        #expect(gradRenderer.scrolledLastFrame == nil && gradDiff.mean < 2 && gradDiff.far < 0.01,
                "gradient backdrop scroll: \(gradDiff)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func scrollEdgeCasesMatchFullRedrawAndCoreGraphics() throws {
        let viewport = RenderRect(x: 10, y: 10, width: 180, height: 140)
        let frame = CGRect(x: 0, y: 0, width: 200, height: 160)
        let origin = RenderPoint(x: 0, y: 0)
        let gray = RenderColor(red: 0.85, green: 0.85, blue: 0.88)

        func verify(_ name: String, first: RenderDisplayList, second: RenderDisplayList, scale: Double = 2,
                    expectScroll: (dx: Double, dy: Double)?) throws {
            let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
            _ = try #require(renderer.renderAndRead(first, origin: origin, frame: frame, scale: scale))
            let read = try #require(renderer.renderAndRead(second, origin: origin, frame: frame, scale: scale))
            var skia = read.pixels
            for idx in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(idx, idx + 2) }
            let (native, fresh) = try pixels(second, width: 200, height: 160, scale: scale)
            let vsNative = difference(native, skia)
            let vsFresh = difference(fresh, skia)
            if let expected = expectScroll {
                #expect(renderer.scrolledLastFrame?.dx == expected.dx && renderer.scrolledLastFrame?.dy == expected.dy,
                        "\(name) at \(scale)×: expected scroll \(expected), got \(String(describing: renderer.scrolledLastFrame))")
            } else {
                #expect(renderer.scrolledLastFrame == nil, "\(name) at \(scale)× should not scroll-blit")
            }
            #expect(vsNative.mean < 2 && vsNative.far < 0.01 && vsFresh.mean < 0.5 && vsFresh.far == 0,
                    "\(name) at \(scale)×: vsNative=\(vsNative), vsFresh=\(vsFresh)")
        }

        // 1. Lazy rows with identical background paint color (robust anchor must still detect dy = -20).
        func lazyRepeated(range: Range<Int>, offsetY: Double) -> RenderDisplayList {
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white)),
                                         .save, .clip(.rect(viewport))]
            for row in range {
                let y = viewport.y + Double(row) * 24 - offsetY
                cmds.append(.fill(.roundedRect(.init(x: viewport.x + 6, y: y + 2, width: 168, height: 20), radius: 4),
                                  paint: .color(gray)))
                cmds.append(.text(.init("Item \(row)", fontSize: 12), in: .init(x: viewport.x + 12, y: y + 4, width: 120, height: 16)))
            }
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        try verify("lazy repeated paints", first: lazyRepeated(range: 0..<12, offsetY: 24),
                   second: lazyRepeated(range: 1..<13, offsetY: 44), expectScroll: (0, -20))

        // 2. Pinned header inside the scroll clip (does not move with rows -> must fall back safely).
        func pinnedInside(offsetY: Double) -> RenderDisplayList {
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white)),
                                         .save, .clip(.rect(viewport))]
            for row in 0..<12 {
                let y = viewport.y + 24 + Double(row) * 24 - offsetY
                cmds.append(.fill(.rect(.init(x: viewport.x + 6, y: y + 2, width: 168, height: 20)), paint: .color(gray)))
                cmds.append(.text(.init("Row \(row)", fontSize: 12), in: .init(x: viewport.x + 12, y: y + 4, width: 120, height: 16)))
            }
            // Pinned header stays fixed at top of viewport.
            cmds.append(.fill(.rect(.init(x: viewport.x, y: viewport.y, width: viewport.width, height: 22)), paint: .color(blue)))
            cmds.append(.text(.init("Pinned", fontSize: 12, color: .white), in: .init(x: viewport.x + 8, y: viewport.y + 4, width: 80, height: 16)))
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        try verify("pinned header inside", first: pinnedInside(offsetY: 0), second: pinnedInside(offsetY: 20), expectScroll: nil)

        // 3. Floating translucent overlay drawn over the middle of the scroll (suffix).
        func withOverlay(offsetY: Double) -> RenderDisplayList {
            var cmds = lazyRepeated(range: 0..<12, offsetY: offsetY).commands
            cmds.append(.fill(.roundedRect(.init(x: 60, y: 60, width: 80, height: 32), radius: 8),
                              paint: .color(.init(red: 0.9, green: 0.2, blue: 0.2, alpha: 0.6))))
            cmds.append(.text(.init("Overlay", fontSize: 12, color: .white), in: .init(x: 72, y: 68, width: 60, height: 16)))
            return RenderDisplayList(commands: cmds)
        }
        try verify("overlay over scroll", first: withOverlay(offsetY: 0), second: withOverlay(offsetY: 20), expectScroll: (0, -20))

        // 4. Horizontal scroll at 1× and 2×.
        func horizontalScroll(offsetX: Double) -> RenderDisplayList {
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white)),
                                         .save, .clip(.rect(viewport))]
            for col in 0..<12 {
                let x = viewport.x + Double(col) * 44 - offsetX
                cmds.append(.fill(.roundedRect(.init(x: x + 2, y: viewport.y + 10, width: 38, height: 110), radius: 6),
                                  paint: .color(.init(red: 0.2, green: 0.4 + Double(col % 4) * 0.12, blue: 0.8))))
                cmds.append(.text(.init("C\(col)", fontSize: 12, color: .white), in: .init(x: x + 8, y: viewport.y + 20, width: 30, height: 16)))
            }
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        for scale in [1.0, 2.0] {
            try verify("horizontal left", first: horizontalScroll(offsetX: 0), second: horizontalScroll(offsetX: 24),
                       scale: scale, expectScroll: (-24, 0))
            try verify("horizontal right", first: horizontalScroll(offsetX: 24), second: horizontalScroll(offsetX: 12),
                       scale: scale, expectScroll: (12, 0))
        }

        // 5. Nested scrolls (inner horizontal scroll inside outer vertical scroll).
        func nestedScroll(innerX: Double) -> RenderDisplayList {
            let innerBox = RenderRect(x: 20, y: 40, width: 160, height: 80)
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white)),
                                         .save, .clip(.rect(viewport)),
                                         .fill(.rect(.init(x: viewport.x, y: viewport.y, width: viewport.width, height: 24)), paint: .color(gray)),
                                         .save, .clip(.rect(innerBox))]
            for col in 0..<10 {
                let x = innerBox.x + Double(col) * 40 - innerX
                cmds.append(.fill(.roundedRect(.init(x: x + 2, y: innerBox.y + 6, width: 34, height: 68), radius: 4), paint: .color(blue)))
                cmds.append(.text(.init("N\(col)", fontSize: 11, color: .white), in: .init(x: x + 6, y: innerBox.y + 14, width: 26, height: 14)))
            }
            cmds.append(.restore)
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        try verify("nested scroll", first: nestedScroll(innerX: 0), second: nestedScroll(innerX: 16), expectScroll: (-16, 0))

        // 6. Translucent content over solid color backdrop.
        func translucentRows(offsetY: Double) -> RenderDisplayList {
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)),
                                               paint: .color(.init(red: 0.9, green: 0.95, blue: 1))),
                                         .save, .clip(.rect(viewport))]
            for row in 0..<12 {
                let y = viewport.y + Double(row) * 24 - offsetY
                cmds.append(.fill(.roundedRect(.init(x: viewport.x + 6, y: y + 2, width: 168, height: 20), radius: 4),
                                  paint: .color(.init(red: 0.1, green: 0.4, blue: 0.9, alpha: 0.45))))
                cmds.append(.text(.init("Fade \(row)", fontSize: 12), in: .init(x: viewport.x + 12, y: y + 4, width: 120, height: 16)))
            }
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        try verify("translucent over solid", first: translucentRows(offsetY: 0), second: translucentRows(offsetY: 20), expectScroll: (0, -20))

        // 7. Scroll inside a layer (beginLayer) and inside root opacity (< 1) must NOT scroll-blit.
        func inLayer(offsetY: Double) -> RenderDisplayList {
            RenderDisplayList(commands: [.beginLayer(opacity: 0.7)] + lazyRepeated(range: 0..<10, offsetY: offsetY).commands + [.endLayer])
        }
        try verify("scroll inside beginLayer", first: inLayer(offsetY: 0), second: inLayer(offsetY: 20), expectScroll: nil)

        func inRootOpacity(offsetY: Double) -> RenderDisplayList {
            RenderDisplayList(commands: [.opacity(0.6)] + lazyRepeated(range: 0..<10, offsetY: offsetY).commands)
        }
        try verify("scroll inside root opacity", first: inRootOpacity(offsetY: 0), second: inRootOpacity(offsetY: 20), expectScroll: nil)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn), arguments: [0.0, 40.0])
    func scrollInsideAMovedViewRepaintsWhatChangesAfterIt(shift: Double) throws {
        let viewport = RenderRect(x: 10, y: 0, width: 180, height: 160)
        func list(offsetY: Double, label: String) -> RenderDisplayList {
            var cmds: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 260)), paint: .color(.white))]
            cmds.append(.save)
            cmds.append(.transform(.init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: shift)))
            cmds.append(.save)
            cmds.append(.clip(.rect(viewport)))
            for row in 0..<16 {
                let y = viewport.y + Double(row) * 24 - offsetY
                cmds.append(.fill(.rect(.init(x: 16, y: y + 2, width: 150, height: 20)),
                                  paint: .color(.init(red: Double(row) * 0.05, green: 0.3, blue: 0.7))))
                cmds.append(.text(.init("Row \(row)", fontSize: 12, color: .white), in: .init(x: 22, y: y + 4, width: 120, height: 16)))
            }
            cmds.append(.restore)
            cmds.append(.text(.init(label, fontSize: 14, color: .black), in: .init(x: 20, y: 172, width: 100, height: 16)))
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let frame = CGRect(x: 0, y: 0, width: 200, height: 260)
        _ = try #require(renderer.renderAndRead(list(offsetY: 0, label: "First label"), origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        let next = list(offsetY: 20, label: "Other words")
        let read = try #require(renderer.renderAndRead(next, origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        let fresh = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let whole = try #require(fresh.renderAndRead(next, origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        let gap = difference(whole.pixels, read.pixels)
        #expect(renderer.scrolledLastFrame?.dy == -20 && gap.far == 0, "shift \(shift): \(gap)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func cachedEffectsAreReusedAcrossIntegerPixelShifts() throws {
        let area = RenderRect(x: 10, y: 5, width: 80, height: 50)
        let gray = RenderColorMatrix(r: [0.3, 0.59, 0.11, 0, 0], g: [0.3, 0.59, 0.11, 0, 0], b: [0.3, 0.59, 0.11, 0, 0], a: [0, 0, 0, 1, 0])
        let dark = RenderShadow(offset: .init(x: 3, y: 4), blur: 6, color: .init(red: 0.1, green: 0.1, blue: 0.3, alpha: 0.7))
        let mask = RenderDisplayList(commands: [
            .fill(.ellipse(in: .init(x: 10, y: 5, width: 60, height: 40)), paint: .color(.init(red: 0, green: 0, blue: 0, alpha: 0.7))),
            .text(.init("M", fontSize: 22), in: .init(x: 24, y: 18, width: 40, height: 24)),
        ])
        let effects: [(String, [RenderCommand])] = [
            ("blur", [.beginBlur(radius: 3, bounds: area)] + shapes + [.endBlur]),
            ("colorMatrix", [.beginColorMatrix(gray, bounds: area)] + shapes + [.endColorMatrix]),
            ("mask", [.beginMask(mask, bounds: area)] + shapes + [.endMask]),
            ("threshold", [.beginFilter(.alphaThreshold(min: 0.4, max: 1, color: blue), bounds: area)] + shapes + [.endFilter]),
            ("shadow", [.beginFilter(.shadow(dark, blend: .multiply, options: .above), bounds: area)] + shapes + [.endFilter]),
        ]
        for (name, effect) in effects {
            for scale in [1.0, 2.0] {
                let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
                let frame = CGRect(x: 0, y: 0, width: 160, height: 100)
                let origin = RenderPoint(x: 0, y: 0)
                let first = RenderDisplayList(commands: [.fill(.rect(.init(x: 0, y: 0, width: 160, height: 100)), paint: .color(.white))] + effect)
                _ = try #require(renderer.renderAndRead(first, origin: origin, frame: frame, scale: scale))
                let hitsBefore = renderer.cachedEffectHits
                // Shift by an integer number of device pixels (e.g. 20 pt = 20 or 40 px).
                let shifted = RenderDisplayList(commands: [
                    .fill(.rect(.init(x: 0, y: 0, width: 160, height: 100)), paint: .color(.white)),
                    .save, .transform(.init(a: 1, b: 0, c: 0, d: 1, tx: 20, ty: 15)),
                ] + effect + [.restore])
                let read = try #require(renderer.renderAndRead(shifted, origin: origin, frame: frame, scale: scale))
                var skia = read.pixels
                for index in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(index, index + 2) }
                let (native, fresh) = try pixels(shifted, width: 160, height: 100, scale: scale)
                let vsNative = difference(native, skia)
                let vsFresh = difference(fresh, skia)
                #expect(renderer.cachedEffectHits == hitsBefore + 1, "\(name) at \(scale)× did not hit cache")
                #expect(renderer.drawnApart == 0 && vsNative.mean < 2 && vsNative.far < 0.01 && vsFresh.mean < 0.5,
                        "\(name) at \(scale)×: vsNative=\(vsNative), vsFresh=\(vsFresh)")
            }
        }
        // A clipped effect must not reuse a cropped texture once unclipped.
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let frame = CGRect(x: 0, y: 0, width: 120, height: 80)
        let clipped = RenderDisplayList(commands: [
            .save, .clip(.rect(.init(x: 30, y: 20, width: 40, height: 25))),
            .beginBlur(radius: 3, bounds: area),
        ] + shapes + [.endBlur, .restore])
        _ = try #require(renderer.renderAndRead(clipped, origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        let unclipped = RenderDisplayList(commands: [.beginBlur(radius: 3, bounds: area)] + shapes + [.endBlur])
        let read = try #require(renderer.renderAndRead(unclipped, origin: .init(x: 0, y: 0), frame: frame, scale: 2))
        var skia = read.pixels
        for index in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(index, index + 2) }
        let (native, _) = try pixels(unclipped, width: 120, height: 80, scale: 2)
        let diff = difference(native, skia)
        #expect(renderer.cachedEffectHits == 0 && diff.mean < 2 && diff.far < 0.01, "unclipped after clipped: \(diff)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func metalShadersMatchCoreGraphicsOnGPU() throws {
        let library = RenderShader.Library.file(
            URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/shaders.metallib"))
        let green = RenderColor(red: 0, green: 1, blue: 0)
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        func shader(_ name: String, _ arguments: RenderShader.Argument...) -> RenderShader {
            RenderShader(library: library, name: name, arguments: arguments).over(area)
        }
        let half = RenderDisplayList(commands: [.fill(.rect(.init(x: 0, y: 0, width: 5, height: 10)), paint: .color(blue))])
        let cases: [(String, [RenderCommand], Bool)] = [
            ("color swapped", [.beginFilter(.color(shader("swapped")), bounds: area)] + shapes + [.endFilter], true),
            ("color fade", [.beginFilter(.color(shader("fade", .floats([0.5]))), bounds: area)] + shapes + [.endFilter], true),
            ("color fill empty", [.beginFilter(.color(shader("fill", .color(green))), bounds: area),
                                  .fill(.rect(.init(x: 20, y: 15, width: 40, height: 30)), paint: .color(red)), .endFilter], true),
            ("color ramp boundingRect", [.beginFilter(.color(shader("ramp", .boundingRect)), bounds: area)] + shapes + [.endFilter], true),
            ("color pick colorArray", [.beginFilter(.color(shader("pick", .colorArray([green, blue]))), bounds: area)] + shapes + [.endFilter], true),
            ("color photo image", [.beginFilter(.color(shader("photo", .image(half, width: 10, height: 10, scale: 2))), bounds: area)] + shapes + [.endFilter], true),
            ("distortion shifted", [.beginFilter(.distortion(shader("shifted", .floats([-8, 4])), reach: .init(x: 8, y: 4)), bounds: area)] + shapes + [.endFilter], true),
            ("distortion zero reach", [.beginFilter(.distortion(shader("shifted", .floats([-8, 0])), reach: .init(x: 0, y: 0)), bounds: area)] + shapes + [.endFilter], true),
            ("layer soften", [.beginFilter(.layer(shader("soften", .floats([4])), reach: .init(x: 4, y: 0)), bounds: area)] + shapes + [.endFilter], true),
            ("fill checks", [.fill(.ellipse(in: area), paint: .shader(shader("checks", .floats([6]), .color(green), .color(blue))))], true),
            ("stroke checks", [.stroke(.roundedRect(.init(x: 18, y: 13, width: 84, height: 54), radius: 10),
                                       paint: .shader(shader("checks", .floats([5]), .color(red), .color(blue))),
                                       style: .init(width: 6))], true),
            ("faded + multiply", [.opacity(0.7), .save, .blend(.multiply),
                                  .beginFilter(.color(shader("swapped")), bounds: area)] + shapes + [.endFilter, .restore], true),
            // Invalid shaders: color keeps original unchanged, distortion and layer draw nothing.
            ("invalid color fallback", [.beginFilter(.color(shader("missing")), bounds: area)] + shapes + [.endFilter], true),
            ("invalid distortion empty", [.beginFilter(.distortion(shader("missing"), reach: .init(x: 4, y: 4)), bounds: area)] + shapes + [.endFilter], false),
            ("invalid layer empty", [.beginFilter(.layer(shader("missing"), reach: .init(x: 4, y: 4)), bounds: area)] + shapes + [.endFilter], false),
        ]
        let empty = try pixels(RenderDisplayList(commands: []), width: 120, height: 80, scale: 1).native
        for (name, commands, expectsNonEmpty) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
            if expectsNonEmpty {
                let drawn = try pixels(RenderDisplayList(commands: commands), width: 120, height: 80, scale: 1).skia
                #expect(difference(drawn, empty).mean > 1, "\(name) drew nothing")
            }
        }
        // Display P3 color argument in a Metal shader.
        let p3List = RenderDisplayList(commands: [
            .fill(.rect(area), paint: .shader(shader("checks", .floats([8]), .color(p3Red), .color(blue)))),
        ])
        let (p3Native, p3Skia) = try pixelsInP3(p3List, width: 120, height: 80)
        let p3Diff = difference(p3Native, p3Skia)
        #expect(p3Diff.mean < 2 && p3Diff.far < 0.01, "P3 shader: \(p3Diff)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func alphaThresholdFiltersMatchCoreGraphics() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        // Blurred shapes give a smooth gradient of opacities to exercise the 2×2 edge smoothing.
        let soft: [RenderCommand] = [.beginBlur(radius: 4, bounds: area)] + shapes + [.endBlur]
        let cases: [(String, [RenderCommand])] = [
            ("min only", [.beginFilter(.alphaThreshold(min: 0.5, max: 1, color: blue), bounds: area)] + soft + [.endFilter]),
            ("band", [.beginFilter(.alphaThreshold(min: 0.25, max: 0.75, color: .init(red: 0.2, green: 0.8, blue: 0.3, alpha: 0.8)), bounds: area)] + soft + [.endFilter]),
            ("faded", [.opacity(0.6), .beginFilter(.alphaThreshold(min: 0.4, max: 1, color: red), bounds: area)] + shapes + [.endFilter]),
            ("blended", [.save, .blend(.multiply), .beginFilter(.alphaThreshold(min: 0.5, max: 1, color: .init(red: 0.8, green: 0.2, blue: 0.6)), bounds: area)] + soft + [.endFilter, .restore]),
        ]
        let plain = try pixels(RenderDisplayList(commands: []), width: 120, height: 80, scale: 1).native
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
            // Not two empty images.
            let drawn = try pixels(RenderDisplayList(commands: commands), width: 120, height: 80, scale: 1).skia
            #expect(difference(drawn, plain).mean > 1, "\(name) drew nothing")
        }
        // Display P3 color.
        let p3List = RenderDisplayList(commands: [
            .beginFilter(.alphaThreshold(min: 0.5, max: 1, color: p3Red), bounds: area),
            .fill(.ellipse(in: .init(x: 20, y: 15, width: 60, height: 40)), paint: .color(.white)),
            .endFilter,
        ])
        let (p3Native, p3Skia) = try pixelsInP3(p3List, width: 120, height: 80)
        let p3Diff = difference(p3Native, p3Skia)
        #expect(p3Diff.mean < 2 && p3Diff.far < 0.01, "P3 threshold: \(p3Diff)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func shadowFiltersMatchCoreGraphics() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        let dark = RenderShadow(offset: .init(x: 4, y: 5), blur: 6, color: .init(red: 0.1, green: 0.1, blue: 0.3, alpha: 0.7))
        let sharp = RenderShadow(offset: .init(x: -3, y: 4), blur: 0, color: .init(red: 0.8, green: 0.1, blue: 0.2, alpha: 0.6))
        let cases: [(String, [RenderCommand])] = [
            ("behind", [.beginFilter(.shadow(dark), bounds: area)] + shapes + [.endFilter]),
            ("above", [.beginFilter(.shadow(dark, options: .above), bounds: area)] + shapes + [.endFilter]),
            ("above multiply", [.beginFilter(.shadow(dark, blend: .multiply, options: .above), bounds: area)] + shapes + [.endFilter]),
            ("above plusDarker", [.beginFilter(.shadow(dark, blend: .plusDarker, options: .above), bounds: area)] + shapes + [.endFilter]),
            ("only", [.beginFilter(.shadow(dark, options: .only), bounds: area)] + shapes + [.endFilter]),
            ("inverted", [.beginFilter(.shadow(dark, options: .inverted), bounds: area)] + shapes + [.endFilter]),
            ("above inverted", [.beginFilter(.shadow(dark, blend: .multiply, options: [.above, .inverted]), bounds: area)] + shapes + [.endFilter]),
            ("only inverted", [.beginFilter(.shadow(dark, options: [.only, .inverted]), bounds: area)] + shapes + [.endFilter]),
            ("sharp inverted", [.beginFilter(.shadow(sharp, options: .inverted), bounds: area)] + shapes + [.endFilter]),
            ("faded", [.opacity(0.6), .beginFilter(.shadow(dark), bounds: area)] + shapes + [.endFilter]),
            ("turned", [.save, .transform(.init(a: 0.9, b: 0.2, c: -0.2, d: 0.9, tx: 12, ty: -4)),
                        .beginFilter(.shadow(dark), bounds: area)] + shapes + [.endFilter, .restore]),
        ]
        let plain = try pixels(RenderDisplayList(commands: []), width: 120, height: 80, scale: 1).native
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
            let drawn = try pixels(RenderDisplayList(commands: commands), width: 120, height: 80, scale: 1).skia
            #expect(difference(drawn, plain).mean > 1, "\(name) drew nothing")
        }
        // Display P3 shadow color.
        let p3Shadow = RenderShadow(offset: .init(x: 4, y: 4), blur: 6, color: p3Red)
        let p3List = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 120, height: 80)), paint: .color(.white)),
            .beginFilter(.shadow(p3Shadow), bounds: area),
            .fill(.roundedRect(.init(x: 24, y: 16, width: 60, height: 36), radius: 8), paint: .color(blue)),
            .endFilter,
        ])
        let (p3Native, p3Skia) = try pixelsInP3(p3List, width: 120, height: 80)
        let p3Diff = difference(p3Native, p3Skia)
        #expect(p3Diff.mean < 2 && p3Diff.far < 0.01, "P3 shadow: \(p3Diff)")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func blursAreDrawnAsCoreImageBlurs() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        let cases: [(String, [RenderCommand])] = [
            ("blur", [.beginBlur(radius: 3, bounds: area)] + shapes + [.endBlur]),
            ("wide blur", [.beginBlur(radius: 8, bounds: area)] + shapes + [.endBlur]),
            // What the clip hides is blurred into what it shows, as far as the blur goes.
            ("clipped", [.save, .clip(.rect(.init(x: 30, y: 20, width: 50, height: 30))), .beginBlur(radius: 4, bounds: area)]
                + shapes + [.endBlur, .restore]),
            ("faded", [.opacity(0.6), .beginBlur(radius: 2, bounds: area)] + shapes + [.endBlur]),
        ]
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func colorMatricesRecolorAsCoreImageDoes() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        let gray = RenderColorMatrix(r: [0.3, 0.59, 0.11, 0, 0], g: [0.3, 0.59, 0.11, 0, 0], b: [0.3, 0.59, 0.11, 0, 0], a: [0, 0, 0, 1, 0])
        let brighter = RenderColorMatrix(r: [1, 0, 0, 0, 0.2], g: [0, 1, 0, 0, 0.2], b: [0, 0, 1, 0, 0.2], a: [0, 0, 0, 1, 0])
        let faded = RenderColorMatrix(r: [0, 0, 1, 0, 0], g: [0, 1, 0, 0, 0], b: [1, 0, 0, 0, 0], a: [0, 0, 0, 0.5, 0])
        for (name, matrix) in [("gray", gray), ("brighter", brighter), ("swapped and faded", faded)] {
            let apart = try effectPixels([.beginColorMatrix(matrix, bounds: area)] + shapes + [.endColorMatrix])
            #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name): \(apart)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func blendModesMixAsCoreGraphicsMixes() throws {
        let modes: [RenderBlendMode] = [.multiply, .screen, .overlay, .darken, .lighten, .colorDodge, .colorBurn, .softLight,
                                        .hardLight, .difference, .exclusion, .hue, .saturation, .color, .luminosity, .sourceAtop,
                                        .destinationOver, .destinationOut, .plusLighter, .sourceIn, .sourceOut, .destinationIn,
                                        .destinationAtop, .xor, .copy, .clear, .plusDarker]
        for mode in modes {
            let each = try effectPixels([.save, .blend(mode)] + shapes + [.restore])
            #expect(each.drawnApart == 0 && each.mean < 2 && each.far < 0.01, "\(mode), each: \(each)")
            let whole = try effectPixels([.opacity(0.8), .beginBlend(mode)] + shapes + [.endLayer])
            #expect(whole.drawnApart == 0 && whole.mean < 2 && whole.far < 0.01, "\(mode), whole: \(whole)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func translucentColorsBurnAndDodgeAsCoreGraphicsMixesThem() throws {
        // What is behind, what is drawn over it and how opaque that is; CoreGraphics does not hold what it mixes at black
        // or white.
        let cases: [(RenderBlendMode, Double, Double, Double)] = [
            (.colorBurn, 0.6, 0.3, 0.5), (.colorBurn, 0.6, 0.35, 0.5), (.colorBurn, 0.8, 0, 0.25), (.colorBurn, 0.6, 0.4, 0.75),
            (.colorBurn, 1, 0, 0.5), (.colorDodge, 0.6, 0.5, 0.5), (.colorDodge, 0.3, 0.9, 0.5), (.colorDodge, 0, 1, 0.5),
            (.colorDodge, 0.5, 0.3, 0.75), (.plusDarker, 0.6, 0.5, 0.5), (.plusDarker, 0.9, 0.8, 0.3), (.plusDarker, 0.2, 0.1, 1),
        ]
        for (mode, behind, drawn, opacity) in cases {
            let list = RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 4, height: 4)), paint: .color(.init(red: behind, green: behind, blue: behind))),
                .save, .blend(mode),
                .fill(.rect(.init(x: 0, y: 0, width: 4, height: 4)), paint: .color(.init(red: drawn, green: drawn, blue: drawn, alpha: opacity))),
                .restore,
            ])
            let (native, skia) = try pixels(list, width: 4, height: 4, scale: 1)
            #expect(abs(Int(native[20]) - Int(skia[20])) <= 2, "\(mode) of \(drawn) at \(opacity) over \(behind): \(native[20]) and \(skia[20])")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func clipsToMasksLetThroughAsCoreGraphicsLets() throws {
        let area = RenderRect(x: 15, y: 8, width: 90, height: 60)
        let mask = RenderDisplayList(commands: [
            .fill(.ellipse(in: .init(x: 0, y: 0, width: 70, height: 50)), paint: .color(.init(red: 0, green: 0, blue: 0, alpha: 0.7))),
            .text(.init("Clip", fontSize: 26), in: .init(x: 30, y: 25, width: 60, height: 32)),
        ])
        let cases: [(String, [RenderCommand])] = [
            ("clipped", [.save, .clipToMask(mask, bounds: area)] + shapes + [.restore]),
            // The clip goes at the restore, and it is turned with what is drawn.
            ("restored", [.save, .clipToMask(mask, bounds: area)] + shapes + [.restore] + shapes),
            ("turned", [.save, .transform(.init(a: 0.9, b: 0.3, c: -0.3, d: 0.9, tx: 20, ty: -10)), .clipToMask(mask, bounds: area)]
                + shapes + [.restore]),
        ]
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func projectionsAreDrawnAsCoreImageBendsThem() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        // Turned about the vertical and the horizontal middle, with the far side smaller.
        let aboutY = RenderProjection(affine: RenderTransform(a: 0.8, b: 0, c: 0, d: 1, tx: 10, ty: 0), xPerspective: 0.002,
                                      yPerspective: 0)
        let aboutX = RenderProjection(affine: RenderTransform(a: 1, b: 0.05, c: 0, d: 0.85, tx: 0, ty: 5), xPerspective: 0,
                                      yPerspective: -0.003)
        let cases: [(String, [RenderCommand])] = [
            ("about y", [.beginProjection(aboutY, bounds: area)] + shapes + [.endProjection]),
            ("about x", [.beginProjection(aboutX, bounds: area)] + shapes + [.endProjection]),
            // What the clip would hide is projected too, and the clip cuts what is projected.
            ("clipped", [.save, .clip(.rect(.init(x: 25, y: 15, width: 60, height: 40))), .beginProjection(aboutY, bounds: area)]
                + shapes + [.endProjection, .restore]),
            ("faded", [.opacity(0.6), .beginProjection(aboutX, bounds: area)] + shapes + [.endProjection]),
        ]
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func masksLetThroughAsCoreGraphicsLets() throws {
        let area = RenderRect(x: 10, y: 5, width: 100, height: 70)
        let mask = RenderDisplayList(commands: [
            .fill(.ellipse(in: .init(x: 10, y: 5, width: 70, height: 55)), paint: .color(.init(red: 0, green: 0, blue: 0, alpha: 0.6))),
            .text(.init("Mask", fontSize: 24), in: .init(x: 30, y: 30, width: 70, height: 30)),
        ])
        for scale in [1.0, 2.0] {
            let apart = try effectPixels([.beginMask(mask, bounds: area)] + shapes + [.endMask], scale: scale)
            #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "mask at \(scale)×: \(apart)")
        }
        // One shape, drawn as a clip: opaque, translucent, and in a group that mixes.
        let rounded = RenderDisplayList(commands: [.fill(.roundedRect(.init(x: 5, y: 5, width: 80, height: 50), radius: 14),
                                                          paint: .color(.init(red: 0, green: 0, blue: 0)))])
        let faint = RenderDisplayList(commands: [.fill(.ellipse(in: .init(x: 5, y: 5, width: 80, height: 60)),
                                                        paint: .color(.init(red: 1, green: 1, blue: 1, alpha: 0.5)))])
        let cases: [(String, [RenderCommand])] = [
            ("rounded", [.beginMask(rounded, bounds: area)] + shapes + [.endMask]),
            ("faint", [.beginMask(faint, bounds: area)] + shapes + [.endMask]),
            ("faded and mixed", [.save, .opacity(0.7), .blend(.multiply), .beginMask(rounded, bounds: area)] + shapes + [.endMask, .restore]),
        ]
        for (name, commands) in cases {
            for scale in [1.0, 2.0] {
                let apart = try effectPixels(commands, scale: scale)
                #expect(apart.drawnApart == 0 && apart.mean < 2 && apart.far < 0.01, "\(name) at \(scale)×: \(apart)")
            }
        }
    }

    /// A window of cards with shadows and texts, and a counter that reads `count`.
    private func window(_ count: Int, moved: Double = 0, inside: Int = 0) -> RenderDisplayList {
        var commands: [RenderCommand] = [.fill(.rect(.init(x: 0, y: 0, width: 200, height: 160)), paint: .color(.white))]
        for index in 0..<4 {
            let x = 10 + Double(index) * 46 + (index == 3 ? moved : 0)
            commands += [
                .beginLayer(opacity: 1, shadow: RenderShadow(offset: .init(x: 0, y: 3), blur: 6,
                                                             color: .init(red: 0, green: 0, blue: 0, alpha: 0.4)),
                            bounds: .init(x: x, y: 80, width: 36, height: 50)),
                .fill(.roundedRect(.init(x: x, y: 80, width: 36, height: 50), radius: 6),
                      paint: .linearGradient(stops: stops, start: .init(x: x, y: 80), end: .init(x: x, y: 130))),
                .text(.init(index == 1 ? "\(inside)" : "", fontSize: 11), in: .init(x: x + 4, y: 104, width: 28, height: 14)),
                .endLayer,
                .text(.init("C\(index)", fontSize: 12), in: .init(x: x + 4, y: 134, width: 30, height: 16)),
            ]
        }
        commands.append(.text(.init("Cuadro \(count)", fontSize: 13), in: .init(x: 8, y: 8, width: 120, height: 18)))
        return RenderDisplayList(commands: commands)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func onlyWhatChangedIsDrawnAgainAndLooksAsIfAllWere() throws {
        let frame = CGRect(x: 0, y: 0, width: 200, height: 160), origin = RenderPoint(x: 0, y: 0)
        let kept = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        _ = kept.renderAndRead(window(1), origin: origin, frame: frame, scale: 2)
        #expect(kept.drawnAgain == nil)
        // The counter changes, then a card moves.
        for (list, name) in [(window(2), "counter"), (window(2, moved: 3), "card"), (window(2, moved: 3, inside: 7), "inside")] {
            let partly = try #require(kept.renderAndRead(list, origin: origin, frame: frame, scale: 2))
            let area = try #require(kept.drawnAgain, "\(name)").reduce(0) { $0 + $1.width * $1.height }
            #expect(area > 0 && area < 200 * 160 * 0.8, "\(name): \(area)")
            let whole = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() }?
                .renderAndRead(list, origin: origin, frame: frame, scale: 2))
            // A layer drawn in part smooths its edges a little apart where the part cuts it, on a few pixels.
            let differences = zip(partly.pixels, whole.pixels).map { abs(Int($0) - Int($1)) }
            let most = differences.max() ?? 0, some = differences.filter { $0 > 2 }.count
            #expect(most <= 12 && some < 40, "\(name): \(most), \(some), drawn again \(kept.drawnAgain ?? [])")
        }
        // Nothing changes.
        _ = kept.renderAndRead(window(2, moved: 3, inside: 7), origin: origin, frame: frame, scale: 2)
        #expect(kept.drawnAgain == [])
        // Asked to, or on another scale, all of it is drawn again.
        kept.drawAllAgain()
        _ = kept.renderAndRead(window(2, moved: 3), origin: origin, frame: frame, scale: 2)
        #expect(kept.drawnAgain == nil)
        _ = kept.renderAndRead(window(2, moved: 3), origin: origin, frame: frame, scale: 1)
        #expect(kept.drawnAgain == nil)
    }

    /// The RGBA pixels, premultiplied, that CoreGraphics and Skia draw for `list` in Display P3, at 2×.
    private func pixelsInP3(_ list: RenderDisplayList, width: Int, height: Int) throws -> (native: [UInt8], skia: [UInt8]) {
        let w = width * 2, h = height * 2
        var native = [UInt8](repeating: 0, count: w * h * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        try native.withUnsafeMutableBytes { raw in
            let bitmap = try #require(CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                                bytesPerRow: w * 4, space: space,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            bitmap.translateBy(x: 0, y: Double(h))
            bitmap.scaleBy(x: 2, y: -2)
            try NativeMacRenderer(effectColorSpace: space).render(list, in: bitmap)
        }
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        let read = try #require(renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0),
                                                       frame: CGRect(x: 0, y: 0, width: width, height: height), scale: 2,
                                                       wideColor: true))
        var skia = read.pixels
        for index in stride(from: 0, to: skia.count, by: 4) { skia.swapAt(index, index + 2) }
        return (native, skia)
    }

    /// How far apart two drawings are where either drew, and whether Skia drew all of it itself.
    private func imagePixels(_ image: RenderImage, in rect: RenderRect, width: Int = 90, height: Int = 70)
        throws -> (mean: Double, far: Double, drawnApart: Int) {
        let list = RenderDisplayList(commands: [.opacity(0.9), .image(image, in: rect)])
        let (native, skia) = try pixels(list, width: width, height: height, scale: 2)
        var total = 0, far = 0, count = 0
        for index in stride(from: 0, to: native.count, by: 4) where native[index + 3] != 0 || skia[index + 3] != 0 {
            for part in 0..<4 {
                let d = abs(Int(native[index + part]) - Int(skia[index + part]))
                total += d
                if d > 48 { far += 1 }
            }
            count += 4
        }
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
        _ = renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0), frame: CGRect(x: 0, y: 0, width: width, height: height), scale: 2)
        return (count == 0 ? 0 : Double(total) / Double(count), count == 0 ? 0 : Double(far) / Double(count), renderer.drawnApart)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func tintedSlicedAndSharpPicturesAreDrawnAsCoreGraphicsDrawsThem() throws {
        let native = try picture()
        let bitmap = RenderImage(source: .bitmap(.init(native: native)))
        var tinted = bitmap
        tinted.tint = .init(red: 0.2, green: 0.4, blue: 0.9, alpha: 0.8)
        var sliced = bitmap
        sliced.slices = .init(top: 8, left: 10, bottom: 8, right: 10, width: 40, height: 30, tiles: false)
        var tiled = sliced
        tiled.slices?.tiles = true
        // Edges that are not whole pixels are cut in nine parts drawn apart.
        var halves = bitmap
        halves.slices = .init(top: 8.5, left: 10.5, bottom: 8, right: 10, width: 40, height: 30, tiles: false)
        var tintedTiles = tiled
        tintedTiles.tint = red
        var sharp = bitmap
        sharp.isAntialiased = false
        // Where they are drawn, larger than the picture: a picture of single pixels, the hardest to smooth alike.
        let cases: [(String, RenderImage, RenderRect, Double)] = [
            ("tinted", tinted, .init(x: 10, y: 8, width: 40, height: 30), 5),
            // Cut in nine in one go, which smooths only between two pixels.
            ("sliced", sliced, .init(x: 4, y: 4, width: 82, height: 50), 8.5),
            ("sliced small", sliced, .init(x: 4, y: 4, width: 14, height: 11), 8),
            ("sliced at halves", halves, .init(x: 4, y: 4, width: 82, height: 50), 5.5),
            ("tiled", tiled, .init(x: 4, y: 4, width: 82, height: 50), 7.5),
            ("tinted tiles", tintedTiles, .init(x: 4, y: 4, width: 82, height: 50), 6),
            ("sharp", sharp, .init(x: 10.3, y: 8.6, width: 41.2, height: 30.5), 5.5),
        ]
        for (name, image, rect, limit) in cases {
            let apart = try imagePixels(image, in: rect)
            #expect(apart.drawnApart == 0 && apart.mean < limit && apart.far < 0.005, "\(name): \(apart)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func symbolsAndNamedImagesAreDrawnAsCoreGraphicsDrawsThem() throws {
        var star = RenderImage(source: .systemSymbol("star.fill", pointSize: 20, tint: blue))
        var inked = star
        inked.symbolInk = .init(x: 0.04, y: 0.05, width: 0.92, height: 0.9)
        let layered = RenderImage(source: .systemSymbol("square.stack.3d.up.fill", pointSize: 24, tint: red, mode: .hierarchical))
        let colored = RenderImage(source: .systemSymbol("person.crop.circle.badge.plus", pointSize: 24, tint: nil, mode: .multicolor))
        var named = RenderImage(source: .named("NSActionTemplate", bundlePath: nil))
        named.tint = .init(red: 0.1, green: 0.5, blue: 0.2)
        star.symbolWeight = 700
        let cases: [(String, RenderImage, RenderRect)] = [
            ("star", star, .init(x: 10, y: 10, width: 24, height: 23)),
            ("star, its very pixels", inked, .init(x: 10.3, y: 10.6, width: 24, height: 23)),
            ("hierarchical", layered, .init(x: 40, y: 10, width: 30, height: 30)),
            ("multicolor", colored, .init(x: 10, y: 36, width: 30, height: 28)),
            ("named", named, .init(x: 50, y: 44, width: 16, height: 16)),
        ]
        for (name, image, rect) in cases {
            let apart = try imagePixels(image, in: rect)
            #expect(apart.drawnApart == 0 && apart.mean < 0.5 && apart.far == 0, "\(name): \(apart)")
        }
        // Turned, they are drawn for the pixels they fall on, as CoreGraphics draws them.
        for (name, image) in [("star", inked), ("hierarchical", layered)] {
            for scale in [1.0, 2.0] {
                let list = RenderDisplayList(commands: [.save, .transform(.init(a: 0.87, b: 0.5, c: -0.5, d: 0.87, tx: 40, ty: 2)),
                                                        .image(image, in: .init(x: 10.3, y: 10.6, width: 30, height: 30)), .restore])
                let (native, skia) = try pixels(list, width: 80, height: 64, scale: scale)
                let apart = difference(native, skia)
                let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
                _ = renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0), frame: CGRect(x: 0, y: 0, width: 80, height: 64), scale: scale)
                #expect(renderer.drawnApart == 0 && apart.mean < 0.5 && apart.far == 0, "turned \(name) at \(scale)×: \(apart)")
            }
        }
    }

    /// The red of Display P3, in extended sRGB.
    private let p3Red = RenderColor(red: 1.0931, green: -0.2267, blue: -0.1501)

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func theColorsOfWiderGamutsAreKeptInDisplayP3() throws {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 20, height: 20)), paint: .color(p3Red)),
            .fill(.rect(.init(x: 20, y: 0, width: 20, height: 20)), paint: .color(red)),
        ])
        let (native, skia) = try pixelsInP3(list, width: 40, height: 20)
        // The middle of each square.
        func at(_ pixels: [UInt8], _ x: Int) -> [UInt8] { Array(pixels[(20 * 80 + x) * 4..<(20 * 80 + x) * 4 + 3]) }
        for (name, pixels) in [("CoreGraphics", native), ("Skia", skia)] {
            #expect(at(pixels, 20) == [255, 0, 0], "\(name): \(at(pixels, 20))")
            // The red of sRGB is not as deep in Display P3.
            #expect(zip(at(pixels, 60), [234, 51, 35]).allSatisfy { abs(Int($0) - $1) <= 1 }, "\(name): \(at(pixels, 60))")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func skiaDrawsInDisplayP3AsCoreGraphicsDoes() throws {
        let wide: [RenderGradientStop] = [.init(color: p3Red, location: 0), .init(color: .init(red: -0.3, green: 1.05, blue: 0.2), location: 1)]
        var text = RenderText("Rojo de P3", fontSize: 15)
        text.color = p3Red
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 160, height: 90)), paint: .color(.white)),
            .fill(.rect(.init(x: 6, y: 6, width: 70, height: 36)),
                  paint: .linearGradient(stops: wide, start: .init(x: 6, y: 0), end: .init(x: 76, y: 0))),
            .beginLayer(shadow: RenderShadow(offset: .init(x: 3, y: 4), blur: 6, color: .init(red: 0, green: 0.1, blue: 0.9, alpha: 0.6))),
            .fill(.roundedRect(.init(x: 90, y: 8, width: 56, height: 32), radius: 6), paint: .color(p3Red)),
            .endLayer,
            .text(text, in: .init(x: 6, y: 56, width: 150, height: 22)),
        ])
        let (native, skia) = try pixelsInP3(list, width: 160, height: 90)
        let apart = difference(native, skia)
        #expect(apart.mean < 2 && apart.far < 0.01, "\(apart)")
    }

    /// A picture of 40 by 30 pixels, with colors and clear parts.
    private func picture() throws -> CGImage {
        let bitmap = try #require(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 160,
                                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<30 {
            for x in 0..<40 where (x / 5 + y / 5) % 3 != 2 {
                bitmap.setFillColor(CGColor(srgbRed: Double(x) / 40, green: Double(y) / 30, blue: 0.6, alpha: (x + y) % 2 == 0 ? 1 : 0.6))
                bitmap.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return try #require(bitmap.makeImage())
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func picturesAreDrawnAsCoreGraphicsDrawsThem() throws {
        let native = try picture()
        let png = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, native, nil)
        #expect(CGImageDestinationFinalize(destination))
        let cases: [(String, RenderImage, RenderRect, Double)] = [
            // One pixel of the picture to one of the screen, at 2×.
            ("bitmap", .init(source: .bitmap(.init(native: native))), .init(x: 10, y: 8, width: 20, height: 15), 1),
            ("data", .init(source: .encoded(png as Data)), .init(x: 10, y: 8, width: 20, height: 15), 1),
            ("nearest", .init(source: .bitmap(.init(native: native)), interpolation: .nearest), .init(x: 4, y: 4, width: 80, height: 60), 1),
            // Larger and smaller, smoothed: larger, CoreGraphics smooths nearly as Catmull-Rom does.
            ("larger", .init(source: .bitmap(.init(native: native)), interpolation: .medium), .init(x: 4, y: 4, width: 80, height: 60), 3),
            ("larger high", .init(source: .bitmap(.init(native: native))), .init(x: 4, y: 4, width: 80, height: 60), 3),
            ("larger low", .init(source: .bitmap(.init(native: native)), interpolation: .low), .init(x: 4, y: 4, width: 80, height: 60), 3),
            ("smaller", .init(source: .bitmap(.init(native: native))), .init(x: 30, y: 30, width: 10, height: 7.5), 1),
            ("smaller medium", .init(source: .bitmap(.init(native: native)), interpolation: .medium), .init(x: 30, y: 30, width: 10, height: 7.5), 1),
        ]
        for (name, image, rect, limit) in cases {
            let list = RenderDisplayList(commands: [.opacity(0.8), .image(image, in: rect)])
            let (drawn, skia) = try pixels(list, width: 90, height: 70, scale: 2)
            let apart = difference(drawn, skia)
            #expect(apart.mean < limit, "\(name): \(apart)")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func nativeControlsMatchCoreGraphicsWithoutDrawingApart() throws {
        let cases: [(String, [RenderCommand])] = [
            ("pushButton light active", [.control(RenderControl(.pushButton, isProminent: true, isDark: false, isActive: true),
                                                  in: RenderRect(x: 16, y: 18, width: 84, height: 22))]),
            ("pushButton dark inactive", [.control(RenderControl(.pushButton, isOn: true, isDark: true, isActive: false),
                                                   in: RenderRect(x: 16, y: 18, width: 84, height: 22))]),
            ("checkbox on light", [.control(RenderControl(.checkbox, isOn: true, isDark: false, isActive: true),
                                            in: RenderRect(x: 20, y: 20, width: 16, height: 16))]),
            ("checkbox off dark", [.control(RenderControl(.checkbox, isOn: false, isDark: true, isActive: false),
                                            in: RenderRect(x: 20, y: 20, width: 16, height: 16))]),
            ("slider light", [.control(RenderControl(.slider, isDark: false, isActive: true, value: 0.65),
                                       in: RenderRect(x: 12, y: 20, width: 110, height: 20))]),
            ("slider dark", [.control(RenderControl(.slider, isDark: true, isActive: true, value: 0.25),
                                      in: RenderRect(x: 12, y: 20, width: 110, height: 20))]),
            ("switch on", [.control(RenderControl(.switch, isOn: true, isDark: false, isActive: true),
                                    in: RenderRect(x: 20, y: 18, width: 38, height: 22))]),
            ("segmented dark", [.control(RenderControl(.segmentedPicker, isDark: true, isActive: true, segments: 3, selectedSegment: 1),
                                         in: RenderRect(x: 12, y: 18, width: 120, height: 22))]),
            ("rotated button", [.save,
                                .transform(RenderTransform(a: cos(0.2), b: sin(0.2), c: -sin(0.2), d: cos(0.2), tx: 16, ty: 10)),
                                .control(RenderControl(.pushButton, isProminent: true), in: RenderRect(x: 10, y: 10, width: 80, height: 22)),
                                .restore]),
        ]
        for scale in [1.0, 2.0] {
            for (name, commands) in cases {
                let isDark = name.contains("dark")
                let bg = isDark ? RenderColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 1)
                                : RenderColor(red: 0.94, green: 0.94, blue: 0.95, alpha: 1)
                let list = RenderDisplayList(commands: [.fill(.rect(RenderRect(x: 0, y: 0, width: 150, height: 60)), paint: .color(bg))] + commands)
                let (drawn, skia) = try pixels(list, width: 150, height: 60, scale: scale)
                let diff = difference(drawn, skia)
                #expect(diff.mean < 2, "\(name) at \(scale)x: \(diff)")
                #expect(diff.far < 0.01, "\(name) at \(scale)x: \(diff)")
                // Verify drawnApart == 0 explicitly and not blank.
                let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer(shadowOffsetYSign: -1) })
                _ = try #require(renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0),
                                                        frame: CGRect(x: 0, y: 0, width: 150, height: 60),
                                                        scale: scale))
                #expect(renderer.drawnApart == 0, "\(name) at \(scale)x drew apart: \(renderer.apartBreakdown)")
                let (blank, _) = try pixels(RenderDisplayList(commands: [.fill(.rect(RenderRect(x: 0, y: 0, width: 150, height: 60)), paint: .color(bg))]),
                                            width: 150, height: 60, scale: scale)
                #expect(difference(blank, skia).mean > 0.5, "\(name) at \(scale)x looks blank")
            }
        }
        // Reuse invalidation: changing state, size, appearance, active, or scale on the same renderer must redraw different pixels.
        let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer(shadowOffsetYSign: -1) })
        func snap(_ control: RenderControl, rect: RenderRect = RenderRect(x: 16, y: 18, width: 84, height: 22), scale: Double = 2) throws -> [UInt8] {
            let list = RenderDisplayList(commands: [
                .fill(.rect(RenderRect(x: 0, y: 0, width: 150, height: 60)), paint: .color(RenderColor(red: 0.94, green: 0.94, blue: 0.95, alpha: 1))),
                .control(control, in: rect),
            ])
            let px = try #require(renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0),
                                                         frame: CGRect(x: 0, y: 0, width: 150, height: 60), scale: scale)).pixels
            #expect(renderer.drawnApart == 0)
            return px
        }
        let base = try snap(RenderControl(.pushButton, isOn: true, isProminent: true, isDark: false, isActive: true))
        let inactive = try snap(RenderControl(.pushButton, isOn: true, isProminent: true, isDark: false, isActive: false))
        let dark = try snap(RenderControl(.pushButton, isOn: true, isProminent: true, isDark: true, isActive: true))
        let wider = try snap(RenderControl(.pushButton, isOn: true, isProminent: true, isDark: false, isActive: true),
                             rect: RenderRect(x: 16, y: 18, width: 112, height: 22))
        let pressed = try snap(RenderControl(.pushButton, isOn: true, isPressed: true, isProminent: true, isDark: false, isActive: true))
        let scale1 = try snap(RenderControl(.pushButton, isOn: true, isProminent: true, isDark: false, isActive: true), scale: 1)
        #expect(difference(base, inactive).mean > 0.5, "active -> inactive did not update")
        #expect(difference(base, dark).mean > 0.5, "light -> dark did not update")
        #expect(difference(base, wider).mean > 0.5, "width change did not update")
        #expect(difference(base, pressed).mean > 0.5, "pressed state did not update")
        #expect(scale1.count == 150 * 60 * 4 && base.count == 300 * 120 * 4)
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func transformedDecoratedTextMatchesCoreGraphicsWithoutDrawingApart() throws {
        let angle1 = 8.0 * .pi / 180
        let angle2 = -15.0 * .pi / 180
        let rot1 = RenderTransform(a: cos(angle1), b: sin(angle1), c: -sin(angle1), d: cos(angle1), tx: 18, ty: 16)
        let rot2 = RenderTransform(a: cos(angle2), b: sin(angle2), c: -sin(angle2), d: cos(angle2), tx: 14, ty: 38)
        let skew = RenderTransform(a: 1.15, b: 0.12, c: -0.18, d: 1.05, tx: 14, ty: 18)
        let grad = RenderPaint.linearGradient(
            stops: [
                RenderGradientStop(color: RenderColor(red: 0.85, green: 0.15, blue: 0.15, alpha: 1), location: 0),
                RenderGradientStop(color: RenderColor(red: 0.12, green: 0.35, blue: 0.90, alpha: 1), location: 1),
            ],
            start: RenderPoint(x: 0, y: 0), end: RenderPoint(x: 130, y: 0)
        )
        func makeText(_ s: String, configure: (inout RenderText) -> Void) -> RenderText {
            var t = RenderText(s, fontSize: 15, color: RenderColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
            configure(&t)
            return t
        }
        let cases: [(String, RenderTransform, RenderText)] = [
            ("rotated underline", rot1, makeText("Rotated line") { $0.isUnderlined = true }),
            ("rotated strike and bg", rot2, makeText("Strike & BG") {
                $0.isStrikethrough = true
                var run = RenderTextRun(location: 0, length: 11)
                run.background = RenderColor(red: 1, green: 0.92, blue: 0.65, alpha: 1)
                $0.runs = [run]
            }),
            ("rotated gradient underline+strike", rot1, makeText("Gradient deco") {
                $0.isBold = true
                $0.gradient = RenderTextGradient(grad)
                $0.isUnderlined = true
                $0.isStrikethrough = true
            }),
            ("skewed colored underline", skew, makeText("Skewed line") {
                $0.color = RenderColor(red: 0.15, green: 0.2, blue: 0.3, alpha: 1)
                $0.isUnderlined = true
                $0.underlineStyle = .init(pattern: .solid, color: RenderColor(red: 0.85, green: 0.2, blue: 0.2, alpha: 1))
            }),
        ]
        let bg = RenderColor(red: 1, green: 1, blue: 1, alpha: 1)
        let width = 260, height = 100
        for scale in [1.0, 2.0] {
            let (blank, _) = try pixels(RenderDisplayList(commands: [.fill(.rect(RenderRect(x: 0, y: 0, width: Double(width), height: Double(height))), paint: .color(bg))]),
                                        width: width, height: height, scale: scale)
            for (name, transform, text) in cases {
                let list = RenderDisplayList(commands: [
                    .fill(.rect(RenderRect(x: 0, y: 0, width: Double(width), height: Double(height))), paint: .color(bg)),
                    .save,
                    .transform(transform),
                    .text(text, in: RenderRect(x: 0, y: 0, width: 150, height: 30)),
                    .restore,
                ])
                let (drawn, skia) = try pixels(list, width: width, height: height, scale: scale)
                let diff = difference(drawn, skia)
                #expect(diff.mean < 2, "\(name) at \(scale)x: \(diff)")
                #expect(diff.far < 0.01, "\(name) at \(scale)x: \(diff)")
                #expect(difference(blank, skia).mean > 0.5, "\(name) at \(scale)x looks blank")
                let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer(shadowOffsetYSign: -1) })
                _ = try #require(renderer.renderAndRead(list, origin: RenderPoint(x: 0, y: 0),
                                                        frame: CGRect(x: 0, y: 0, width: Double(width), height: Double(height)), scale: scale))
                #expect(renderer.drawnApart == 0, "\(name) at \(scale)x drew apart: \(renderer.apartBreakdown)")
            }
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func shadowLayersAreCachedAndMatchCoreGraphics() throws {
        let shadow = RenderShadow(offset: RenderPoint(x: 0, y: 4), blur: 8, color: RenderColor(red: 0, green: 0, blue: 0, alpha: 0.35))
        let cardRect = RenderRect(x: 0, y: 0, width: 60, height: 40)
        let cardPath = RenderPath.roundedRect(cardRect, radius: 8)
        let grad = RenderPaint.linearGradient(
            stops: [
                RenderGradientStop(color: RenderColor(red: 0.2, green: 0.5, blue: 0.95, alpha: 1), location: 0),
                RenderGradientStop(color: RenderColor(red: 0.55, green: 0.3, blue: 0.85, alpha: 0.85), location: 1),
            ],
            start: RenderPoint(x: 0, y: 0), end: RenderPoint(x: 0, y: 40)
        )
        func makeList(shift: Double, opacity: Double = 1, explicitBounds: Bool = true, colorOverride: RenderPaint? = nil) -> RenderDisplayList {
            let paint = colorOverride ?? grad
            let bounds: RenderRect? = explicitBounds ? cardRect : nil
            return RenderDisplayList(commands: [
                .fill(.rect(RenderRect(x: 0, y: 0, width: 220, height: 100)), paint: .color(RenderColor(red: 1, green: 1, blue: 1, alpha: 1))),
                // Two identical cards separated by an integer translation: second card hits cache in the same frame.
                .save,
                .transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 20 + shift, ty: 24)),
                .beginLayer(opacity: opacity, shadow: shadow, bounds: bounds),
                .fill(cardPath, paint: paint),
                .endLayer,
                .restore,
                .save,
                .transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 110 + shift, ty: 24)),
                .beginLayer(opacity: opacity, shadow: shadow, bounds: bounds),
                .fill(cardPath, paint: paint),
                .endLayer,
                .restore,
            ])
        }
        func bgraToRgba(_ bytes: [UInt8]) -> [UInt8] {
            var copy = bytes
            for index in stride(from: 0, to: copy.count, by: 4) { copy.swapAt(index, index + 2) }
            return copy
        }
        for scale in [1.0, 2.0] {
            let renderer = try #require(SkiaLayerRenderer.makeAnyway { NativeMacRenderer() })
            let frame = CGRect(x: 0, y: 0, width: 220, height: 100)
            let list1 = makeList(shift: 0, opacity: 1, explicitBounds: true)
            let skia1 = bgraToRgba(try #require(renderer.renderAndRead(list1, origin: RenderPoint(x: 0, y: 0), frame: frame, scale: scale)).pixels)
            #expect(renderer.drawnApart == 0)
            #expect(renderer.cachedEffectHits >= 1, "expected same-frame shadow cache hit at \(scale)x")
            let (cg1, _) = try pixels(list1, width: 220, height: 100, scale: scale)
            let diff1 = difference(cg1, skia1)
            #expect(diff1.mean < 2 && diff1.far < 0.01, "explicit bounds at \(scale)x: \(diff1)")

            // Next frame shifted by integer pixels: both cards hit cache.
            let hitsBefore = renderer.cachedEffectHits
            let list2 = makeList(shift: 12, opacity: 1, explicitBounds: true)
            let skia2 = bgraToRgba(try #require(renderer.renderAndRead(list2, origin: RenderPoint(x: 0, y: 0), frame: frame, scale: scale)).pixels)
            #expect(renderer.cachedEffectHits >= hitsBefore + 2, "expected cross-frame shadow cache hits at \(scale)x")
            let (cg2, _) = try pixels(list2, width: 220, height: 100, scale: scale)
            let diff2 = difference(cg2, skia2)
            #expect(diff2.mean < 2 && diff2.far < 0.01, "shifted frame at \(scale)x: \(diff2)")

            // Nil-bounds layer also matches CoreGraphics, caches, and updates when content changes.
            let list3 = makeList(shift: 0, opacity: 1, explicitBounds: false,
                                 colorOverride: .color(RenderColor(red: 0.9, green: 0.25, blue: 0.2, alpha: 1)))
            let skia3 = bgraToRgba(try #require(renderer.renderAndRead(list3, origin: RenderPoint(x: 0, y: 0), frame: frame, scale: scale)).pixels)
            let (cg3, _) = try pixels(list3, width: 220, height: 100, scale: scale)
            let diff3 = difference(cg3, skia3)
            #expect(diff3.mean < 2 && diff3.far < 0.01, "nil bounds at \(scale)x: \(diff3)")
            #expect(difference(skia1, skia3).mean > 2, "changed shadow layer content must redraw")
        }
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func systemAccentKeyCachesPerAppearanceAndInvalidatesOnSystemColorsChange() throws {
        let cache = NativeMacRenderer.systemAccentCache
        let lock = NSLock()
        var callCount = 0
        var accentValue: UInt32 = 0x112233FF
        cache.provider = { isDark in
            lock.lock()
            callCount += 1
            let base = accentValue
            lock.unlock()
            return isDark ? (base ^ 0x00FF0000) : base
        }
        cache.invalidate()
        defer {
            cache.provider = nil
            cache.invalidate()
        }

        let renderer = NativeMacRenderer()
        let rect = RenderRect(x: 0, y: 0, width: 96, height: 28)
        let lightButton = RenderControl(.pushButton, isProminent: true, isDark: false, isActive: true)
        let darkButton = RenderControl(.pushButton, isProminent: true, isDark: true, isActive: true)

        // First light lookup computes once; repeated light lookups reuse cached accent key.
        let pic1 = try #require(renderer.controlPicture(of: lightButton, in: rect, matrix: .identity))
        let pic2 = try #require(renderer.controlPicture(of: lightButton, in: rect, matrix: .identity))
        #expect(callCount == 1)
        #expect(pic1.image === pic2.image)

        // Dark appearance caches independently without invalidating light.
        let darkPic = try #require(renderer.controlPicture(of: darkButton, in: rect, matrix: .identity))
        _ = try #require(renderer.controlPicture(of: lightButton, in: rect, matrix: .identity))
        #expect(callCount == 2)
        #expect(darkPic.image !== pic1.image)

        // Changing the system accent color notification must invalidate both cached accent keys and re-rasterize.
        lock.lock()
        accentValue = 0xAABBCCFF
        lock.unlock()
        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        let pic3 = try #require(renderer.controlPicture(of: lightButton, in: rect, matrix: .identity))
        #expect(callCount == 3)
        #expect(pic3.image !== pic1.image, "accent change must miss the old cached control bitmap")
    }

    @Test(.enabled(if: SkiaLayerRenderer.isBuiltIn))
    func truncatedUnderlinedTextMatchesCoreGraphicsWithoutDrawingApart() throws {
        let longWords = "Underlined text that is much longer than the box and must truncate cleanly with an ellipsis"
        let stops: [RenderGradientStop] = [
            .init(color: .init(red: 0.9, green: 0.1, blue: 0.3), location: 0),
            .init(color: .init(red: 0.1, green: 0.3, blue: 0.9), location: 1),
        ]

        var tail = RenderText(longWords, fontSize: 14)
        tail.isUnderlined = true
        tail.lineLimit = 1
        tail.truncation = .tail

        var middle = RenderText(longWords, fontSize: 14)
        middle.isUnderlined = true
        middle.underlineStyle = .init(pattern: .dash, color: .init(red: 0.85, green: 0.15, blue: 0.1))
        middle.lineLimit = 1
        middle.truncation = .middle

        var head = RenderText(longWords, fontSize: 14)
        head.isUnderlined = true
        head.lineLimit = 1
        head.truncation = .head

        var gradient = RenderText(longWords, fontSize: 15)
        gradient.isUnderlined = true
        gradient.gradient = .init(.linearGradient(stops: stops, start: .init(x: 0, y: 0), end: .init(x: 1, y: 0)))
        gradient.lineLimit = 1
        gradient.truncation = .tail

        var multiline = RenderText(longWords, fontSize: 13)
        multiline.isUnderlined = true
        multiline.lineLimit = 2
        multiline.truncation = .tail

        let cases: [(String, RenderText, Double, Double)] = [
            ("tail", tail, 150, 28),
            ("middle colored dash", middle, 160, 28),
            ("head", head, 150, 28),
            ("gradient tail", gradient, 160, 30),
            ("multiline tail", multiline, 150, 48),
        ]
        for (name, text, width, height) in cases {
            var plain = text
            plain.isUnderlined = false
            for (scale, maxMean, maxFar) in [(1.0, 4.5, 0.045), (2.0, 3.5, 0.03)] {
                let apart = try decoratedPixels(text, width: width, height: height, scale: scale)
                let plainApart = try decoratedPixels(plain, width: width, height: height, scale: scale)
                #expect(apart.drawnApart == 0, "\(name) at \(scale)x went apart: \(apart.drawnApart)")
                // Underline itself adds negligible error beyond glyph-edge smoothing of the same truncated text.
                #expect(apart.mean < maxMean && apart.far < maxFar, "\(name) at \(scale)x: \(apart) (plain: \(plainApart))")
                let underlineAllowance = scale == 1.0 ? 1.2 : 0.5
                #expect(apart.mean <= plainApart.mean + underlineAllowance, "\(name) at \(scale)x underline added delta: \(apart) vs plain \(plainApart)")
                // Confirm non-empty rendering (diff against blank white image > 2).
                let blank = RenderDisplayList(commands: [
                    .fill(.rect(.init(x: 0, y: 0, width: width, height: height)), paint: .color(.white))
                ])
                let (_, blankSkia) = try pixels(blank, width: Int(width), height: Int(height), scale: scale)
                let list = RenderDisplayList(commands: [
                    .fill(.rect(.init(x: 0, y: 0, width: width, height: height)), paint: .color(.white)),
                    .text(text, in: .init(x: 4, y: 4, width: width - 8, height: height - 8)),
                ])
                let (_, actualSkia) = try pixels(list, width: Int(width), height: Int(height), scale: scale)
                #expect(difference(blankSkia, actualSkia).mean > 2.0, "\(name) at \(scale)x drew nothing")
            }
        }
    }
}
#endif
