#if os(macOS) && canImport(CSkia)
import AppKit
import CSkia
import CoreText
import Metal
import QuartzCore

/// macOS platform adapter for `SkiaRendererCore`: CoreText glyph drawing, AppKit control bitmaps,
/// CoreGraphics image decoding/fallback rasterization, and Metal `ShaderRunner` interop.
@MainActor final class SkiaMacHost: SkiaPlatformHost {
    let context: OpaquePointer
    private let shaders: ShaderRunner?
    private let drawingApart: () -> NativeMacRenderer
    private weak var layer: CAMetalLayer?
    /// What lays out text as CoreGraphics does, and decodes pictures.
    private lazy var typesetter = drawingApart()
    /// The fonts of Skia for the fonts of the runs, which are kept so that they are the same.
    private var fonts: [ObjectIdentifier: (font: CTFont, id: Int32)] = [:]
    /// The pictures put on the GPU, with the frame each was last drawn in.
    private var pictures: [ObjectIdentifier: (image: CGImage, texture: Int32, frame: Int)] = [:]
    private var space: Int32 = 0
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!

    var drawingSpace: CGColorSpace { space == 1 ? Self.displayP3 : Self.sRGB }
    var supportsShaders: Bool { shaders != nil }

    init(context: OpaquePointer, shaders: ShaderRunner?, layer: CAMetalLayer,
         drawingApart: @escaping () -> NativeMacRenderer) {
        self.context = context
        self.shaders = shaders
        self.layer = layer
        self.drawingApart = drawingApart
    }

    func spaceChanged(to space: Int32) {
        self.space = space
        layer?.colorspace = space == 1 ? Self.displayP3 : Self.sRGB
    }

    var textExtentProvider: RenderTextExtent { typesetter.extent(of:in:) }

    private static func cgMatrix(_ m: RenderTransform) -> CGAffineTransform {
        CGAffineTransform(a: m.a, b: m.b, c: m.c, d: m.d, tx: m.tx, ty: m.ty)
    }

