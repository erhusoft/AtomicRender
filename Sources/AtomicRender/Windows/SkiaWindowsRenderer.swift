#if os(Windows) && canImport(CSkia)
import AtomicGraphics
import CSkia
import Foundation

/// Windows platform adapter for `SkiaRendererCore` (Phase 1): WIC-decoded images uploaded to D3D12 textures,
/// and `WindowsRenderer` Direct2D offscreen bitmap fallback for text, controls, system symbols, and shaders.
@MainActor final class SkiaWindowsHost: SkiaPlatformHost {
    let context: OpaquePointer
    private let imageResolver: WindowsRenderer.ImageResolver?
    private lazy var fallback = WindowsRenderer(imageResolver: imageResolver)
    /// WIC images uploaded to GPU textures, with the frame each was last drawn in.
    private var pictures: [ObjectIdentifier: (image: D2DImage, texture: Int32, frame: Int)] = [:]

    var supportsShaders: Bool { false }

    init(context: OpaquePointer, imageResolver: WindowsRenderer.ImageResolver? = nil) {
        self.context = context
        self.imageResolver = imageResolver
    }

    func spaceChanged(to space: Int32) {}

    var textExtentProvider: RenderTextExtent { WindowsTextLayout.extent(of:in:) }

    func drawText(_ text: RenderText, in rect: RenderRect, core: SkiaRendererCore) -> Bool {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return true }
        // Text with gradients falls back to Direct2D apart for now.
        if text.gradient != nil || text.runs.contains(where: { $0.gradient != nil }) {
            core.lastApartReason = "text(windows gradient)"
            return false
        }
        let layout = WindowsTextLayout.placed(text, width: rect.width, height: rect.height)
        // If any inline image is a system symbol (which still draws apart on Windows), fall back before drawing anything.
        if layout.images.contains(where: {
            if case .systemSymbol = $0.image.source { return true }
            return false
        }) {
            core.lastApartReason = "text(windows inline symbol)"
            return false
        }
        let a = core.alpha.last ?? 1
        var colorRuns: [skb_text_color_run] = []
        for run in text.runs {
            let start = min(max(0, run.location), layout.native.length)
            let length = min(max(0, run.length), layout.native.length - start)
            guard length > 0 else { continue }
            if let bg = run.background {
                for area in layout.native.areas(from: start, length: length) {
                    skb_rect(context, Float(rect.x + area.x), Float(rect.y + area.y),
                             Float(area.width), Float(area.height),
                             Float(bg.red), Float(bg.green), Float(bg.blue), Float(bg.alpha * a))
                }
            }
            if let color = run.color {
                colorRuns.append(skb_text_color_run(
                    location: UInt32(start), length: UInt32(length),
                    r: Float(color.red), g: Float(color.green), b: Float(color.blue), a: Float(color.alpha * a)
                ))
            }
        }
        let c = text.color
        let drawn: Int32 = colorRuns.withUnsafeBufferPointer { buf in
            skb_draw_dwrite_layout(
                context, layout.native.native, Float(rect.x), Float(rect.y),
                Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a),
                buf.baseAddress, Int32(buf.count)
            )
        }
        guard drawn != 0 else {
            core.lastApartReason = "text(dwrite draw failed)"
            return false
        }
        for image in layout.images {
            guard let area = layout.native.areas(from: image.location, length: 1).first else { continue }
            var line = 0
            while line < layout.lineCount - 1, area.y >= layout.metrics.pitch * Double(line + 1) - 0.5 { line += 1 }
            let base = rect.y + layout.baseline(of: line)
            let place = RenderRect(x: rect.x + area.x, y: base - image.size.y + image.drop,
                                   width: image.size.x, height: image.size.y)
            _ = core.run(.image(image.image, in: place))
        }
        return true
    }

    func drawControl(_ control: RenderControl, in rect: RenderRect, core: SkiaRendererCore) -> Bool {
        return false
    }

    func resolveImage(_ image: RenderImage, in rect: RenderRect, matrix: RenderTransform, scale: Double, frame: Int) -> SkiaResolvedImage? {
        if case .systemSymbol = image.source { return nil }
        let source = AssetCatalogs.resolved(image.source, scale: scale, isDark: image.isDark)
        guard let native = imageResolver?(image.source) ?? WindowsImages.image(for: source),
              let tex = texture(of: native, frame: frame) else { return nil }
        return SkiaResolvedImage(texture: tex, place: rect, width: native.width, height: native.height,
                                 isExact: false, isInDevice: false, tint: image.tint)
    }

    private func texture(of native: D2DImage, frame: Int) -> Int32? {
        let key = ObjectIdentifier(native)
        if let kept = pictures[key] {
            pictures[key]?.frame = frame
            return kept.texture
        }
        guard native.width > 0, native.height > 0, native.width <= 16384, native.height <= 16384,
              let rgba = native.copyPremultipliedRGBA() else { return nil }
        let tex: Int32 = rgba.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return 0 }
            return skb_picture_make(context, base, Int32(native.width), Int32(native.height), native.width * 4, 0)
        }
        guard tex != 0 else { return nil }
        pictures[key] = (native, tex, frame)
        return tex
    }

    func runFillShader(_ shader: RenderShader, outset: Float, matrix: RenderTransform, space: Int32, draw: () -> Void) -> Bool {
        false
    }

    func finishShaderFilter(
        _ shader: RenderShader, use: SkiaShaderUse, bounds: RenderRect, reach: RenderPoint,
        matrix: RenderTransform, space: Int32, outerAlpha: Float, mode: Int32, keep: Bool,
        outX: inout Float, outY: inout Float, outW: inout Float, outH: inout Float
    ) -> Int32 {
        0
    }

    func rasterizeApart(
        _ commands: ArraySlice<RenderCommand>, width: Int, height: Int,
        matrix: RenderTransform, scale: Double, space: Int32
    ) -> [UInt8]? {
        let invScale = scale > 0 ? 1.0 / scale : 1.0
        let localTransform = RenderTransform(
            a: matrix.a * invScale, b: matrix.b * invScale,
            c: matrix.c * invScale, d: matrix.d * invScale,
            tx: matrix.tx * invScale, ty: matrix.ty * invScale
        )
        var wrapped: [RenderCommand] = []
        wrapped.reserveCapacity(commands.count + 3)
        wrapped.append(.save)
        wrapped.append(.transform(localTransform))
        wrapped.append(contentsOf: commands)
        wrapped.append(.restore)
        guard var bgra = try? fallback.pixels(of: RenderDisplayList(commands: wrapped),
                                              width: width, height: height, scale: scale),
              bgra.count >= width * height * 4 else { return nil }
        // Direct2D bitmap output is premultiplied BGRA8; CSkia expects premultiplied RGBA8.
        for i in stride(from: 0, to: width * height * 4, by: 4) {
            bgra.swapAt(i, i + 2)
        }
        return bgra
    }

    func pruneTextures(currentFrame: Int) {
        for (key, kept) in pictures where currentFrame - kept.frame > 120 {
            skb_image_free(context, kept.texture)
            pictures[key] = nil
        }
    }

    func clearTextures() {
        for kept in pictures.values { skb_image_free(context, kept.texture) }
        pictures = [:]
    }
}

