#if os(Windows)
import AtomicGraphics
import Foundation
import Testing
@testable import AtomicRender

/// Verifies `SkiaWindowsRenderer` (`SkiaRendererCore` + `SkiaWindowsHost` on Direct3D 12) pixel-for-pixel
/// against `WindowsRenderer` (Direct2D) across shapes, paths, gradients, blend modes, clips, masks,
/// blur, color matrix, alpha threshold, shadows, projection, WIC images, incremental/scroll updates,
/// and `drawApart` fallback.
@Suite(.serialized) @MainActor
struct SkiaWindowsRendererTests {
    private let red = RenderColor(red: 1, green: 0, blue: 0)
    private let green = RenderColor(red: 0, green: 0.8, blue: 0.2)
    private let blue = RenderColor(red: 0, green: 0.2, blue: 1)

    /// Compares premultiplied BGRA8 buffers from `WindowsRenderer` (Direct2D) and `SkiaWindowsRenderer` (D3D12).
    private func compare(
        _ list: RenderDisplayList,
        width: Int,
        height: Int,
        scale: Double,
        expectZeroApart: Bool = true
    ) throws -> (mean: Double, far: Double, nonEmpty: Int, renderer: SkiaWindowsRenderer) {
        let pxW = Int((Double(width) * scale).rounded())
        let pxH = Int((Double(height) * scale).rounded())
        let d2d = try WindowsRenderer().pixels(of: list, width: pxW, height: pxH, scale: scale)
        let skiaRenderer = try #require(SkiaWindowsRenderer())
        let skia = try skiaRenderer.pixels(of: list, width: pxW, height: pxH, scale: scale)
        #expect(d2d.count == skia.count && d2d.count == pxW * pxH * 4)
        var total = 0
        var far = 0
        var nonEmpty = 0
        for i in stride(from: 0, to: d2d.count, by: 4) {
            if d2d[i + 3] > 0 || skia[i + 3] > 0 { nonEmpty += 1 }
            for c in 0..<4 {
                let d = abs(Int(d2d[i + c]) - Int(skia[i + c]))
                total += d
                if d > 48 { far += 1 }
            }
        }
        let mean = Double(total) / Double(d2d.count)
        let farFrac = Double(far) / Double(d2d.count)
        if expectZeroApart {
            #expect(skiaRenderer.drawnApart == 0, "expected drawnApart == 0, got \(skiaRenderer.apartBreakdown)")
        }
        #expect(nonEmpty > 0, "comparison was on empty images")
        return (mean, farFrac, nonEmpty, skiaRenderer)
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func shapesAndPathsMatchDirect2D() throws {
        var star = RenderPath()
        star.elements = [
            .move(.init(x: 20, y: 8)),
            .line(.init(x: 34, y: 48)),
            .line(.init(x: 4, y: 22)),
            .line(.init(x: 36, y: 22)),
            .line(.init(x: 6, y: 48)),
            .close,
        ]
        var curved = RenderPath()
        curved.elements = [
            .move(.init(x: 48, y: 42)),
            .quad(control: .init(x: 66, y: 8), end: .init(x: 84, y: 42)),
            .cubic(control1: .init(x: 92, y: 58), control2: .init(x: 56, y: 62), end: .init(x: 48, y: 42)),
            .close,
        ]
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 140, height: 80)), paint: .color(.white)),
            .fill(.rect(.init(x: 4, y: 4, width: 32, height: 18)), paint: .color(red)),
            .fill(.ellipse(in: .init(x: 96, y: 6, width: 34, height: 28)), paint: .color(blue)),
            .fill(.roundedRect(.init(x: 44, y: 6, width: 42, height: 22), radius: 6), paint: .color(green)),
            .save,
            .transform(.init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 24)),
            .fill(star, paint: .color(.init(red: 0.9, green: 0.4, blue: 0.1)), rule: .evenOdd),
            .restore,
            .fill(curved, paint: .color(.init(red: 0.5, green: 0.1, blue: 0.7, alpha: 0.75)), rule: .nonZero),
            .stroke(.line(from: .init(x: 96, y: 46), to: .init(x: 132, y: 70)),
                    paint: .color(.init(red: 0.1, green: 0.5, blue: 0.3)),
                    style: .init(width: 4, lineCap: .round)),
            .stroke(.rect(.init(x: 96, y: 44, width: 36, height: 26)),
                    paint: .color(.black),
                    style: .init(width: 2, lineCap: .butt, lineJoin: .bevel, dash: [6, 4], dashPhase: 1)),
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 140, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func gradientsMatchDirect2D() throws {
        let stops: [RenderGradientStop] = [
            .init(color: .init(red: 1, green: 0, blue: 0), location: 0),
            .init(color: .init(red: 0, green: 1, blue: 0, alpha: 0.6), location: 0.45),
            .init(color: .init(red: 0, green: 0, blue: 1), location: 1),
        ]
        let opaqueStops: [RenderGradientStop] = [
            .init(color: .init(red: 1, green: 0, blue: 0), location: 0),
            .init(color: .init(red: 0, green: 1, blue: 0), location: 0.5),
            .init(color: .init(red: 0, green: 0, blue: 1), location: 1),
        ]
        let box = RenderPath.rect(.init(x: 4, y: 4, width: 92, height: 56))
        let cases: [(String, RenderPaint)] = [
            ("linear", .linearGradient(stops: stops, start: .init(x: 10, y: 8), end: .init(x: 90, y: 56))),
            ("radial", .radialGradient(stops: stops, center: .init(x: 50, y: 32), startRadius: 2, endRadius: 30)),
            ("elliptic", .radialGradient(stops: stops, center: .init(x: 50, y: 32), startRadius: 0, endRadius: 36, heightScale: 0.5)),
            ("conic", .conicGradient(stops: opaqueStops, center: .init(x: 50, y: 32), angle: 0.5)),
        ]
        for (name, paint) in cases {
            let list = RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 64)), paint: .color(.white)),
                .fill(box, paint: paint),
            ])
            for scale in [1.0, 2.0] {
                let r = try compare(list, width: 100, height: 64, scale: scale)
                #expect(r.mean < 2.0 && r.far < 0.01, "\(name) scale \(scale): mean=\(r.mean), far=\(r.far)")
            }
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func blendModesMatchDirect2D() throws {
        let modes: [RenderBlendMode] = [
            .normal, .multiply, .screen, .overlay, .darken, .lighten,
            .colorBurn, .plusDarker,
            .difference, .exclusion, .plusLighter, .sourceAtop, .destinationOver, .xor,
        ]
        for mode in modes {
            let list = RenderDisplayList(commands: [
                .fill(.rect(.init(x: 8, y: 8, width: 48, height: 48)), paint: .color(.init(red: 0.85, green: 0.35, blue: 0.2, alpha: 0.9))),
                .beginBlend(mode),
                .fill(.rect(.init(x: 24, y: 20, width: 48, height: 48)), paint: .color(.init(red: 0.2, green: 0.65, blue: 0.9, alpha: 0.8))),
                .endLayer,
            ])
            for scale in [1.0, 2.0] {
                let r = try compare(list, width: 80, height: 80, scale: scale)
                #expect(r.mean < 2.0 && r.far < 0.01, "mode \(mode) scale \(scale): mean=\(r.mean), far=\(r.far)")
            }
        }
        // CoreGraphics and Direct2D agree on opaque colorDodge; on translucent colorDodge Skia matches CoreGraphics's SkSL formula.
        let opaqueDodge = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 8, y: 8, width: 48, height: 48)), paint: .color(.init(red: 0.5, green: 0.35, blue: 0.2, alpha: 1))),
            .beginBlend(.colorDodge),
            .fill(.rect(.init(x: 24, y: 20, width: 48, height: 48)), paint: .color(.init(red: 0.2, green: 0.5, blue: 0.6, alpha: 1))),
            .endLayer,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(opaqueDodge, width: 80, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "opaque colorDodge scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func clipsMatchDirect2D() throws {
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
            .save,
            .clip(.rect(.init(x: 10, y: 10, width: 80, height: 60))),
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.init(red: 0.9, green: 0.85, blue: 0.7))),
            .save,
            .clip(.roundedRect(.init(x: 20, y: 16, width: 60, height: 48), radius: 14)),
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(blue)),
            .restore,
            .save,
            .clipAliased(.rect(.init(x: 30, y: 26, width: 40, height: 28))),
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(red)),
            .restore,
            .restore,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 100, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func masksMatchDirect2D() throws {
        let bounds = RenderRect(x: 12, y: 12, width: 76, height: 56)
        let singleShapeMask = RenderDisplayList(commands: [
            .fill(.ellipse(in: .init(x: 0, y: 0, width: 76, height: 56)), paint: .color(.black)),
        ])
        let gradientMask = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 76, height: 56)),
                  paint: .linearGradient(stops: [
                    .init(color: .init(red: 0, green: 0, blue: 0, alpha: 1), location: 0),
                    .init(color: .init(red: 0, green: 0, blue: 0, alpha: 0), location: 1),
                  ], start: .init(x: 0, y: 0), end: .init(x: 76, y: 0))),
        ])
        let lists: [(String, RenderDisplayList)] = [
            ("singleShapeBeginMask", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginMask(singleShapeMask, bounds: bounds),
                .fill(.rect(bounds), paint: .color(red)),
                .endMask,
            ])),
            ("gradientBeginMask", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginMask(gradientMask, bounds: bounds),
                .fill(.rect(bounds), paint: .color(blue)),
                .endMask,
            ])),
            ("clipToMask", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .save,
                .clipToMask(singleShapeMask, bounds: bounds),
                .fill(.rect(bounds), paint: .color(green)),
                .restore,
            ])),
        ]
        for (name, list) in lists {
            for scale in [1.0, 2.0] {
                let r = try compare(list, width: 100, height: 80, scale: scale)
                #expect(r.mean < 2.0 && r.far < 0.01, "\(name) scale \(scale): mean=\(r.mean), far=\(r.far)")
            }
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func blurMatchesDirect2DAndCachesEffect() throws {
        let bounds = RenderRect(x: 24, y: 20, width: 52, height: 40)
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
            .beginBlur(radius: 4, bounds: bounds),
            .fill(.roundedRect(bounds, radius: 8), paint: .color(blue)),
            .endBlur,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 100, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
        // Moving the blurred group by integer pixels should reuse the cached offscreen texture.
        let renderer = try #require(SkiaWindowsRenderer())
        let shifted = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 120, height: 100)), paint: .color(.white)),
            .save,
            .transform(.init(a: 1, b: 0, c: 0, d: 1, tx: 10, ty: 8)),
            .beginBlur(radius: 4, bounds: bounds),
            .fill(.roundedRect(bounds, radius: 8), paint: .color(blue)),
            .endBlur,
            .restore,
        ])
        _ = try renderer.pixels(of: list, width: 120, height: 100, scale: 1)
        _ = try renderer.pixels(of: shifted, width: 120, height: 100, scale: 1)
        #expect(renderer.cachedEffectHits >= 1)
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func colorMatrixMatchesDirect2D() throws {
        let bounds = RenderRect(x: 10, y: 10, width: 80, height: 60)
        let swap = RenderColorMatrix(
            r: [0, 1, 0, 0, 0.1],
            g: [0, 0, 1, 0, 0],
            b: [1, 0, 0, 0, 0],
            a: [0, 0, 0, 0.85, 0]
        )
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
            .beginColorMatrix(swap, bounds: bounds),
            .fill(.rect(.init(x: 12, y: 12, width: 36, height: 56)), paint: .color(red)),
            .fill(.rect(.init(x: 52, y: 12, width: 36, height: 56)), paint: .color(green)),
            .endColorMatrix,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 100, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func alphaThresholdMatchesDirect2D() throws {
        let bounds = RenderRect(x: 16, y: 16, width: 68, height: 48)
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
            .beginFilter(.alphaThreshold(min: 0.4, max: 1.0, color: .init(red: 0.1, green: 0.5, blue: 0.9, alpha: 1)), bounds: bounds),
            .fill(.rect(.init(x: 20, y: 20, width: 24, height: 40)), paint: .color(.init(red: 1, green: 0, blue: 0, alpha: 0.7))),
            .fill(.rect(.init(x: 52, y: 20, width: 24, height: 40)), paint: .color(.init(red: 0, green: 1, blue: 0, alpha: 0.2))),
            .endFilter,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 100, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func shadowsMatchDirect2D() throws {
        let bounds = RenderRect(x: 24, y: 20, width: 52, height: 36)
        let drop = RenderShadow(offset: .init(x: 4, y: 6), blur: 8, color: .init(red: 0, green: 0, blue: 0, alpha: 0.45))
        let cases: [(String, RenderDisplayList)] = [
            ("layerShadow", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginLayer(opacity: 1, shadow: drop, bounds: bounds),
                .fill(.roundedRect(bounds, radius: 8), paint: .color(red)),
                .endLayer,
            ])),
            ("filterShadow", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginFilter(.shadow(drop, blend: .normal, options: []), bounds: bounds),
                .fill(.roundedRect(bounds, radius: 8), paint: .color(blue)),
                .endFilter,
            ])),
            ("filterShadowOnly", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginFilter(.shadow(drop, blend: .normal, options: [.only]), bounds: bounds),
                .fill(.roundedRect(bounds, radius: 8), paint: .color(green)),
                .endFilter,
            ])),
            ("filterShadowAbove", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginFilter(.shadow(drop, blend: .multiply, options: [.above]), bounds: bounds),
                .fill(.roundedRect(bounds, radius: 8), paint: .color(.init(red: 0.9, green: 0.8, blue: 0.3))),
                .endFilter,
            ])),
            ("filterShadowInverted", RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
                .beginFilter(.shadow(.init(offset: .init(x: 2, y: 3), blur: 6, color: .init(red: 0, green: 0, blue: 0, alpha: 0.5)),
                                     blend: .normal, options: [.inverted, .above]), bounds: bounds),
                .fill(.roundedRect(bounds, radius: 8), paint: .color(.init(red: 0.9, green: 0.9, blue: 0.95))),
                .endFilter,
            ])),
        ]
        for (name, list) in cases {
            for scale in [1.0, 2.0] {
                let r = try compare(list, width: 100, height: 80, scale: scale)
                #expect(r.mean < 2.0 && r.far < 0.01, "\(name) scale \(scale): mean=\(r.mean), far=\(r.far)")
            }
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func projectionMatchesDirect2D() throws {
        let bounds = RenderRect(x: 20, y: 16, width: 60, height: 48)
        let proj = RenderProjection(
            affine: RenderTransform(a: 0.95, b: 0.06, c: -0.04, d: 0.92, tx: 4, ty: 2),
            xPerspective: 0.0018,
            yPerspective: 0.0006,
            depth: 1.0
        )
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 100, height: 80)), paint: .color(.white)),
            .beginProjection(proj, bounds: bounds),
            .fill(.rect(bounds), paint: .color(.init(red: 0.2, green: 0.5, blue: 0.9))),
            .fill(.rect(.init(x: 32, y: 26, width: 36, height: 28)), paint: .color(.init(red: 0.95, green: 0.75, blue: 0.15))),
            .endProjection,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 100, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func wicBitmapImagesAndNineSliceMatchDirect2D() throws {
        // 12x12 RGBA bitmap with distinct border and center for stretch + 9-slice + tint tests.
        let w = 12, h = 12
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let isBorder = x < 3 || x >= w - 3 || y < 3 || y >= h - 3
                rgba[idx] = isBorder ? 220 : 40
                rgba[idx + 1] = isBorder ? 50 : 180
                rgba[idx + 2] = isBorder ? 40 : 230
                rgba[idx + 3] = 255
            }
        }
        let d2dImage = try #require(D2DImage(pixels: rgba, width: w, height: h))
        let bitmap = RenderBitmap(native: d2dImage)
        let plain = RenderImage(source: .bitmap(bitmap), interpolation: .nearest)
        var sliced = RenderImage(source: .bitmap(bitmap), interpolation: .nearest)
        sliced.slices = RenderImage.Slices(top: 3, left: 3, bottom: 3, right: 3, width: 12, height: 12, tiles: false)
        var tinted = RenderImage(source: .bitmap(bitmap), interpolation: .nearest)
        tinted.tint = RenderColor(red: 0.1, green: 0.8, blue: 0.3, alpha: 0.8)
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 120, height: 80)), paint: .color(.white)),
            .image(plain, in: .init(x: 6, y: 8, width: 32, height: 32)),
            .image(sliced, in: .init(x: 44, y: 8, width: 68, height: 32)),
            .image(tinted, in: .init(x: 6, y: 46, width: 32, height: 26)),
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 120, height: 80, scale: scale)
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func incrementalAndScrollUpdatesMatchFullSkiaRender() throws {
        func scrollList(offset: Double) -> RenderDisplayList {
            var cmds: [RenderCommand] = [
                .fill(.rect(.init(x: 0, y: 0, width: 120, height: 100)), paint: .color(.white)),
                .save,
                .clip(.rect(.init(x: 10, y: 10, width: 100, height: 80))),
            ]
            for row in 0..<10 {
                let y = 10 + Double(row) * 20 - offset
                let color = RenderColor(red: Double(row % 3) * 0.3 + 0.1, green: Double((row + 1) % 3) * 0.3 + 0.1, blue: 0.7)
                cmds.append(.fill(.rect(.init(x: 14, y: y + 2, width: 92, height: 16)), paint: .color(color)))
            }
            cmds.append(.restore)
            return RenderDisplayList(commands: cmds)
        }
        let incremental = try #require(SkiaWindowsRenderer())
        let fresh = try #require(SkiaWindowsRenderer())
        _ = try incremental.pixels(of: scrollList(offset: 0), width: 120, height: 100, scale: 1)
        let scrolled = try incremental.pixels(of: scrollList(offset: 12), width: 120, height: 100, scale: 1)
        let reference = try fresh.pixels(of: scrollList(offset: 12), width: 120, height: 100, scale: 1)
        #expect(incremental.scrolledLastFrame != nil, "expected GPU scroll blit")
        #expect(scrolled == reference, "scrolled frame must match full Skia render identically")
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func directWriteTextMatchesDirect2D() throws {
        var boldItalic = RenderText("Regular Bold Italic Color", fontSize: 15, color: .black)
        var boldRun = RenderTextRun(location: 8, length: 4)
        boldRun.weight = 700
        var italicRun = RenderTextRun(location: 13, length: 6)
        italicRun.isItalic = true
        var colorRun = RenderTextRun(location: 20, length: 5)
        colorRun.color = RenderColor(red: 0.1, green: 0.35, blue: 0.85)
        colorRun.background = RenderColor(red: 0.95, green: 0.92, blue: 0.6)
        boldItalic.runs = [boldRun, italicRun, colorRun]

        let multiline = RenderText("First line of wrapped DirectWrite text that spans multiple lines cleanly.",
                                   fontSize: 14, color: .init(red: 0.15, green: 0.15, blue: 0.2), alignment: .center)

        var truncatedTail = RenderText("A very long line of text that must truncate with an ellipsis at the tail",
                                       fontSize: 14, color: .black)
        truncatedTail.lineLimit = 1
        truncatedTail.truncation = .tail

        var truncatedMiddle = RenderText("Middle truncation keeps both start and end visible",
                                         fontSize: 14, color: .black)
        truncatedMiddle.lineLimit = 1
        truncatedMiddle.truncation = .middle

        var truncatedHead = RenderText("Head truncation keeps the trailing part visible",
                                       fontSize: 14, color: .black)
        truncatedHead.lineLimit = 1
        truncatedHead.truncation = .head

        var decorated = RenderText("Underlined and Struck text", fontSize: 15, isBold: true, color: .init(red: 0.2, green: 0.1, blue: 0.4))
        decorated.isUnderlined = true
        decorated.isStrikethrough = true

        // Inline bitmap image inside text (U+FFFC object replacement character).
        var iconRGBA = [UInt8](repeating: 0, count: 12 * 12 * 4)
        for i in stride(from: 0, to: iconRGBA.count, by: 4) {
            iconRGBA[i] = 30; iconRGBA[i + 1] = 140; iconRGBA[i + 2] = 240; iconRGBA[i + 3] = 255
        }
        let iconImg = try #require(D2DImage(pixels: iconRGBA, width: 12, height: 12))
        var inlineText = RenderText("Hi \u{FFFC} Skia!", fontSize: 15, color: .black)
        var imgRun = RenderTextRun(location: 3, length: 1)
        imgRun.image = RenderTextRun.Image(source: .bitmap(RenderBitmap(native: iconImg)), width: 12, height: 12)
        inlineText.runs = [imgRun]

        let darkText = RenderText("Dark mode light text", fontSize: 15, isBold: false,
                                  color: RenderColor(red: 0.92, green: 0.94, blue: 0.98))

        let cases: [(String, RenderColor, RenderText, Int, Int)] = [
            ("regularBoldItalicColor", .white, boldItalic, 240, 36),
            ("multilineCenter", .white, multiline, 180, 80),
            ("truncatedTail", .white, truncatedTail, 150, 30),
            ("truncatedMiddle", .white, truncatedMiddle, 150, 30),
            ("truncatedHead", .white, truncatedHead, 150, 30),
            ("underlinedAndStrikethrough", .white, decorated, 220, 36),
            ("inlineBitmapImage", .white, inlineText, 160, 36),
            ("darkModeLightText", RenderColor(red: 0.12, green: 0.12, blue: 0.15), darkText, 200, 36),
        ]
        for (name, bg, text, w, h) in cases {
            let list = RenderDisplayList(commands: [
                .fill(.rect(.init(x: 0, y: 0, width: Double(w), height: Double(h))), paint: .color(bg)),
                .text(text, in: .init(x: 6, y: 6, width: Double(w - 12), height: Double(h - 12))),
            ])
            for scale in [1.0, 2.0] {
                let r = try compare(list, width: w, height: h, scale: scale, expectZeroApart: true)
                #expect(r.mean < 2.0 && r.far < 0.01, "\(name) scale \(scale): mean=\(r.mean), far=\(r.far)")
            }
        }

        // Transformed + semi-transparent decorated text.
        let angle = 0.08
        let rot = RenderTransform(a: cos(angle), b: sin(angle), c: -sin(angle), d: cos(angle), tx: 14, ty: 8)
        let transformedList = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 220, height: 64)), paint: .color(.white)),
            .save,
            .transform(rot),
            .opacity(0.65),
            .text(decorated, in: .init(x: 0, y: 0, width: 200, height: 32)),
            .restore,
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(transformedList, width: 220, height: 64, scale: scale, expectZeroApart: true)
            #expect(r.mean < 2.0 && r.far < 0.01, "transformedSemiTransparent scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }

    @Test(.enabled(if: SkiaWindowsRenderer.isBuiltIn))
    func controlAndGradientTextFallBackApartAndMatchDirect2D() throws {
        var gradText = RenderText("Gradient Text", fontSize: 16, isBold: true, color: .black)
        gradText.gradient = RenderTextGradient(.linearGradient(
            stops: [.init(color: red, location: 0), .init(color: blue, location: 1)],
            start: .init(x: 0, y: 0), end: .init(x: 1, y: 0)
        ))
        let list = RenderDisplayList(commands: [
            .fill(.rect(.init(x: 0, y: 0, width: 180, height: 80)), paint: .color(.white)),
            .text(gradText, in: .init(x: 8, y: 8, width: 164, height: 24)),
            .control(RenderControl(.pushButton), in: .init(x: 8, y: 40, width: 100, height: 26)),
        ])
        for scale in [1.0, 2.0] {
            let r = try compare(list, width: 180, height: 80, scale: scale, expectZeroApart: false)
            #expect(r.renderer.drawnApart >= 1, "gradient text and control should fall back via drawApart")
            #expect(r.mean < 2.0 && r.far < 0.01, "scale \(scale): mean=\(r.mean), far=\(r.far)")
        }
    }
}
#endif