    func drawText(_ text: RenderText, in rect: RenderRect, core: SkiaRendererCore) -> Bool {
        let matrix = core.matrix
        let cgMat = Self.cgMatrix(matrix)
        guard let laid = typesetter.textDrawing(of: text, in: rect, matrix: cgMat) else {
            core.lastApartReason = "text(decorations nil)"
            return false
        }
        let gradients = laid.gradients
        if !gradients.isEmpty {
            for g in gradients {
                guard SkiaRendererCore.isDrawn(g.paint) else {
                    core.lastApartReason = "text(unsupported gradient)"
                    return false
                }
            }
        }
        let inlinePictures = laid.inlinePictures
        if !inlinePictures.isEmpty {
            for item in inlinePictures {
                let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y,
                                       width: item.rect.width, height: item.rect.height)
                guard resolveImage(item.image, in: place, matrix: matrix, scale: 1, frame: core.frame) != nil else {
                    core.lastApartReason = "text(unresolved inline image)"
                    return false
                }
            }
        }
        let a = core.alpha.last ?? 1
        if let cut = laid.cut {
            skb_save(context)
            skb_clip_rect(context, Float(rect.x), Float(rect.y - 1_000_000), Float(cut), 2_000_000, 1)
        }
        let strips = laid.strips
        let underlines = laid.underlines
        if gradients.isEmpty && strips.isEmpty && underlines.isEmpty && inlinePictures.isEmpty {
            for glyphRun in laid.runs { drawGlyphRun(glyphRun, at: rect, matrix: matrix, alpha: a) }
            if laid.cut != nil { skb_restore(context) }
            return true
        }
        // Line by line: backgrounds, plain letters, plain/own-colored underlines, inline images, and plain/own-colored strikethroughs.
        var last = -1
        for run in laid.runs where run.gradient < 0 { if run.line > last { last = run.line } }
        for strip in strips where strip.isUnder || strip.gradient < 0 { if strip.line > last { last = strip.line } }
        for u in underlines where u.gradient < 0 { if u.line > last { last = u.line } }
        for item in inlinePictures where item.gradient < 0 { if item.line > last { last = item.line } }
        let isAxisAligned = matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0
        if last >= 0 {
            var rIdx = 0, uIdx = 0, pIdx = 0, iIdx = 0, oIdx = 0
            let rCount = laid.runs.count, sCount = strips.count, pCount = underlines.count, iCount = inlinePictures.count
            for line in 0...last {
                while uIdx < sCount {
                    let strip = strips[uIdx]
                    if !strip.isUnder { uIdx += 1; continue }
                    if strip.line > line { break }
                    if strip.line == line { fillStrip(strip, at: rect, alpha: a) }
                    uIdx += 1
                }
                while rIdx < rCount {
                    let run = laid.runs[rIdx]
                    if run.gradient >= 0 { rIdx += 1; continue }
                    if run.line > line { break }
                    if run.line == line { drawGlyphRun(run, at: rect, matrix: matrix, alpha: a) }
                    rIdx += 1
                }
                while pIdx < pCount {
                    let underline = underlines[pIdx]
                    if underline.gradient >= 0 { pIdx += 1; continue }
                    if underline.line > line { break }
                    if underline.line == line, let tex = texture(of: underline.image, frame: core.frame) {
                        let place = underline.place
                        let quality: Int32 = isAxisAligned ? 0 : 2
                        skb_image_draw_part(context, tex, 0, 0, 0, 0, Float(place.x), Float(place.y), Float(place.width),
                                            Float(place.height), Float(a), quality, 1, 0, 0, 0, -1, 0, 0)
                    }
                    pIdx += 1
                }
                while iIdx < iCount {
                    let item = inlinePictures[iIdx]
                    if item.gradient >= 0 { iIdx += 1; continue }
                    if item.line > line { break }
                    if item.line == line {
                        let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y,
                                               width: item.rect.width, height: item.rect.height)
                        _ = core.run(.image(item.image, in: place))
                    }
                    iIdx += 1
                }
                while oIdx < sCount {
                    let strip = strips[oIdx]
                    if strip.isUnder || strip.gradient >= 0 { oIdx += 1; continue }
                    if strip.line > line { break }
                    if strip.line == line { fillStrip(strip, at: rect, alpha: a) }
                    oIdx += 1
                }
            }
        }
        // The letters (and gradient-colored underlines/images/strikethroughs) in black, and the gradient only where they are.
        for fill in gradients {
            let hasInlines = inlinePictures.contains { $0.gradient == fill.index }
            if !hasInlines, a >= 1, (core.modes.last ?? SkiaRendererCore.over) == SkiaRendererCore.over,
               Self.isOpaqueGradient(fill.paint) {
                skb_save(context)
                skb_concat(context, 1, 0, 0, 1, rect.x, rect.y)
                core.setShader(fill.paint)
                for glyphs in laid.runs where glyphs.gradient == fill.index {
                    drawGlyphRun(glyphs, originX: 0, originY: 0, baselineOriginY: rect.y, matrix: matrix, alpha: 1)
                }
                for underline in underlines where underline.gradient == fill.index {
                    if let tex = texture(of: underline.image, frame: core.frame) {
                        let place = underline.place
                        let quality: Int32 = isAxisAligned ? 0 : 2
                        skb_image_draw_part(context, tex, 0, 0, 0, 0,
                                            Float(place.x - rect.x), Float(place.y - rect.y),
                                            Float(place.width), Float(place.height),
                                            1, quality, 1, 0, 0, 0, -1, 0, 0)
                    }
                }
                for strip in strips where !strip.isUnder && strip.gradient == fill.index {
                    skb_rect(context, Float(strip.rect.minX), Float(strip.rect.minY),
                             Float(strip.rect.width), Float(strip.rect.height), 0, 0, 0, 1)
                }
                skb_shader_clear(context)
                skb_restore(context)
                continue
            }
            let area = fill.area.offsetBy(dx: rect.x, dy: rect.y)
            _ = core.run(.beginLayer(opacity: a, shadow: nil,
                                     bounds: RenderRect(x: area.minX, y: area.minY, width: area.width, height: area.height)))
            for glyphs in laid.runs where glyphs.gradient == fill.index { drawGlyphRun(glyphs, at: rect, matrix: matrix, alpha: 1) }
            for underline in underlines where underline.gradient == fill.index {
                if let tex = texture(of: underline.image, frame: core.frame) {
                    let place = underline.place
                    let quality: Int32 = isAxisAligned ? 0 : 2
                    skb_image_draw_part(context, tex, 0, 0, 0, 0, Float(place.x), Float(place.y), Float(place.width),
                                        Float(place.height), 1, quality, 1, 0, 0, 0, -1, 0, 0)
                }
            }
            for item in inlinePictures where item.gradient == fill.index {
                let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y,
                                       width: item.rect.width, height: item.rect.height)
                _ = core.run(.image(item.image, in: place))
            }
            for strip in strips where !strip.isUnder && strip.gradient == fill.index { fillStrip(strip, at: rect, alpha: 1) }
            _ = core.run(.save)
            _ = core.run(.transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: rect.x, ty: rect.y)))
            skb_paint_in(context, 1)
            _ = core.run(.fill(.rect(RenderRect(x: fill.area.minX, y: fill.area.minY, width: fill.area.width, height: fill.area.height)),
                               paint: fill.paint))
            skb_blend(context, core.modes.last ?? SkiaRendererCore.over)
            _ = core.run(.restore)
            _ = core.run(.endLayer)
        }
        if laid.cut != nil { skb_restore(context) }
        return true
    }

    private static func isOpaqueGradient(_ paint: RenderPaint) -> Bool {
        switch paint {
        case let .linearGradient(stops, _, _),
             let .radialGradient(stops, _, _, _, _),
             let .conicGradient(stops, _, _):
            return !stops.isEmpty && stops.allSatisfy { $0.color.alpha >= 1 }
        case .color, .shader:
            return false
        }
    }

    private func drawGlyphRun(_ run: RenderTextLayout.GlyphRun, at rect: RenderRect, matrix: RenderTransform, alpha: Double) {
        drawGlyphRun(run, originX: rect.x, originY: rect.y, baselineOriginY: rect.y, matrix: matrix, alpha: alpha)
    }

    private func drawGlyphRun(_ run: RenderTextLayout.GlyphRun, originX: Double, originY: Double, baselineOriginY: Double,
                              matrix: RenderTransform, alpha: Double) {
        let key = ObjectIdentifier(run.font)
        let font: Int32
        if let kept = fonts[key] { font = kept.id } else {
            if fonts.count > 4096 { fonts.removeAll() }
            font = skb_font(context, Unmanaged.passUnretained(run.font).toOpaque())
            fonts[key] = (run.font, font)
        }
        let (r, g, b, a) = run.rgba
        // CoreGraphics takes a baseline down to a whole pixel, where Skia takes it to the nearest one.
        var y = originY
        if let first = run.positions.first, matrix.b == 0, matrix.c == 0, matrix.d > 0 {
            let device = matrix.d * (baselineOriginY + first.y) + matrix.ty
            y += ((device - 0.001).rounded(.up) - device) / matrix.d
        }
        run.glyphs.withUnsafeBufferPointer { glyphs in
            run.positions.withUnsafeBytes { places in
                skb_glyphs(context, font, glyphs.baseAddress, places.baseAddress?.assumingMemoryBound(to: Double.self),
                           Int32(glyphs.count), Float(originX), Float(y), r, g, b, a * Float(alpha))
            }
        }
    }

    private func fillStrip(_ strip: RenderTextLayout.Strip, at rect: RenderRect, alpha: Double) {
        let place = strip.rect.offsetBy(dx: rect.x, dy: rect.y)
        let (r, g, b, a) = strip.rgba
        skb_rect(context, Float(place.minX), Float(place.minY), Float(place.width), Float(place.height), r, g, b, a * Float(alpha))
    }

    func drawControl(_ control: RenderControl, in rect: RenderRect, core: SkiaRendererCore) -> Bool {
        let cgMat = Self.cgMatrix(core.matrix)
        guard let (native, place, isExact) = typesetter.controlPicture(of: control, in: rect, matrix: cgMat),
              let tex = texture(of: native, frame: core.frame) else { return false }
        let a = core.alpha.last ?? 1
        skb_image_draw_part(context, tex, 0, 0, 0, 0,
                            Float(place.x), Float(place.y), Float(place.width), Float(place.height),
                            Float(a), isExact ? 0 : 2, 1, 0, 0, 0, -1, 0, 0)
        return true
    }

    func resolveImage(_ image: RenderImage, in rect: RenderRect, matrix: RenderTransform, scale: Double, frame: Int) -> SkiaResolvedImage? {
        guard let (native, place, isExact, isInDevice) = typesetter.picture(of: image, in: rect, matrix: Self.cgMatrix(matrix)),
              let tex = texture(of: native, frame: frame) else { return nil }
        return SkiaResolvedImage(texture: tex, place: place, width: native.width, height: native.height,
                                 isExact: isExact, isInDevice: isInDevice, tint: image.tint.map(typesetter.resolved))
    }

    private func texture(of native: CGImage, frame: Int) -> Int32? {
        let key = ObjectIdentifier(native)
        if let kept = pictures[key] {
            pictures[key]?.frame = frame
            return kept.texture
        }
        let width = native.width, height = native.height
        guard width > 0, height > 0, width <= 16384, height <= 16384,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: drawingSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = bitmap.data else { return nil }
        bitmap.draw(native, in: CGRect(x: 0, y: 0, width: width, height: height))
        let tex = skb_picture_make(context, data, Int32(width), Int32(height), width * 4, space)
        guard tex != 0 else { return nil }
        pictures[key] = (native, tex, frame)
        return tex
    }

    func runFillShader(_ shader: RenderShader, outset: Float, matrix: RenderTransform, space: Int32, draw: () -> Void) -> Bool {
        guard let shaders else { return false }
        var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
        guard skb_path_device_bounds(context, outset, &x, &y, &w, &h) != 0 else { return true }
        if let texture = shaders.runOnGPU(shader, as: .fill, source: nil, width: Int(w), height: Int(h),
                                          originX: Int(x), originY: Int(y), transform: Self.cgMatrix(matrix),
                                          space: drawingSpace, images: typesetter.image) {
            if skb_shader_mtl(context, Unmanaged.passUnretained(texture).toOpaque(), x, y, w, h, space) != 0 {
                draw()
                skb_shader_clear(context)
            }
        }
        return true
    }

    func finishShaderFilter(
        _ shader: RenderShader, use: SkiaShaderUse, bounds: RenderRect, reach: RenderPoint,
        matrix: RenderTransform, space: Int32, outerAlpha: Float, mode: Int32, keep: Bool,
        outX: inout Float, outY: inout Float, outW: inout Float, outH: inout Float
    ) -> Int32 {
        let runnerUse: ShaderRunner.Use = switch use {
        case .color: .color
        case .distortion: .distortion
        case .layer: .layer
        }
        var ox: Int32 = 0, oy: Int32 = 0, ow: Int32 = 0, oh: Int32 = 0
        var result: (any MTLTexture)?
        if let shaders, let raw = skb_offscreen_texture(context, &ox, &oy, &ow, &oh) {
            let source = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? any MTLTexture
            result = shaders.runOnGPU(shader, as: runnerUse, source: source, width: Int(ow), height: Int(oh),
                                      originX: Int(ox), originY: Int(oy), transform: Self.cgMatrix(matrix),
                                      space: drawingSpace, images: typesetter.image)
        }
        let rx = abs(reach.x), ry = abs(reach.y)
        let ptr = result.map { Unmanaged.passUnretained($0).toOpaque() }
        if keep {
            return skb_offscreen_end_mtl_keep(context, ptr, space, use == .color ? 1 : 0,
                                             Float(bounds.x - rx), Float(bounds.y - ry),
                                             Float(bounds.width + 2 * rx), Float(bounds.height + 2 * ry),
                                             outerAlpha, mode, &outX, &outY, &outW, &outH)
        }
        skb_offscreen_end_mtl(context, ptr, space, use == .color ? 1 : 0,
                              Float(bounds.x - rx), Float(bounds.y - ry),
                              Float(bounds.width + 2 * rx), Float(bounds.height + 2 * ry),
                              outerAlpha, mode)
        return 0
    }

    func rasterizeApart(
        _ commands: ArraySlice<RenderCommand>, width: Int, height: Int,
        matrix: RenderTransform, scale: Double, space: Int32
    ) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let ok: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let bitmap = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                         space: drawingSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: 1, y: -1)
            bitmap.concatenate(Self.cgMatrix(matrix))
            let outer = NSGraphicsContext.current
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
            try? drawingApart().render(RenderDisplayList(commands: Array(commands)), in: bitmap)
            NSGraphicsContext.current = outer
            return true
        }
        return ok ? pixels : nil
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