/// Offscreen Skia Direct3D 12 renderer for Windows (Phase 1), sharing `SkiaRendererCore` with macOS.
/// Window swap-chain presentation is Phase 3; this renderer is used for offscreen parity and testing.
@MainActor public final class SkiaWindowsRenderer {
    /// Whether Skia D3D12 is built into `CSkia`.
    nonisolated public static let isBuiltIn = skb_available() == 1

    /// Shared D3D12 Ganesh context across offscreen renderers.
    private static let sharedContext: OpaquePointer? = {
        guard isBuiltIn else { return nil }
        return skb_create(1, 1, 0)
    }()

    private let host: SkiaWindowsHost
    private let core: SkiaRendererCore

    /// How many times a cached effect texture was reused.
    public var cachedEffectHits: Int { core.cachedEffectHits }
    /// How many runs of commands Direct2D drew apart, kept.
    public var drawnApart: Int { core.drawnApart }
    /// Counts of `drawApart` invocations by command kind and reason.
    public var apartBreakdown: [String: Int] { core.apartBreakdown }
    /// The parts of the last frame that were drawn again; nil when drawn whole.
    var drawnAgain: [RenderRect]? { core.drawnAgain }
    /// The scroll blit performed on the last frame, if any.
    var scrolledLastFrame: (viewport: RenderRect, dx: Double, dy: Double)? { core.scrolledLastFrame }

    public init?(imageResolver: WindowsRenderer.ImageResolver? = nil) {
        guard let context = Self.sharedContext else { return nil }
        host = SkiaWindowsHost(context: context, imageResolver: imageResolver)
        core = SkiaRendererCore(host: host)
    }

    public func drawAllAgain() {
        core.drawAllAgain()
    }

    /// Renders `list` offscreen with Skia D3D12 and returns premultiplied BGRA8 pixels matching `WindowsRenderer.pixels`.
    /// - Parameters:
    ///   - width: Width in device pixels (matching `WindowsRenderer.pixels(of:width:height:scale:)`).
    ///   - height: Height in device pixels.
    ///   - scale: Logical-to-device pixel scale.
    public func pixels(of list: RenderDisplayList, width: Int, height: Int, scale: Double = 1) throws -> [UInt8] {
        guard width > 0, height > 0, scale > 0 else { throw RenderError.invalidBitmapSize }
        let logicalW = Double(width) / scale
        let logicalH = Double(height) / scale
        guard core.renderToBack(list, origin: RenderPoint(x: 0, y: 0), width: logicalW, height: logicalH,
                                scale: scale, space: 0, forceReturn: true) else {
            throw RenderError.bitmapCreationFailed
        }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ok = rgba.withUnsafeMutableBytes { buf in
            skb_back_read(host.context, core.back, buf.baseAddress, width * 4)
        }
        core.endFrame()
        guard ok != 0 else { throw RenderError.bitmapCreationFailed }
        // Convert premultiplied RGBA8 from `skb_back_read` to premultiplied BGRA8 to match `WindowsRenderer.pixels`.
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgba.swapAt(i, i + 2)
        }
        return rgba
    }
}
#endif
