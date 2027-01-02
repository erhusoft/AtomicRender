#if os(macOS) && canImport(CSkia)
import AppKit
import CSkia
import CoreText
import Metal
import QuartzCore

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
    private let context: OpaquePointer
    private let shaders: ShaderRunner?
    private let drawingApart: () -> NativeMacRenderer
    /// The opacity and the transform of each open group, the last one being the current.
    private var alpha: [Double] = [1]
    private var matrices: [CGAffineTransform] = []
    private var matrix = CGAffineTransform.identity
    /// How what is drawn mixes with what is behind it in each open group, as Skia numbers it.
    private var modes: [Int32] = [over]
    private static let over: Int32 = 3
    /// What is done with what is drawn in each surface of its own that is open, when it is put back.
    private enum Effect {
        case blur(sigma: Float)
        case colorMatrix([Float])
        case projection(RenderProjection, origin: RenderPoint)
        case threshold(low: Float, high: Float, color: RenderColor)
        case shadow(dx: Float, dy: Float, sigma: Float, color: RenderColor, blend: Int32, options: Int32, opacity: Float)
        case shader(RenderShader, use: ShaderRunner.Use, bounds: RenderRect, reach: RenderPoint)
        case mask(RenderDisplayList, bounds: RenderRect)
        /// A mask of one shape, drawn as a clip, in a layer when it is not opaque as a whole.
        case shape(layered: Bool)
    }
    private struct OpenEffect {
        let kind: Effect
        let cache: PendingCache?
    }
    private struct EffectBucket: Hashable {
        let a, b, c, d: Int64
        let phaseX, phaseY: Int
        let bx, by, bw, bh: UInt64
        let count: Int
        init(matrix: CGAffineTransform, bounds: RenderRect, count: Int) {
            a = Int64((matrix.a * 10000).rounded())
            b = Int64((matrix.b * 10000).rounded())
            c = Int64((matrix.c * 10000).rounded())
            d = Int64((matrix.d * 10000).rounded())
            let fx = matrix.tx - floor(matrix.tx), fy = matrix.ty - floor(matrix.ty)
            let px = Int((fx * 1000).rounded()), py = Int((fy * 1000).rounded())
            phaseX = px >= 1000 ? 0 : px
            phaseY = py >= 1000 ? 0 : py
            bx = bounds.x.bitPattern
            by = bounds.y.bitPattern
            bw = bounds.width.bitPattern
            bh = bounds.height.bitPattern
            self.count = count
        }
    }
    private struct PendingCache {
        let bucket: EffectBucket
        let commands: [RenderCommand]
        let matrix: CGAffineTransform
    }
    private struct KeptEffect {
        let commands: [RenderCommand]
        let matrix: CGAffineTransform
        let image: Int32
        let x, y, width, height: Float
        var frame: Int
    }
    private var effects: [OpenEffect] = []
    /// Whether each open `.beginLayer` used an offscreen shadow surface (closed via `effects`) vs `skb_save_layer`.
    private var layerOffscreen: [Bool] = []
    private var nextCache: PendingCache?
    private var cachedEffects: [EffectBucket: [KeptEffect]] = [:]
    /// How many times a cached effect texture was reused.
    private(set) var cachedEffectHits = 0
    /// What was drawn apart, as a texture, with what it was drawn from.
    private struct Apart {
        let commands: ArraySlice<RenderCommand>
        let matrix: CGAffineTransform
        var image: Int32 = 0
        var x: Float = 0, y: Float = 0, width: Float = 0, height: Float = 0
        /// The last frame that drew it.
        var frame: Int
    }
    private var apart: [Apart] = []
    /// How many runs of commands CoreGraphics draws for it, kept.
    var drawnApart: Int { apart.count }
    /// Counts of `drawApart` invocations by command kind and reason.
    private(set) var apartBreakdown: [String: Int] = [:]
    private var lastApartReason: String?
    /// Process-wide breakdown recorded when `ATOMIC_SKIA_APART=1` is set.
    private static let tracksApart = ProcessInfo.processInfo.environment["ATOMIC_SKIA_APART"] == "1"
    private static var recordedApart: [String: Int] = [:]
    /// Returns and resets the process-wide `drawApart` breakdown recorded when `ATOMIC_SKIA_APART=1`.
    public static func apartReport() -> [(reason: String, count: Int)] {
        recordedApart.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { (reason: $0.key, count: $0.value) }
    }
    /// What lays out text as CoreGraphics does, and decodes pictures.
    private lazy var typesetter = drawingApart()
    /// The fonts of Skia for the fonts of the runs, which are kept so that they are the same.
    private var fonts: [ObjectIdentifier: (font: CTFont, id: Int32)] = [:]
    /// Reusable gradient stop buffers to avoid heap allocations per gradient command.
    private var stopColors: [Float] = []
    private var stopLocations: [Float] = []
    /// The pictures put on the GPU, with the frame each was last drawn in.
    private var pictures: [ObjectIdentifier: (image: CGImage, texture: Int32, frame: Int)] = [:]
    private var frame = 0
    /// The space it draws in: 0 sRGB, 1 Display P3.
    private var space: Int32 = 0
    private static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    /// What keeps the frames, and its size in pixels.
    private var back: Int32 = 0
    private var backSize = CGSize.zero
    /// The last list shown, with where it was.
    private var shown: (list: RenderDisplayList, origin: RenderPoint, scale: CGFloat)?

    private init(gpu: GPU, drawingApart: @escaping () -> NativeMacRenderer) {
        context = gpu.context
        shaders = gpu.shaders
        self.drawingApart = drawingApart
        layer.device = gpu.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = false
        layer.anchorPoint = .zero
        layer.zPosition = -1
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull()]
        (layer as? SkiaMetalLayer)?.snapshot = { [weak self] in self?.snapshotBack() }
    }

    private func snapshotBack() -> CGImage? {
        let width = Int(backSize.width), height = Int(backSize.height)
        guard back != 0, width > 0, height > 0 else { return nil }
        let rowBytes = width * 4
        var data = Data(count: rowBytes * height)
        let ok = data.withUnsafeMutableBytes { ptr in
            skb_back_read(context, back, ptr.baseAddress, rowBytes)
        }
        guard ok != 0, let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: drawingSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    isolated deinit {
        if back != 0 { skb_back_free(context, back) }
        for kept in apart where kept.image != 0 { skb_image_free(context, kept.image) }
        for entries in cachedEffects.values { for kept in entries { skb_image_free(context, kept.image) } }
        for kept in pictures.values { skb_image_free(context, kept.texture) }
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
        shown = nil
        for kept in apart where kept.image != 0 { skb_image_free(context, kept.image) }
        apart = []
        for entries in cachedEffects.values { for kept in entries { skb_image_free(context, kept.image) } }
        cachedEffects = [:]
        for kept in pictures.values { skb_image_free(context, kept.texture) }
        pictures = [:]
    }

    /// What is drawn whole or not at all when part of a frame is drawn again: what CoreGraphics draws apart. Skia draws a
    /// shadow, or a conic gradient, in part as it draws it whole.
    private nonisolated static func isWhole(_ command: RenderCommand) -> Bool {
        switch command {
        case .beginLayer: false
        case .fill(_, .conicGradient, _), .stroke(_, .conicGradient, _): false
        default: command.isIndivisible
        }
    }

    /// The parts of the last frame that were drawn again, in the coordinates of the list; all of it when nil.
    private(set) var drawnAgain: [RenderRect]?
    /// The scroll blit performed on the last frame, if any.
    private(set) var scrolledLastFrame: (viewport: RenderRect, dx: Double, dy: Double)?

    private func show(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect, scale: CGFloat, wideColor: Bool,
                      reading: Bool) -> (pixels: [UInt8], width: Int)? {
        // What was drawn in another space is drawn again in this one.
        let space: Int32 = wideColor ? 1 : 0
        if space != self.space {
            self.space = space
            layer.colorspace = space == 1 ? Self.displayP3 : Self.sRGB
            drawAllAgain()
            if back != 0 { skb_back_free(context, back) }
            back = 0
        }
        if layer.frame != frame { layer.frame = frame }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        let size = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        guard size.width > 0, size.height > 0 else { return nil }
        if layer.drawableSize != size { layer.drawableSize = size }
        if back == 0 || backSize != size {
            if back != 0 { skb_back_free(context, back) }
            back = skb_back_make(context, Int32(size.width), Int32(size.height), space)
            backSize = size
            shown = nil
        }
        guard back != 0 else { return nil }
        // Only the parts that changed are drawn again, when the pixels are those of the list.
        let bounds = RenderRect(x: origin.x, y: origin.y, width: frame.width, height: frame.height)
        let isAligned = [origin.x, origin.y, frame.width, frame.height].allSatisfy { ($0 * scale).rounded() == $0 * scale }
        var areas: [RenderRect]?
        scrolledLastFrame = nil
        if let shown, isAligned, shown.scale == scale {
            if shown.origin != origin, list == shown.list {
                // Whole-viewport origin shift by integer device pixels: blit the overlap and repaint only the exposed strip(s).
                let dx = shown.origin.x - origin.x, dy = shown.origin.y - origin.y
                let pxDx = Int((dx * scale).rounded()), pxDy = Int((dy * scale).rounded())
                if (pxDx != 0 || pxDy != 0),
                   abs(dx * scale - Double(pxDx)) < 1e-3, abs(dy * scale - Double(pxDy)) < 1e-3,
                   abs(dx) < bounds.width * 0.6, abs(dy) < bounds.height * 0.6 {
                    let srcX = max(0, -pxDx), srcY = max(0, -pxDy)
                    let srcW = Int(size.width) - abs(pxDx), srcH = Int(size.height) - abs(pxDy)
                    if srcW > 0, srcH > 0, skb_back_scroll(context, back, Int32(srcX), Int32(srcY), Int32(srcW), Int32(srcH),
                                                           Int32(pxDx), Int32(pxDy)) != 0 {
                        let pad = 1.0 / scale
                        var strips: [RenderRect] = []
                        if dy < 0 {
                            strips.append(RenderRect(x: bounds.x, y: max(bounds.y, bounds.y + bounds.height + dy - pad),
                                                     width: bounds.width, height: min(bounds.height, -dy + pad)))
                        } else if dy > 0 {
                            strips.append(RenderRect(x: bounds.x, y: bounds.y,
                                                     width: bounds.width, height: min(bounds.height, dy + pad)))
                        }
                        if dx < 0 {
                            strips.append(RenderRect(x: max(bounds.x, bounds.x + bounds.width + dx - pad), y: bounds.y,
                                                     width: min(bounds.width, -dx + pad), height: bounds.height))
                        } else if dx > 0 {
                            strips.append(RenderRect(x: bounds.x, y: bounds.y,
                                                     width: min(bounds.width, dx + pad), height: bounds.height))
                        }
                        areas = strips
                        scrolledLastFrame = (bounds, dx, dy)
                    }
                }
            } else if shown.origin == origin {
                if let scroll = typesetter.scrollUpdate(in: list, from: shown.list, in: bounds, pixelScale: scale, isWhole: Self.isWhole) {
                    let pxDx = Int((scroll.dx * scale).rounded()), pxDy = Int((scroll.dy * scale).rounded())
                    let vx = Int(((scroll.viewport.x - origin.x) * scale).rounded())
                    let vy = Int(((scroll.viewport.y - origin.y) * scale).rounded())
                    let vw = Int((scroll.viewport.width * scale).rounded())
                    let vh = Int((scroll.viewport.height * scale).rounded())
                    let srcX = vx + max(0, -pxDx), srcY = vy + max(0, -pxDy)
                    let srcW = vw - abs(pxDx), srcH = vh - abs(pxDy)
                    if srcW > 0, srcH > 0, skb_back_scroll(context, back, Int32(srcX), Int32(srcY), Int32(srcW), Int32(srcH),
                                                           Int32(pxDx), Int32(pxDy)) != 0 {
                        areas = scroll.dirty
                        scrolledLastFrame = (scroll.viewport, scroll.dx, scroll.dy)
                    }
                }
                if areas == nil {
                    let changes = typesetter.changes(in: list, from: shown.list, in: bounds, pixelScale: scale, isWhole: Self.isWhole)
                    if changes.isEmpty, !reading { return nil }
                    if changes != [bounds] { areas = changes }
                }
            }
        }
        guard skb_back_begin(context, back, Double(scale)) != 0 else { return nil }
        skb_concat(context, 1, 0, 0, 1, -origin.x, -origin.y)
        let base = CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: -origin.x, y: -origin.y)
        let count = skb_save_count(context)
        func start() {
            matrix = base
            matrices = []
            alpha = [1]
            modes = [Self.over]
            effects = []
            layerOffscreen = []
            skb_blend(context, Self.over)
        }
        if let areas, !areas.isEmpty {
            // All the areas at once: what draws in them, when they are a small part of the list.
            start()
            skb_save(context)
            var totalArea = 0.0
            if areas.count == 1 {
                let area = areas[0]
                totalArea = area.width * area.height
                skb_clip_rect(context, Float(area.x), Float(area.y), Float(area.width), Float(area.height), 0)
            } else {
                skb_path_reset(context)
                for area in areas {
                    totalArea += area.width * area.height
                    skb_path_move(context, Float(area.x), Float(area.y))
                    skb_path_line(context, Float(area.x + area.width), Float(area.y))
                    skb_path_line(context, Float(area.x + area.width), Float(area.y + area.height))
                    skb_path_line(context, Float(area.x), Float(area.y + area.height))
                    skb_path_close(context)
                }
                skb_clip(context, 0, 0)
            }
            skb_clear(context)
            draw(totalArea < bounds.width * bounds.height / 2 ? typesetter.part(of: list, in: areas) : list)
            skb_restore_to(context, count)
        } else if areas == nil {
            start()
            skb_clear(context)
            draw(list)
            skb_restore_to(context, count)
        }
        drawnAgain = areas
        self.shown = (list, origin, scale)
        let width = Int(size.width), height = Int(size.height)
        var pixels = reading ? [UInt8](repeating: 0, count: width * height * 4) : []
        let isShown = pixels.withUnsafeMutableBytes {
            skb_back_show(context, back, Unmanaged.passUnretained(layer).toOpaque(), reading ? $0.baseAddress : nil, width * 4)
        }
        endFrame()
        return isShown != 0 && reading ? (pixels, width) : nil
    }

    private var isUniformAxisAligned: Bool {
        matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0 && abs(matrix.a - matrix.d) < 1e-4
    }

    private func draw(_ list: RenderDisplayList) {
        let commands = list.commands
        let size = layer.drawableSize
        var index = 0
        while index < commands.count {
            // A layer goes as far as what is in it, so that it is the same whatever part of the window is drawn.
            if case let .beginLayer(opacity, shadow, nil) = commands[index] {
                let resolvedBounds = typesetter.area(ofScopeAt: index, in: list)
                let bounded = RenderCommand.beginLayer(opacity: opacity, shadow: shadow, bounds: resolvedBounds)
                if opacity == 1, shadow != nil, let effectBounds = resolvedBounds, effectBounds.width > 0, effectBounds.height > 0,
                   isUniformAxisAligned {
                    let end = Self.endOfScope(in: commands, from: index)
                    var sliceCommands = Array(commands[index..<end])
                    sliceCommands[0] = bounded
                    let bucket = EffectBucket(matrix: matrix, bounds: effectBounds, count: sliceCommands.count)
                    if let found = cachedEffects[bucket]?.firstIndex(where: {
                        $0.matrix.a == matrix.a && $0.matrix.b == matrix.b && $0.matrix.c == matrix.c && $0.matrix.d == matrix.d
                            && abs((matrix.tx - $0.matrix.tx) - (matrix.tx - $0.matrix.tx).rounded()) < 0.001
                            && abs((matrix.ty - $0.matrix.ty) - (matrix.ty - $0.matrix.ty).rounded()) < 0.001
                            && $0.commands == sliceCommands
                    }) {
                        cachedEffects[bucket]![found].frame = frame
                        let kept = cachedEffects[bucket]![found]
                        let dx = Float((matrix.tx - kept.matrix.tx).rounded())
                        let dy = Float((matrix.ty - kept.matrix.ty).rounded())
                        skb_image_draw(context, kept.image, kept.x + dx, kept.y + dy, kept.width, kept.height,
                                       Float((alpha.last ?? 1) * opacity))
                        cachedEffectHits += 1
                        index = end
                        continue
                    }
                    nextCache = PendingCache(bucket: bucket, commands: sliceCommands, matrix: matrix)
                    lastApartReason = nil
                    let drawn = run(bounded)
                    nextCache = nil
                    if drawn {
                        index += 1
                        continue
                    }
                    drawApart(commands[index..<end], size: size, reason: lastApartReason ?? Self.apartReason(of: bounded))
                    index = end
                    continue
                }
                lastApartReason = nil
                if run(bounded) {
                    index += 1
                    continue
                }
                let end = Self.end(of: commands, from: index)
                drawApart(commands[index..<end], size: size, reason: lastApartReason ?? Self.apartReason(of: bounded))
                index = end
                continue
            }
            if let effectBounds = Self.cacheableEffectBounds(commands[index], uniformAxisAligned: isUniformAxisAligned) {
                let end = Self.endOfScope(in: commands, from: index)
                let slice = commands[index..<end]
                let bucket = EffectBucket(matrix: matrix, bounds: effectBounds, count: slice.count)
                if let found = cachedEffects[bucket]?.firstIndex(where: {
                    $0.matrix.a == matrix.a && $0.matrix.b == matrix.b && $0.matrix.c == matrix.c && $0.matrix.d == matrix.d
                        && abs((matrix.tx - $0.matrix.tx) - (matrix.tx - $0.matrix.tx).rounded()) < 0.001
                        && abs((matrix.ty - $0.matrix.ty) - (matrix.ty - $0.matrix.ty).rounded()) < 0.001
                        && $0.commands.elementsEqual(slice)
                }) {
                    cachedEffects[bucket]![found].frame = frame
                    let kept = cachedEffects[bucket]![found]
                    let dx = Float((matrix.tx - kept.matrix.tx).rounded())
                    let dy = Float((matrix.ty - kept.matrix.ty).rounded())
                    let layerOpacity: Double = if case let .beginLayer(opacity, _, _) = commands[index] { opacity } else { 1 }
                    skb_image_draw(context, kept.image, kept.x + dx, kept.y + dy, kept.width, kept.height,
                                   Float((alpha.last ?? 1) * layerOpacity))
                    cachedEffectHits += 1
                    index = end
                    continue
                }
                nextCache = PendingCache(bucket: bucket, commands: Array(slice), matrix: matrix)
                lastApartReason = nil
                let drawn = run(commands[index])
                nextCache = nil
                if drawn {
                    index += 1
                    continue
                }
                drawApart(slice, size: size, reason: lastApartReason ?? Self.apartReason(of: commands[index]))
                index = end
                continue
            }
            lastApartReason = nil
            if Self.isDrawn(commands[index]), run(commands[index]) {
                index += 1
                continue
            }
            let end = Self.end(of: commands, from: index)
            drawApart(commands[index..<end], size: size, reason: lastApartReason ?? Self.apartReason(of: commands[index]))
            index = end
        }
    }

    /// Lets go of the textures and the pictures no frame drew for a while: a frame only draws what changed.
    private func endFrame() {
        frame += 1
        guard frame % 60 == 0 else { return }
        for (key, kept) in pictures where frame - kept.frame > 120 {
            skb_image_free(context, kept.texture)
            pictures[key] = nil
        }
        for kept in apart where frame - kept.frame > 120 && kept.image != 0 { skb_image_free(context, kept.image) }
        apart.removeAll { frame - $0.frame > 120 }
        for (bucket, var entries) in cachedEffects {
            for kept in entries where frame - kept.frame > 120 { skb_image_free(context, kept.image) }
            entries.removeAll { frame - $0.frame > 120 }
            cachedEffects[bucket] = entries.isEmpty ? nil : entries
        }
    }

    /// The bounds of `command` when it opens an offscreen effect whose filtered texture can be reused.
    private nonisolated static func cacheableEffectBounds(_ command: borrowing RenderCommand,
                                                          uniformAxisAligned: Bool) -> RenderRect? {
        switch command {
        case let .beginBlur(_, bounds), let .beginColorMatrix(_, bounds):
            return bounds
        case let .beginMask(mask, bounds):
            if mask.commands.count == 1, case .fill(_, .color, _) = mask.commands[0] { return nil }
            return bounds
        case let .beginFilter(filter, bounds):
            switch filter {
            case .alphaThreshold, .color, .distortion, .layer: return bounds
            case let .shadow(_, blend, options): return !options.contains(.inverted) && skia(blend) != nil ? bounds : nil
            }
        case let .beginLayer(opacity, shadow, bounds):
            if uniformAxisAligned, opacity == 1, shadow != nil, let bounds, bounds.width > 0, bounds.height > 0 { return bounds }
            return nil
        default:
            return nil
        }
    }

    /// Where the scope opened at `start` ends (index past its matching close command).
    private nonisolated static func endOfScope(in commands: [RenderCommand], from start: Int) -> Int {
        var depth = 0, index = start
        while index < commands.count {
            if opens(commands[index]) { depth += 1 }
            else if closes(commands[index]) {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return commands.count
    }

    // MARK: What Skia draws

    /// Whether Skia draws `command` itself.
    private nonisolated static func isDrawn(_ command: borrowing RenderCommand) -> Bool {
        switch command {
        case let .fill(_, paint, _), let .stroke(_, paint, _):
            return isDrawn(paint)
        case .text:
            // The text that has more than letters is seen once it is laid out.
            return true
        case .image, .control:
            // All of them; what it is given to draw for symbols and named images, or controls too large to cache, is drawn apart.
            return true
        case .save, .restore, .transform, .clip, .clipAliased, .opacity, .endLayer:
            return true
        case .beginLayer:
            return true
        case let .blend(mode), let .beginBlend(mode):
            return skia(mode) != nil
        case .beginBlur, .endBlur, .beginColorMatrix, .endColorMatrix, .beginMask, .endMask, .beginProjection, .endProjection,
             .clipToMask, .endFilter:
            return true
        case let .beginFilter(filter, _):
            switch filter {
            case .alphaThreshold, .color, .distortion, .layer: return true
            case let .shadow(_, blend, _): return skia(blend) != nil
            }
        default:
            return false
        }
    }

    /// Whether Skia paints `paint` itself: a color, or a gradient CoreGraphics would draw too.
    private nonisolated static func isDrawn(_ paint: borrowing RenderPaint) -> Bool {
        func valid(_ stops: [RenderGradientStop]) -> Bool {
            guard !stops.isEmpty else { return false }
            var previous = -Double.infinity
            for stop in stops {
                let loc = stop.location
                if !loc.isFinite || loc < 0 || loc > 1 || loc < previous { return false }
                previous = loc
            }
            return true
        }
        switch paint {
        case .color: return true
        case let .linearGradient(stops, _, _): return valid(stops)
        case let .radialGradient(stops, _, start, end, heightScale):
            return valid(stops) && start.isFinite && end.isFinite && start >= 0 && end > start && heightScale.isFinite
                && heightScale > 0
        case let .conicGradient(stops, _, angle): return valid(stops) && angle.isFinite
        case .shader: return true
        }
    }

    /// Makes the fills and strokes that follow paint the gradient `paint`, until `skb_shader_clear`.
    private func setShader(_ paint: borrowing RenderPaint) {
        func stops(_ list: [RenderGradientStop], _ set: (UnsafePointer<Float>, UnsafePointer<Float>, Int32) -> Void) {
            stopColors.removeAll(keepingCapacity: true)
            stopLocations.removeAll(keepingCapacity: true)
            if list.count == 1 {
                let c = list[0].color
                let r = Float(c.red), g = Float(c.green), b = Float(c.blue), a = Float(c.alpha)
                stopColors.append(r); stopColors.append(g); stopColors.append(b); stopColors.append(a)
                stopColors.append(r); stopColors.append(g); stopColors.append(b); stopColors.append(a)
                stopLocations.append(0); stopLocations.append(1)
            } else {
                for stop in list {
                    stopColors.append(Float(stop.color.red))
                    stopColors.append(Float(stop.color.green))
                    stopColors.append(Float(stop.color.blue))
                    stopColors.append(Float(stop.color.alpha))
                    stopLocations.append(Float(stop.location))
                }
            }
            let count = Int32(stopLocations.count)
            stopColors.withUnsafeBufferPointer { c in
                stopLocations.withUnsafeBufferPointer { l in set(c.baseAddress!, l.baseAddress!, count) }
            }
        }
        switch paint {
        case let .linearGradient(list, start, end):
            stops(list) { skb_shader_linear(context, Float(start.x), Float(start.y), Float(end.x), Float(end.y), $0, $1, $2) }
        case let .radialGradient(list, center, start, end, heightScale):
            stops(list) {
                skb_shader_radial(context, Float(center.x), Float(center.y), Float(start), Float(end), Float(heightScale), $0, $1, $2)
            }
        case let .conicGradient(list, center, angle):
            stops(list) { skb_shader_conic(context, Float(center.x), Float(center.y), Float(angle), $0, $1, $2) }
        case .color, .shader:
            break
        }
    }

    private nonisolated static func opens(_ command: borrowing RenderCommand) -> Bool {
        switch command {
        case .save, .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter: true
        default: false
        }
    }

    private nonisolated static func closes(_ command: borrowing RenderCommand) -> Bool {
        switch command {
        case .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter: true
        default: false
        }
    }

    /// Where a run of what Skia does not draw, from `start`, ends: whole groups, up to the next thing it draws.
    private nonisolated static func end(of commands: [RenderCommand], from start: Int) -> Int {
        var depth = 0, index = start
        while index < commands.count {
            if closes(commands[index]) {
                if depth == 0 { break }
                depth -= 1
            } else if opens(commands[index]) {
                depth += 1
            }
            index += 1
            if depth == 0, index < commands.count, isDrawn(commands[index]) || closes(commands[index]) { break }
            // A text Skia could not set alone is drawn apart alone.
            if depth == 0, index - start == 1, case .text = commands[index - 1] { break }
        }
        return max(index, start + 1)
    }

    /// Returns the rectangle when `path` is a simple axis-aligned 4-corner rectangle (`RenderPath.rect`).
    private nonisolated static func axisAlignedRect(of path: borrowing RenderPath) -> (x: Float, y: Float, w: Float, h: Float)? {
        guard path.primitive == nil, path.elements.count == 5,
              case let .move(p0) = path.elements[0],
              case let .line(p1) = path.elements[1],
              case let .line(p2) = path.elements[2],
              case let .line(p3) = path.elements[3],
              case .close = path.elements[4] else { return nil }
        if p0.y == p1.y && p1.x == p2.x && p2.y == p3.y && p3.x == p0.x {
            let minX = min(p0.x, p2.x), minY = min(p0.y, p2.y)
            return (Float(minX), Float(minY), Float(abs(p2.x - p0.x)), Float(abs(p2.y - p0.y)))
        }
        if p0.x == p1.x && p1.y == p2.y && p2.x == p3.x && p3.y == p0.y {
            let minX = min(p0.x, p2.x), minY = min(p0.y, p2.y)
            return (Float(minX), Float(minY), Float(abs(p2.x - p0.x)), Float(abs(p2.y - p0.y)))
        }
        return nil
    }

    private func build(_ path: RenderPath) {
        skb_path_reset(context)
        if let primitive = path.primitive {
            switch primitive {
            case let .ellipse(r): skb_path_oval(context, Float(r.x), Float(r.y), Float(r.width), Float(r.height))
            case let .line(a, b):
                skb_path_move(context, Float(a.x), Float(a.y))
                skb_path_line(context, Float(b.x), Float(b.y))
            }
            return
        }
        for element in path.elements {
            switch element {
            case let .move(p): skb_path_move(context, Float(p.x), Float(p.y))
            case let .line(p): skb_path_line(context, Float(p.x), Float(p.y))
            case let .quad(c, p): skb_path_quad(context, Float(c.x), Float(c.y), Float(p.x), Float(p.y))
            case let .cubic(c1, c2, p):
                skb_path_cubic(context, Float(c1.x), Float(c1.y), Float(c2.x), Float(c2.y), Float(p.x), Float(p.y))
            case .close: skb_path_close(context)
            }
        }
    }

    private nonisolated static func cap(_ cap: RenderStroke.LineCap) -> Int32 { cap == .round ? 1 : cap == .square ? 2 : 0 }

    /// Draws `command`; false when it is to be drawn apart.
    private func run(_ command: borrowing RenderCommand) -> Bool {
        let a = alpha.last ?? 1
        switch command {
        case let .fill(path, .color(c), _) where path.primitive != nil:
            guard case let .ellipse(r)? = path.primitive else { return true }
            skb_oval(context, Float(r.x), Float(r.y), Float(r.width), Float(r.height),
                     Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
        case let .stroke(path, .color(c), style) where style.dash.isEmpty && path.primitive != nil:
            switch path.primitive! {
            case let .line(p, q):
                skb_line(context, Float(p.x), Float(p.y), Float(q.x), Float(q.y), Float(style.width), Self.cap(style.lineCap),
                         Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
            case .ellipse:
                build(path)
                skb_stroke(context, Float(style.width), Self.cap(style.lineCap), 0, Float(style.miterLimit), nil, 0, 0,
                           Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
            }
        case let .fill(path, .color(c), rule):
            if let r = Self.axisAlignedRect(of: path) {
                skb_rect(context, r.x, r.y, r.w, r.h, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
            } else {
                build(path)
                skb_fill(context, rule == .evenOdd ? 1 : 0, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
            }
        case let .fill(path, .shader(shader), rule):
            guard let shaders else { return false }
            build(path)
            var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
            guard skb_path_device_bounds(context, 1, &x, &y, &w, &h) != 0 else { return true }
            if let texture = shaders.runOnGPU(shader, as: .fill, source: nil, width: Int(w), height: Int(h),
                                              originX: Int(x), originY: Int(y), transform: matrix, space: drawingSpace,
                                              images: typesetter.image) {
                if skb_shader_mtl(context, Unmanaged.passUnretained(texture).toOpaque(), x, y, w, h, space) != 0 {
                    skb_fill(context, rule == .evenOdd ? 1 : 0, 0, 0, 0, Float(a))
                    skb_shader_clear(context)
                }
            }
        case let .fill(path, paint, rule):
            setShader(paint)
            if let r = Self.axisAlignedRect(of: path) {
                skb_rect(context, r.x, r.y, r.w, r.h, 0, 0, 0, Float(a))
            } else {
                build(path)
                skb_fill(context, rule == .evenOdd ? 1 : 0, 0, 0, 0, Float(a))
            }
            skb_shader_clear(context)
        case let .stroke(path, .shader(shader), style):
            guard let shaders else { return false }
            build(path)
            var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
            let outset = Float(style.width * max(style.miterLimit, 1) + 1)
            guard skb_path_device_bounds(context, outset, &x, &y, &w, &h) != 0 else { return true }
            if let texture = shaders.runOnGPU(shader, as: .fill, source: nil, width: Int(w), height: Int(h),
                                              originX: Int(x), originY: Int(y), transform: matrix, space: drawingSpace,
                                              images: typesetter.image) {
                if skb_shader_mtl(context, Unmanaged.passUnretained(texture).toOpaque(), x, y, w, h, space) != 0 {
                    stroke(style, 0, 0, 0, Float(a))
                    skb_shader_clear(context)
                }
            }
        case let .stroke(path, paint, style) where !Self.isColor(paint):
            build(path)
            setShader(paint)
            stroke(style, 0, 0, 0, Float(a))
            skb_shader_clear(context)
        case let .stroke(path, .color(c), style):
            build(path)
            stroke(style, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
        case let .text(text, rect):
            guard let laid = typesetter.textDrawing(of: text, in: rect, matrix: matrix) else {
                lastApartReason = "text(decorations nil)"
                return false
            }
            let gradients = laid.gradients
            if !gradients.isEmpty {
                for g in gradients {
                    guard Self.isDrawn(g.paint) else {
                        lastApartReason = "text(unsupported gradient)"
                        return false
                    }
                }
            }
            let inlinePictures = laid.inlinePictures
            if !inlinePictures.isEmpty {
                for item in inlinePictures {
                    let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y, width: item.rect.width, height: item.rect.height)
                    guard picture(of: item.image, in: place) != nil else {
                        lastApartReason = "text(unresolved inline image)"
                        return false
                    }
                }
            }
            if let cut = laid.cut {
                skb_save(context)
                skb_clip_rect(context, Float(rect.x), Float(rect.y - 1_000_000), Float(cut), 2_000_000, 1)
            }
            let strips = laid.strips
            let underlines = laid.underlines
            if gradients.isEmpty && strips.isEmpty && underlines.isEmpty && inlinePictures.isEmpty {
                for glyphRun in laid.runs { draw(glyphRun, at: rect, alpha: a) }
                if laid.cut != nil { skb_restore(context) }
                return true
            }
            // Line by line: backgrounds, plain letters, plain/own-colored underlines, inline images, and plain/own-colored strikethroughs.
            var runs = laid.runs.filter { $0.gradient < 0 }[...]
            var under = strips.filter(\.isUnder)[...]
            var over = strips.filter { !$0.isUnder && $0.gradient < 0 }[...]
            var pictures = underlines.filter { $0.gradient < 0 }[...]
            var inlines = inlinePictures.filter { $0.gradient < 0 }[...]
            let last = max(runs.last?.line ?? -1, under.last?.line ?? -1, over.last?.line ?? -1,
                           pictures.last?.line ?? -1, inlines.last?.line ?? -1)
            if last >= 0 {
                for line in 0...last {
                    while let strip = under.first, strip.line == line { fill(strip, at: rect, alpha: a); under.removeFirst() }
                    while let run = runs.first, run.line == line { draw(run, at: rect, alpha: a); runs.removeFirst() }
                    while let underline = pictures.first, underline.line == line {
                        // On the very pixels CoreText drew it for when axis-aligned; smoothed when rotated/transformed.
                        if let texture = texture(of: underline.image) {
                            let place = underline.place
                            let quality: Int32 = (matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0) ? 0 : 2
                            skb_image_draw_part(context, texture, 0, 0, 0, 0, Float(place.x), Float(place.y), Float(place.width),
                                                Float(place.height), Float(a), quality, 1, 0, 0, 0, -1, 0, 0)
                        }
                        pictures.removeFirst()
                    }
                    while let item = inlines.first, item.line == line {
                        let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y,
                                               width: item.rect.width, height: item.rect.height)
                        _ = run(.image(item.image, in: place))
                        inlines.removeFirst()
                    }
                    while let strip = over.first, strip.line == line { fill(strip, at: rect, alpha: a); over.removeFirst() }
                }
            }
            // The letters (and gradient-colored underlines/images/strikethroughs) in black, and the gradient only where they are.
            for fill in gradients {
                let area = fill.area.offsetBy(dx: rect.x, dy: rect.y)
                _ = run(.beginLayer(opacity: a, shadow: nil,
                                    bounds: RenderRect(x: area.minX, y: area.minY, width: area.width, height: area.height)))
                for glyphs in laid.runs where glyphs.gradient == fill.index { draw(glyphs, at: rect, alpha: 1) }
                for underline in underlines where underline.gradient == fill.index {
                    if let texture = texture(of: underline.image) {
                        let place = underline.place
                        let quality: Int32 = (matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0) ? 0 : 2
                        skb_image_draw_part(context, texture, 0, 0, 0, 0, Float(place.x), Float(place.y), Float(place.width),
                                            Float(place.height), 1, quality, 1, 0, 0, 0, -1, 0, 0)
                    }
                }
                for item in inlinePictures where item.gradient == fill.index {
                    let place = RenderRect(x: rect.x + item.rect.x, y: rect.y + item.rect.y,
                                           width: item.rect.width, height: item.rect.height)
                    _ = run(.image(item.image, in: place))
                }
                for strip in strips where !strip.isUnder && strip.gradient == fill.index { self.fill(strip, at: rect, alpha: 1) }
                _ = run(.save)
                _ = run(.transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: rect.x, ty: rect.y)))
                skb_paint_in(context, 1)
                _ = run(.fill(.rect(RenderRect(x: fill.area.minX, y: fill.area.minY, width: fill.area.width, height: fill.area.height)),
                              paint: fill.paint))
                skb_blend(context, modes.last ?? Self.over)
                _ = run(.restore)
                _ = run(.endLayer)
            }
            if laid.cut != nil { skb_restore(context) }
        case let .image(image, rect):
            guard let (picture, place, width, height, isExact, isInDevice) = picture(of: image, in: rect) else {
                lastApartReason = Self.imageApartReason(of: image)
                return false
            }
            if isInDevice {
                // Drawn already for the pixels of the target it falls on, turned as it is.
                skb_image_draw(context, picture, Float(place.x), Float(place.y), Float(place.width), Float(place.height), Float(a))
                return true
            }
            // Symbols drawn for their very pixels are not smoothed again.
            let quality: Int32 = switch image.interpolation {
            case _ where isExact: 0
            case .nearest: 0
            case .low: 1
            case .medium: 2
            case .high: 3
            }
            let tint = image.tint.map(typesetter.resolved)
            func draw(_ source: CGRect?, _ area: RenderRect, tile: CGSize?) {
                skb_image_draw_part(context, picture, Int32(source?.minX ?? 0), Int32(source?.minY ?? 0),
                                    Int32(source?.width ?? 0), Int32(source?.height ?? 0),
                                    Float(area.x), Float(area.y), Float(area.width), Float(area.height), Float(a), quality,
                                    image.isAntialiased ? 1 : 0, Float(tint?.red ?? 0), Float(tint?.green ?? 0),
                                    Float(tint?.blue ?? 0), Float(tint?.alpha ?? -1),
                                    Float(tile?.width ?? 0), Float(tile?.height ?? 0))
            }
            guard let slices = image.slices, !isExact else {
                draw(nil, place, tile: nil)
                return true
            }
            // Cut in nine at whole pixels, as most are: in one go.
            let scaleX = Double(width) / slices.width, scaleY = Double(height) / slices.height
            let edges = [slices.left * scaleX, slices.top * scaleY, slices.right * scaleX, slices.bottom * scaleY]
            if !slices.tiles, slices.width > 0, slices.height > 0, image.isAntialiased,
               edges.allSatisfy({ $0 >= 1 && abs($0 - $0.rounded()) < 0.001 }),
               edges[0] + edges[2] < Double(width), edges[1] + edges[3] < Double(height) {
                let pixels = edges.map { Int32($0.rounded()) }
                skb_image_draw_nine(context, picture, pixels[0], pixels[1], pixels[2], pixels[3], Float(place.x), Float(place.y),
                                    Float(place.width), Float(place.height), Float(a), quality, Float(tint?.red ?? 0),
                                    Float(tint?.green ?? 0), Float(tint?.blue ?? 0), Float(tint?.alpha ?? -1))
                return true
            }
            for part in NativeMacRenderer.parts(width: width, height: height, slices, size: CGSize(width: place.width, height: place.height)) {
                draw(part.source, RenderRect(x: place.x + part.area.minX, y: place.y + part.area.minY,
                                             width: part.area.width, height: part.area.height), tile: part.tile)
            }
        case let .control(control, rect):
            guard rect.width > 0, rect.height > 0 else { return true }
            guard let (native, place, isExact) = typesetter.controlPicture(of: control, in: rect, matrix: matrix),
                  let texture = texture(of: native) else {
                lastApartReason = Self.apartReason(of: command)
                return false
            }
            skb_image_draw_part(context, texture, 0, 0, 0, 0,
                                Float(place.x), Float(place.y), Float(place.width), Float(place.height),
                                Float(a), isExact ? 0 : 2, 1, 0, 0, 0, -1, 0, 0)
        case .save:
            skb_save(context)
            alpha.append(a)
            matrices.append(matrix)
            modes.append(modes.last ?? Self.over)
        case .restore:
            skb_restore(context)
            close()
        case .endLayer:
            if layerOffscreen.popLast() == true {
                endOffscreenEffect()
            } else {
                skb_restore(context)
                close()
            }
        case let .blend(mode):
            guard let mode = Self.skia(mode) else { return false }
            modes[modes.count - 1] = mode
            skb_blend(context, mode)
        case let .beginBlend(mode):
            guard let mode = Self.skia(mode) else { return false }
            skb_save_layer_blend(context, Float(a), mode)
            open()
        case let .beginBlur(radius, bounds):
            // As many pixels as Core Image blurs by, with room for three times as many around.
            let pixels = max(0, radius) * max(hypot(matrix.a, matrix.b), hypot(matrix.c, matrix.d))
            guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                      Float((pixels * 3).rounded(.up)), 1) != 0 else { return false }
            effects.append(OpenEffect(kind: .blur(sigma: Float(pixels)), cache: nextCache))
            open()
        case let .beginColorMatrix(change, bounds):
            guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height), 0, 1) != 0
            else { return false }
            effects.append(OpenEffect(kind: .colorMatrix([change.r, change.g, change.b, change.a].flatMap { $0.map(Float.init) }),
                                      cache: nextCache))
            open()
        case let .clipToMask(mask, bounds):
            // The mask is drawn by itself over its pixels, and what it lets through is the clip.
            guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height), 0, 1) != 0
            else { return false }
            open()
            _ = run(.save)
            _ = run(.transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: bounds.x, ty: bounds.y)))
            draw(mask)
            _ = run(.restore)
            close()
            skb_clip_mask_end(context)
        case let .beginProjection(projection, bounds):
            // Drawn flat, all of it, and then each corner taken where the projection puts it, as CoreGraphics does.
            guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height), 0, 0) != 0
            else { return false }
            effects.append(OpenEffect(kind: .projection(projection, origin: RenderPoint(x: bounds.x, y: bounds.y)), cache: nil))
            open()
        case let .beginMask(mask, bounds) where mask.commands.count == 1:
            guard case let .fill(path, .color(color), rule) = mask.commands[0] else { fallthrough }
            // What one shape lets through is what it covers, as much as it is opaque.
            let opacity = a * color.alpha, mode = modes.last ?? Self.over
            skb_save(context)
            skb_concat(context, 1, 0, 0, 1, bounds.x, bounds.y)
            build(path)
            skb_clip(context, rule == .evenOdd ? 1 : 0, 1)
            skb_concat(context, 1, 0, 0, 1, -bounds.x, -bounds.y)
            let layered = opacity < 1 || mode != Self.over
            if layered { skb_save_layer(context, Float(opacity), 0, 0, 0, 0) }
            effects.append(OpenEffect(kind: .shape(layered: layered), cache: nil))
            open()
        case let .beginMask(mask, bounds):
            guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height), 0, 1) != 0
            else { return false }
            effects.append(OpenEffect(kind: .mask(mask, bounds: bounds), cache: nextCache))
            open()
        case let .beginFilter(filter, bounds):
            let scale = max(hypot(matrix.a, matrix.b), hypot(matrix.c, matrix.d))
            let spread = Float((filter.reach * scale).rounded(.up) + 1)
            switch filter {
            case let .alphaThreshold(min, max, color):
                guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .threshold(low: Float(min), high: Float(max), color: color), cache: nextCache))
                open()
            case let .shadow(shadow, blend, options):
                guard let mode = Self.skia(blend) else { return false }
                let clips: Int32 = options.contains(.inverted) ? 2 : 1
                guard skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, clips) != 0 else { return false }
                let dx = Float(shadow.offset.x * matrix.a + shadow.offset.y * matrix.c)
                let dy = Float(shadow.offset.x * matrix.b + shadow.offset.y * matrix.d)
                let sigma = Float(max(0, shadow.blur / 2) * scale)
                effects.append(OpenEffect(kind: .shadow(dx: dx, dy: dy, sigma: sigma, color: shadow.color, blend: mode,
                                                        options: Int32(options.rawValue), opacity: 1), cache: nextCache))
                open()
            case let .color(shader):
                guard shaders != nil,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .color, bounds: bounds, reach: RenderPoint(x: 0, y: 0)), cache: nextCache))
                open()
            case let .distortion(shader, reach):
                guard shaders != nil,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .distortion, bounds: bounds, reach: reach), cache: nextCache))
                open()
            case let .layer(shader, reach):
                guard shaders != nil,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .layer, bounds: bounds, reach: reach), cache: nextCache))
                open()
            }
        case .endBlur, .endColorMatrix, .endMask, .endProjection, .endFilter:
            endOffscreenEffect()
        case let .transform(t):
            skb_concat(context, t.a, t.b, t.c, t.d, t.tx, t.ty)
            matrix = CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty).concatenating(matrix)
        case let .clip(path, rule):
            if let r = Self.axisAlignedRect(of: path) {
                skb_clip_rect(context, r.x, r.y, r.w, r.h, 1)
            } else {
                build(path)
                skb_clip(context, rule == .evenOdd ? 1 : 0, 1)
            }
        case let .clipAliased(path, rule):
            if let r = Self.axisAlignedRect(of: path) {
                skb_clip_rect(context, r.x, r.y, r.w, r.h, 0)
            } else {
                build(path)
                skb_clip(context, rule == .evenOdd ? 1 : 0, 0)
            }
        case let .opacity(o):
            alpha[alpha.count - 1] = a * o
        case let .beginLayer(opacity, shadow?, bounds):
            if let cache = nextCache, let bounds, bounds.width > 0, bounds.height > 0, isUniformAxisAligned {
                let scale = Double(matrix.a)
                let sigma = Float(max(0, shadow.blur / 2) * scale)
                let dx = Float(shadow.offset.x * scale)
                let dy = Float(shadow.offset.y * scale)
                let spread = Float(((max(0, shadow.blur) * 1.5 + max(abs(shadow.offset.x), abs(shadow.offset.y))) * scale).rounded(.up) + 2)
                if skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                       spread, 1) != 0 {
                    effects.append(OpenEffect(kind: .shadow(dx: dx, dy: dy, sigma: sigma, color: shadow.color,
                                                            blend: Self.over, options: 0, opacity: Float(opacity)), cache: cache))
                    layerOffscreen.append(true)
                    open()
                    return true
                }
            }
            let (x, y, w, h) = layerBounds(bounds)
            // Its blur is a radius of CoreGraphics, twice the deviation of the Gaussian.
            skb_save_layer_shadow(context, Float(opacity), x, y, w, h, Float(shadow.offset.x), Float(shadow.offset.y),
                                  Float(shadow.blur / 2),
                                  Float(shadow.color.red), Float(shadow.color.green), Float(shadow.color.blue),
                                  Float(shadow.color.alpha))
            layerOffscreen.append(false)
            open()
        case let .beginLayer(opacity, nil, bounds):
            let (x, y, w, h) = layerBounds(bounds)
            skb_save_layer(context, Float(opacity), x, y, w, h)
            layerOffscreen.append(false)
            open()
        default:
            return false
        }
        return true
    }

    private func endOffscreenEffect() {
        guard let opened = effects.popLast() else { return }
        let effect = opened.kind
        if case let .shape(layered) = effect {
            if layered { skb_restore(context) }
            skb_restore(context)
            close()
            return
        }
        if case let .mask(mask, bounds) = effect {
            // What is drawn stays as much as the mask is opaque, in the coordinates of its bounds.
            skb_mask_begin(context)
            _ = run(.save)
            _ = run(.transform(RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: bounds.x, ty: bounds.y)))
            draw(mask)
            _ = run(.restore)
            skb_restore(context)
        }
        close()
        let mode = modes.last ?? Self.over
        let outerAlpha = Float(alpha.last ?? 1)
        var outX: Float = 0, outY: Float = 0, outW: Float = 0, outH: Float = 0
        let keptID: Int32
        switch effect {
        case let .blur(sigma):
            keptID = opened.cache != nil
                ? skb_offscreen_end_keep(context, sigma, nil, outerAlpha, mode, &outX, &outY, &outW, &outH)
                : { skb_offscreen_end(context, sigma, nil, outerAlpha, mode); return 0 }()
        case let .colorMatrix(rows):
            keptID = rows.withUnsafeBufferPointer { buffer in
                if opened.cache != nil {
                    return skb_offscreen_end_keep(context, 0, buffer.baseAddress, outerAlpha, mode, &outX, &outY, &outW, &outH)
                }
                skb_offscreen_end(context, 0, buffer.baseAddress, outerAlpha, mode)
                return 0
            }
        case .mask, .shape:
            keptID = opened.cache != nil
                ? skb_offscreen_end_keep(context, 0, nil, outerAlpha, mode, &outX, &outY, &outW, &outH)
                : { skb_offscreen_end(context, 0, nil, outerAlpha, mode); return 0 }()
        case let .projection(p, origin):
            let t = p.affine
            [t.a, t.b, t.c, t.d, t.tx, t.ty].withUnsafeBufferPointer {
                skb_offscreen_end_projected(context, $0.baseAddress, p.xPerspective, p.yPerspective, p.depth, origin.x, origin.y,
                                            outerAlpha, mode)
            }
            keptID = 0
        case let .threshold(low, high, c):
            keptID = opened.cache != nil
                ? skb_offscreen_end_threshold_keep(context, low, high, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha),
                                                   outerAlpha, mode, &outX, &outY, &outW, &outH)
                : { skb_offscreen_end_threshold(context, low, high, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha),
                                                outerAlpha, mode); return 0 }()
        case let .shadow(dx, dy, sigma, c, blend, options, layerOpacity):
            let drawAlpha = outerAlpha * layerOpacity
            keptID = opened.cache != nil
                ? skb_offscreen_end_shadow_keep(context, dx, dy, sigma, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha),
                                                blend, options, drawAlpha, mode, &outX, &outY, &outW, &outH)
                : { skb_offscreen_end_shadow(context, dx, dy, sigma, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha),
                                             blend, options, drawAlpha, mode); return 0 }()
        case let .shader(shader, use, bounds, reach):
            var ox: Int32 = 0, oy: Int32 = 0, ow: Int32 = 0, oh: Int32 = 0
            var result: (any MTLTexture)?
            if let shaders, let raw = skb_offscreen_texture(context, &ox, &oy, &ow, &oh) {
                let source = Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? any MTLTexture
                result = shaders.runOnGPU(shader, as: use, source: source, width: Int(ow), height: Int(oh),
                                          originX: Int(ox), originY: Int(oy), transform: matrix, space: drawingSpace,
                                          images: typesetter.image)
            }
            let rx = abs(reach.x), ry = abs(reach.y)
            let ptr = result.map { Unmanaged.passUnretained($0).toOpaque() }
            keptID = opened.cache != nil
                ? skb_offscreen_end_mtl_keep(context, ptr, space, use == .color ? 1 : 0,
                                             Float(bounds.x - rx), Float(bounds.y - ry),
                                             Float(bounds.width + 2 * rx), Float(bounds.height + 2 * ry),
                                             outerAlpha, mode, &outX, &outY, &outW, &outH)
                : { skb_offscreen_end_mtl(context, ptr, space, use == .color ? 1 : 0,
                                          Float(bounds.x - rx), Float(bounds.y - ry),
                                          Float(bounds.width + 2 * rx), Float(bounds.height + 2 * ry),
                                          outerAlpha, mode); return 0 }()
        }
        if keptID != 0, let cache = opened.cache {
            cachedEffects[cache.bucket, default: []].append(
                KeptEffect(commands: cache.commands, matrix: cache.matrix, image: keptID,
                           x: outX, y: outY, width: outW, height: outH, frame: frame)
            )
        }
    }

    /// Opens a group drawn apart and mixed as a whole: inside, drawings are opaque as they are, and mix over what is behind.
    private func open() {
        alpha.append(1)
        matrices.append(matrix)
        modes.append(Self.over)
        skb_blend(context, Self.over)
    }

    /// Closes the last group, and mixes again as it did before.
    private func close() {
        if alpha.count > 1 { alpha.removeLast() }
        if let last = matrices.popLast() { matrix = last }
        if modes.count > 1 { modes.removeLast() }
        skb_blend(context, modes.last ?? Self.over)
    }

    /// How Skia numbers `mode`, with plus darker, which it does not have, as 100.
    private nonisolated static func skia(_ mode: RenderBlendMode) -> Int32? {
        switch mode {
        case .clear: 0
        case .copy: 1
        case .normal: 3
        case .destinationOver: 4
        case .sourceIn: 5
        case .destinationIn: 6
        case .sourceOut: 7
        case .destinationOut: 8
        case .sourceAtop: 9
        case .destinationAtop: 10
        case .xor: 11
        case .plusLighter: 12
        case .screen: 14
        case .overlay: 15
        case .darken: 16
        case .lighten: 17
        case .colorDodge: 18
        case .colorBurn: 19
        case .hardLight: 20
        case .softLight: 21
        case .difference: 22
        case .exclusion: 23
        case .multiply: 24
        case .hue: 25
        case .saturation: 26
        case .color: 27
        case .luminosity: 28
        case .plusDarker: 100
        }
    }

    /// Draws the glyphs of a run of a text in `rect`.
    private func draw(_ run: RenderTextLayout.GlyphRun, at rect: RenderRect, alpha: Double) {
        let key = ObjectIdentifier(run.font)
        let font: Int32
        if let kept = fonts[key] { font = kept.id } else {
            if fonts.count > 4096 { fonts.removeAll() }
            font = skb_font(context, Unmanaged.passUnretained(run.font).toOpaque())
            fonts[key] = (run.font, font)
        }
        let (r, g, b, a) = run.rgba
        // CoreGraphics takes a baseline down to a whole pixel, where Skia takes it to the nearest one.
        var y = rect.y
        if let first = run.positions.first, matrix.b == 0, matrix.c == 0, matrix.d > 0 {
            let device = matrix.d * (rect.y + first.y) + matrix.ty
            y += ((device - 0.001).rounded(.up) - device) / matrix.d
        }
        run.glyphs.withUnsafeBufferPointer { glyphs in
            run.positions.withUnsafeBytes { places in
                skb_glyphs(context, font, glyphs.baseAddress, places.baseAddress?.assumingMemoryBound(to: Double.self),
                           Int32(glyphs.count), Float(rect.x), Float(y), r, g, b, a * Float(alpha))
            }
        }
    }

    private func fill(_ strip: RenderTextLayout.Strip, at rect: RenderRect, alpha: Double) {
        let place = strip.rect.offsetBy(dx: rect.x, dy: rect.y)
        let (r, g, b, a) = strip.rgba
        skb_rect(context, Float(place.minX), Float(place.minY), Float(place.width), Float(place.height), r, g, b, a * Float(alpha))
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// The space of the bitmaps CoreGraphics draws for it, the one it draws in.
    private var drawingSpace: CGColorSpace { space == 1 ? Self.displayP3 : Self.sRGB }

    /// The texture of the picture of `image` drawn in `rect`, put on the GPU the first time, where it goes, and its size.
    private func picture(of image: RenderImage, in rect: RenderRect)
        -> (texture: Int32, place: RenderRect, width: Int, height: Int, isExact: Bool, isInDevice: Bool)? {
        guard let (native, place, isExact, isInDevice) = typesetter.picture(of: image, in: rect, matrix: matrix) else { return nil }
        let width = native.width, height = native.height
        guard let texture = texture(of: native) else { return nil }
        return (texture, place, width, height, isExact, isInDevice)
    }

    /// The texture of `native`, put on the GPU the first time.
    private func texture(of native: CGImage) -> Int32? {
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
        let texture = skb_picture_make(context, data, Int32(width), Int32(height), width * 4, space)
        guard texture != 0 else { return nil }
        pictures[key] = (native, texture, frame)
        return texture
    }

    /// The rectangle a layer goes as far as, with a pixel around for the smoothed edges; zeros when it has none.
    private func layerBounds(_ bounds: RenderRect?) -> (Float, Float, Float, Float) {
        guard let bounds, bounds.width > 0, bounds.height > 0 else { return (0, 0, 0, 0) }
        let pixel = 1 / max(hypot(matrix.a, matrix.b), hypot(matrix.c, matrix.d), 0.01)
        return (Float(bounds.x - pixel), Float(bounds.y - pixel), Float(bounds.width + 2 * pixel), Float(bounds.height + 2 * pixel))
    }

    private nonisolated static func isColor(_ paint: borrowing RenderPaint) -> Bool {
        switch paint {
        case .color: true
        default: false
        }
    }

    /// Strokes the path that is built in `style`, with the color or the shader that is set.
    private func stroke(_ style: RenderStroke, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
        let join: Int32 = style.lineJoin == .round ? 1 : style.lineJoin == .bevel ? 2 : 0
        if style.dash.isEmpty {
            skb_stroke(context, Float(style.width), Self.cap(style.lineCap), join, Float(style.miterLimit), nil, 0, 0, r, g, b, a)
            return
        }
        let dash = style.dash.map(Float.init)
        dash.withUnsafeBufferPointer { d in
            skb_stroke(context, Float(style.width), Self.cap(style.lineCap), join, Float(style.miterLimit), d.baseAddress,
                       Int32(d.count), Float(style.dashPhase), r, g, b, a)
        }
    }

    // MARK: What CoreGraphics draws apart

    private nonisolated static func imageApartReason(of image: RenderImage) -> String {
        switch image.source {
        case .systemSymbol: return "image(systemSymbol unresolved)"
        case .named: return "image(named unresolved)"
        case .encoded: return "image(encoded unresolved)"
        case .file: return "image(file unresolved)"
        case .bitmap: return "image(bitmap unresolved)"
        }
    }

    private nonisolated static func apartReason(of command: borrowing RenderCommand) -> String {
        switch command {
        case let .fill(_, paint, _):
            if case .shader = paint { return "fill(shader)" }
            return "fill(invalid gradient)"
        case let .stroke(_, paint, _):
            if case .shader = paint { return "stroke(shader)" }
            return "stroke(invalid gradient)"
        case let .control(control, _):
            return "control(\(control.kind))"
        case let .beginFilter(filter, _):
            switch filter {
            case .color: return "filter(color shader)"
            case .distortion: return "filter(distortion shader)"
            case .layer: return "filter(layer shader)"
            case .alphaThreshold: return "filter(alphaThreshold offscreen)"
            case .shadow: return "filter(shadow)"
            }
        case let .blend(mode): return "blend(\(mode))"
        case let .beginBlend(mode): return "beginBlend(\(mode))"
        case .beginBlur: return "beginBlur(offscreen)"
        case .beginColorMatrix: return "beginColorMatrix(offscreen)"
        case .beginMask: return "beginMask(offscreen)"
        case .clipToMask: return "clipToMask(offscreen)"
        case .beginProjection: return "beginProjection(offscreen)"
        case .text: return "text(other)"
        case let .image(img, _): return imageApartReason(of: img)
        default: return "other(\(command))"
        }
    }

    private func drawApart(_ commands: ArraySlice<RenderCommand>, size: CGSize, reason: String) {
        apartBreakdown[reason, default: 0] += 1
        if Self.tracksApart { Self.recordedApart[reason, default: 0] += 1 }
        let a = Float(alpha.last ?? 1)
        if let index = apart.firstIndex(where: { $0.commands.count == commands.count && $0.matrix == matrix && $0.commands == commands }) {
            apart[index].frame = frame
            let kept = apart[index]
            if kept.image != 0 { skb_image_draw(context, kept.image, kept.x, kept.y, kept.width, kept.height, a) }
            return
        }
        let width = Int(size.width), height = Int(size.height)
        var kept = Apart(commands: commands, matrix: matrix, frame: frame)
        defer { apart.append(kept) }
        guard width > 0, height > 0,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: drawingSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = bitmap.data else { return }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: 1, y: -1)
        bitmap.concatenate(matrix)
        let outer = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
        try? drawingApart().render(RenderDisplayList(commands: Array(commands)), in: bitmap)
        NSGraphicsContext.current = outer
        // Only the part that has something becomes a texture.
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = pixels + y * width * 4
            for x in 0..<width where row[x * 4 + 3] != 0 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return }
        let w = maxX - minX + 1, h = maxY - minY + 1
        kept.image = skb_image_make(context, pixels + (minY * width + minX) * 4, Int32(w), Int32(h), width * 4, space)
        (kept.x, kept.y, kept.width, kept.height) = (Float(minX), Float(minY), Float(w), Float(h))
        skb_image_draw(context, kept.image, kept.x, kept.y, kept.width, kept.height, a)
    }
}
#endif