/// Draws a render list with Skia on the GPU, in a `CAMetalLayer`. What Skia does not draw yet is drawn with
/// CoreGraphics apart, kept as a texture while it stays the same, and put in its place.
@MainActor public final class SkiaLayerRenderer {
    /// Whether Skia is built in (AtomicGraphics/Scripts/build-skia.sh).
    nonisolated public static let isBuiltIn = skb_available() == 1
    /// Whether windows draw with Skia: it is built in and ATOMIC_SKIA is 1.
    nonisolated public static let isEnabled = ProcessInfo.processInfo.environment["ATOMIC_SKIA"] == "1" && isBuiltIn

    /// The device of the GPU, and the context of Skia on it, which all windows share.
    private struct GPU {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let context: OpaquePointer
        let shaders: ShaderRunner?
    }
    private static let gpu: GPU? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let context = skb_create_with(Unmanaged.passUnretained(device).toOpaque(),
                                            Unmanaged.passUnretained(queue).toOpaque()) else { return nil }
        return GPU(device: device, queue: queue, context: context, shaders: ShaderRunner(device: device, queue: queue))
    }()

    /// A renderer for a window, when windows draw with Skia and there is a GPU.
    /// - Parameter drawingApart: What draws with CoreGraphics what Skia does not.
    public static func make(drawingApart: @escaping () -> NativeMacRenderer) -> SkiaLayerRenderer? {
        guard isEnabled else { return nil }
        return makeAnyway(drawingApart: drawingApart)
    }

    /// A renderer whether windows draw with Skia or not, when it is built in and there is a GPU.
    static func makeAnyway(drawingApart: @escaping () -> NativeMacRenderer) -> SkiaLayerRenderer? {
        guard isBuiltIn, let gpu else { return nil }
        return SkiaLayerRenderer(gpu: gpu, drawingApart: drawingApart)
    }

    private final class SkiaMetalLayer: CAMetalLayer {
        var snapshot: (() -> CGImage?)?
        override func render(in ctx: CGContext) {
            guard let image = snapshot?() else { return }
            ctx.saveGState()
            if ctx.ctm.d < 0 {
                ctx.translateBy(x: 0, y: bounds.height)
                ctx.scaleBy(x: 1, y: -1)
            }
            ctx.draw(image, in: bounds)
            ctx.restoreGState()
        }
    }

    /// The layer it draws in, to be put where the content of the window goes.
    public let layer: CAMetalLayer = SkiaMetalLayer()
    private let host: SkiaMacHost
    private let core: SkiaRendererCore

    /// Returns the process-wide `drawApart` breakdown recorded when `ATOMIC_SKIA_APART=1`.
    public static func apartReport() -> [(reason: String, count: Int)] { SkiaApartRecorder.report() }

    /// How many times a cached effect texture was reused.
    var cachedEffectHits: Int { core.cachedEffectHits }
    /// How many runs of commands CoreGraphics draws for it, kept.
    var drawnApart: Int { core.drawnApart }
    /// Counts of `drawApart` invocations by command kind and reason.
    var apartBreakdown: [String: Int] { core.apartBreakdown }
    /// The parts of the last frame that were drawn again, in the coordinates of the list; all of it when nil.
    var drawnAgain: [RenderRect]? { core.drawnAgain }
    /// The scroll blit performed on the last frame, if any.
    var scrolledLastFrame: (viewport: RenderRect, dx: Double, dy: Double)? { core.scrolledLastFrame }

    private init(gpu: GPU, drawingApart: @escaping () -> NativeMacRenderer) {
        layer.device = gpu.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = false
        layer.anchorPoint = .zero
        layer.zPosition = -1
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull()]
        host = SkiaMacHost(context: gpu.context, shaders: gpu.shaders, layer: layer, drawingApart: drawingApart)
        core = SkiaRendererCore(host: host)
        (layer as? SkiaMetalLayer)?.snapshot = { [weak self] in self?.snapshotBack() }
    }

    private func snapshotBack() -> CGImage? {
        let width = core.backWidth, height = core.backHeight
        guard core.back != 0, width > 0, height > 0 else { return nil }
        let rowBytes = width * 4
        var data = Data(count: rowBytes * height)
        let ok = data.withUnsafeMutableBytes { ptr in
            skb_back_read(host.context, core.back, ptr.baseAddress, rowBytes)
        }
        guard ok != 0, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: host.drawingSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Draws `list`, whose `origin` is at the corner of the layer, in the layer at `frame`: only what changed since the
    /// last one, and nothing when nothing did.
    /// - Parameter wideColor: Whether it draws in Display P3, where the colors of wider gamuts show, or in sRGB.
    public func render(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect, scale: CGFloat, wideColor: Bool = false) {
        _ = show(list, origin: origin, frame: frame, scale: scale, wideColor: wideColor, reading: false)
    }

    /// Draws `list` as `render` does and gives its BGRA pixels, premultiplied, with the width they are in.
    public func renderAndRead(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect, scale: CGFloat,
                              wideColor: Bool = false) -> (pixels: [UInt8], width: Int)? {
        layer.framebufferOnly = false
        return show(list, origin: origin, frame: frame, scale: scale, wideColor: wideColor, reading: true)
    }

    /// Has the next frame drawn whole, and what was drawn apart drawn again: the same things look different.
    public func drawAllAgain() {
        core.drawAllAgain()
    }

    private func show(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect, scale: CGFloat, wideColor: Bool,
                      reading: Bool) -> (pixels: [UInt8], width: Int)? {
        if layer.frame != frame { layer.frame = frame }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        let size = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        guard size.width > 0, size.height > 0 else { return nil }
        if layer.drawableSize != size { layer.drawableSize = size }

        let space: Int32 = wideColor ? 1 : 0
        guard core.renderToBack(list, origin: origin, width: frame.width, height: frame.height,
                                scale: Double(scale), space: space, forceReturn: reading) else { return nil }

        let width = core.backWidth, height = core.backHeight
        var pixels = reading ? [UInt8](repeating: 0, count: width * height * 4) : []
        let isShown = pixels.withUnsafeMutableBytes {
            skb_back_show(host.context, core.back, Unmanaged.passUnretained(layer).toOpaque(),
                          reading ? $0.baseAddress : nil, width * 4)
        }
        core.endFrame()
        return isShown != 0 && reading ? (pixels, width) : nil
    }
}
#endif
