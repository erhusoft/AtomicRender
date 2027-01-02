#if canImport(CSkia)
import CSkia
import Foundation

/// How a GPU shader filter uses its offscreen input texture.
enum SkiaShaderUse {
    case color
    case distortion
    case layer
}

/// Platform-decoded image texture ready to be drawn by `SkiaRendererCore`.
struct SkiaResolvedImage {
    let texture: Int32
    let place: RenderRect
    let width: Int
    let height: Int
    let isExact: Bool
    let isInDevice: Bool
    let tint: RenderColor?
}

/// Process-wide `drawApart` breakdown recorder when `ATOMIC_SKIA_APART=1` is set.
@MainActor enum SkiaApartRecorder {
    static let isEnabled = ProcessInfo.processInfo.environment["ATOMIC_SKIA_APART"] == "1"
    private static var recorded: [String: Int] = [:]

    static func record(_ reason: String) {
        if isEnabled { recorded[reason, default: 0] += 1 }
    }

    static func report() -> [(reason: String, count: Int)] {
        recorded.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { (reason: $0.key, count: $0.value) }
    }
}

/// Platform adapter supplying GPU context, text/control/image/shader hooks, and CPU fallback rasterization to `SkiaRendererCore`.
@MainActor protocol SkiaPlatformHost: AnyObject {
    var context: OpaquePointer { get }
    var supportsShaders: Bool { get }
    func spaceChanged(to space: Int32)
    func textExtent(of text: RenderText, in rect: RenderRect) -> RenderRect
    func drawText(_ text: RenderText, in rect: RenderRect, core: SkiaRendererCore) -> Bool
    func drawControl(_ control: RenderControl, in rect: RenderRect, core: SkiaRendererCore) -> Bool
    func resolveImage(_ image: RenderImage, in rect: RenderRect, matrix: RenderTransform, scale: Double, frame: Int) -> SkiaResolvedImage?
    func runFillShader(_ shader: RenderShader, outset: Float, matrix: RenderTransform, space: Int32, draw: () -> Void) -> Bool
    func finishShaderFilter(
        _ shader: RenderShader, use: SkiaShaderUse, bounds: RenderRect, reach: RenderPoint,
        matrix: RenderTransform, space: Int32, outerAlpha: Float, mode: Int32, keep: Bool,
        outX: inout Float, outY: inout Float, outW: inout Float, outH: inout Float
    ) -> Int32
    /// Rasterizes `commands` with `matrix` (full device transform) into premultiplied RGBA8 pixels of size `width * height * 4`.
    func rasterizeApart(
        _ commands: ArraySlice<RenderCommand>, width: Int, height: Int,
        matrix: RenderTransform, scale: Double, space: Int32
    ) -> [UInt8]?
    func pruneTextures(currentFrame: Int)
    func clearTextures()
}

/// Portable Skia display-list execution engine shared across macOS (Metal) and Windows (Direct3D 12).
/// Handles traversal, incremental dirty rects (`RenderChanges`), GPU scroll blits, effect texture caching,
/// apart fallback caching, paths, gradients, blend modes, filters, masks, images, and layers.
@MainActor final class SkiaRendererCore {
    let host: any SkiaPlatformHost
    let context: OpaquePointer
    private let supportsShaders: Bool

    /// The opacity and the transform of each open group, the last one being the current.
    var alpha: [Double] = [1]
    private var matrices: [RenderTransform] = []
    var matrix = RenderTransform()
    /// How what is drawn mixes with what is behind it in each open group, as Skia numbers it.
    var modes: [Int32] = [over]
    static let over: Int32 = 3

    /// What is done with what is drawn in each surface of its own that is open, when it is put back.
    private enum Effect {
        case blur(sigma: Float)
        case colorMatrix([Float])
        case projection(RenderProjection, origin: RenderPoint)
        case threshold(low: Float, high: Float, color: RenderColor)
        case shadow(dx: Float, dy: Float, sigma: Float, color: RenderColor, blend: Int32, options: Int32, opacity: Float)
        case shader(RenderShader, use: SkiaShaderUse, bounds: RenderRect, reach: RenderPoint)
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
        init(matrix: RenderTransform, bounds: RenderRect, count: Int) {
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
        let matrix: RenderTransform
    }

    private struct KeptEffect {
        let commands: [RenderCommand]
        let matrix: RenderTransform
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
        let matrix: RenderTransform
        var image: Int32 = 0
        var x: Float = 0, y: Float = 0, width: Float = 0, height: Float = 0
        /// The last frame that drew it.
        var frame: Int
    }

    private var apart: [Apart] = []
    /// How many runs of commands the platform draws apart, kept.
    var drawnApart: Int { apart.count }
    /// Counts of `drawApart` invocations by command kind and reason.
    private(set) var apartBreakdown: [String: Int] = [:]
    var lastApartReason: String?

    /// Reusable gradient stop buffers to avoid heap allocations per gradient command.
    private var stopColors: [Float] = []
    private var stopLocations: [Float] = []

    private(set) var frame = 0
    /// The space it draws in: 0 sRGB, 1 Display P3.
    private(set) var space: Int32 = 0
    /// What keeps the frames, and its size in pixels.
    private(set) var back: Int32 = 0
    private(set) var backWidth: Int = 0
    private(set) var backHeight: Int = 0
    private var currentScale: Double = 1
    /// The last list shown, with where it was.
    private var shown: (list: RenderDisplayList, origin: RenderPoint, scale: Double)?
    /// The parts of the last frame that were drawn again, in the coordinates of the list; all of it when nil.
    private(set) var drawnAgain: [RenderRect]?
    /// The scroll blit performed on the last frame, if any.
    private(set) var scrolledLastFrame: (viewport: RenderRect, dx: Double, dy: Double)?

    init(host: any SkiaPlatformHost) {
        self.host = host
        self.context = host.context
        self.supportsShaders = host.supportsShaders
    }

    isolated deinit {
        if back != 0 { skb_back_free(context, back) }
        for kept in apart where kept.image != 0 { skb_image_free(context, kept.image) }
        for entries in cachedEffects.values { for kept in entries { skb_image_free(context, kept.image) } }
        host.clearTextures()
    }

    /// Has the next frame drawn whole, and what was drawn apart drawn again: the same things look different.
    func drawAllAgain() {
        shown = nil
        for kept in apart where kept.image != 0 { skb_image_free(context, kept.image) }
        apart = []
        for entries in cachedEffects.values { for kept in entries { skb_image_free(context, kept.image) } }
        cachedEffects = [:]
        host.clearTextures()
    }

    /// What is drawn whole or not at all when part of a frame is drawn again: what the platform draws apart. Skia draws a
    /// shadow, or a conic gradient, in part as it draws it whole.
    nonisolated static func isWhole(_ command: RenderCommand) -> Bool {
        switch command {
        case .beginLayer: false
        case .fill(_, .conicGradient, _), .stroke(_, .conicGradient, _): false
        default: command.isIndivisible
        }
    }

    /// Renders `list` into the persistent GPU `back` surface, performing incremental dirty-rect updates or GPU scroll blits
    /// when possible. Returns `false` if nothing changed and `forceReturn` is `false` (or if the back surface cannot be created).
    func renderToBack(
        _ list: RenderDisplayList,
        origin: RenderPoint,
        width: Double,
        height: Double,
        scale: Double,
        space: Int32,
        forceReturn: Bool
    ) -> Bool {
        if space != self.space {
            self.space = space
            host.spaceChanged(to: space)
            drawAllAgain()
            if back != 0 { skb_back_free(context, back) }
            back = 0
        }
        let pixelWidth = Int((width * scale).rounded())
        let pixelHeight = Int((height * scale).rounded())
        guard pixelWidth > 0, pixelHeight > 0 else { return false }
        if back == 0 || backWidth != pixelWidth || backHeight != pixelHeight {
            if back != 0 { skb_back_free(context, back) }
            back = skb_back_make(context, Int32(pixelWidth), Int32(pixelHeight), space)
            backWidth = pixelWidth
            backHeight = pixelHeight
            shown = nil
        }
        guard back != 0 else { return false }
        currentScale = scale

        let bounds = RenderRect(x: origin.x, y: origin.y, width: width, height: height)
        let isAligned = [origin.x, origin.y, width, height].allSatisfy { ($0 * scale).rounded() == $0 * scale }
        var areas: [RenderRect]?
        scrolledLastFrame = nil
        let extent: RenderTextExtent = { [host] text, rect in host.textExtent(of: text, in: rect) }
        if let shown, isAligned, shown.scale == scale {
            if shown.origin != origin, list == shown.list {
                // Whole-viewport origin shift by integer device pixels: blit the overlap and repaint only the exposed strip(s).
                let dx = shown.origin.x - origin.x, dy = shown.origin.y - origin.y
                let pxDx = Int((dx * scale).rounded()), pxDy = Int((dy * scale).rounded())
                if (pxDx != 0 || pxDy != 0),
                   abs(dx * scale - Double(pxDx)) < 1e-3, abs(dy * scale - Double(pxDy)) < 1e-3,
                   abs(dx) < bounds.width * 0.6, abs(dy) < bounds.height * 0.6 {
                    let srcX = max(0, -pxDx), srcY = max(0, -pxDy)
                    let srcW = pixelWidth - abs(pxDx), srcH = pixelHeight - abs(pxDy)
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
                if let scroll = list.scrollUpdate(from: shown.list, in: bounds, pixelScale: scale, extent: extent,
                                                  isWhole: { SkiaRendererCore.isWhole($0) }) {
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
                    let changes = list.changes(from: shown.list, in: bounds, pixelScale: scale, extent: extent,
                                               isWhole: { SkiaRendererCore.isWhole($0) })
                    if changes.isEmpty, !forceReturn { return false }
                    if changes != [bounds] { areas = changes }
                }
            }
        }

        guard skb_back_begin(context, back, scale) != 0 else { return false }
        skb_concat(context, 1, 0, 0, 1, -origin.x, -origin.y)
        let base = RenderTransform(a: scale, b: 0, c: 0, d: scale, tx: -origin.x * scale, ty: -origin.y * scale)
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
            draw(totalArea < bounds.width * bounds.height / 2 ? list.part(in: areas, extent: extent) : list)
            skb_restore_to(context, count)
        } else if areas == nil {
            start()
            skb_clear(context)
            draw(list)
            skb_restore_to(context, count)
        }
        drawnAgain = areas
        self.shown = (list, origin, scale)
        return true
    }

    /// Lets go of the textures and the pictures no frame drew for a while: a frame only draws what changed.
    func endFrame() {
        frame += 1
        guard frame % 60 == 0 else { return }
        host.pruneTextures(currentFrame: frame)
        for kept in apart where frame - kept.frame > 120 && kept.image != 0 { skb_image_free(context, kept.image) }
        apart.removeAll { frame - $0.frame > 120 }
        for (bucket, var entries) in cachedEffects {
            for kept in entries where frame - kept.frame > 120 { skb_image_free(context, kept.image) }
            entries.removeAll { frame - $0.frame > 120 }
            cachedEffects[bucket] = entries.isEmpty ? nil : entries
        }
    }

    var isUniformAxisAligned: Bool {
        matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0 && abs(matrix.a - matrix.d) < 1e-4
    }

    private func draw(_ list: RenderDisplayList) {
        let commands = list.commands
        let extent: RenderTextExtent = { [host] text, rect in host.textExtent(of: text, in: rect) }
        var index = 0
        while index < commands.count {
            // A layer goes as far as what is in it, so that it is the same whatever part of the window is drawn.
            if case let .beginLayer(opacity, shadow, nil) = commands[index] {
                let resolvedBounds = list.area(inScopeAt: index, extent: extent)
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
                    drawApart(commands[index..<end], reason: lastApartReason ?? Self.apartReason(of: bounded))
                    index = end
                    continue
                }
                lastApartReason = nil
                if run(bounded) {
                    index += 1
                    continue
                }
                let end = Self.end(of: commands, from: index)
                drawApart(commands[index..<end], reason: lastApartReason ?? Self.apartReason(of: bounded))
                index = end
                continue
            }
            if let effectBounds = Self.cacheableEffectBounds(commands[index], uniformAxisAligned: isUniformAxisAligned,
                                                             supportsShaders: supportsShaders) {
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
                drawApart(slice, reason: lastApartReason ?? Self.apartReason(of: commands[index]))
                index = end
                continue
            }
            lastApartReason = nil
            if Self.isDrawn(commands[index]), run(commands[index]) {
                index += 1
                continue
            }
            let end = Self.end(of: commands, from: index)
            drawApart(commands[index..<end], reason: lastApartReason ?? Self.apartReason(of: commands[index]))
            index = end
        }
    }

    /// The bounds of `command` when it opens an offscreen effect whose filtered texture can be reused.
    private nonisolated static func cacheableEffectBounds(_ command: borrowing RenderCommand,
                                                          uniformAxisAligned: Bool,
                                                          supportsShaders: Bool) -> RenderRect? {
        switch command {
        case let .beginBlur(_, bounds), let .beginColorMatrix(_, bounds):
            return bounds
        case let .beginMask(mask, bounds):
            if mask.commands.count == 1, case .fill(_, .color, _) = mask.commands[0] { return nil }
            return bounds
        case let .beginFilter(filter, bounds):
            switch filter {
            case .alphaThreshold: return bounds
            case .color, .distortion, .layer: return supportsShaders ? bounds : nil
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
    nonisolated static func isDrawn(_ command: borrowing RenderCommand) -> Bool {
        switch command {
        case let .fill(_, paint, _), let .stroke(_, paint, _):
            return isDrawn(paint)
        case .text, .image, .control:
            return true
        case .save, .restore, .transform, .clip, .clipAliased, .opacity, .endLayer, .beginLayer:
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

    /// Whether Skia paints `paint` itself: a color, or a valid gradient / shader.
    nonisolated static func isDrawn(_ paint: borrowing RenderPaint) -> Bool {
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

    /// Portable 9-slice / tiled image parts matching `NativeMacRenderer.parts`.
    private struct SlicePart {
        let sourceX: Int32, sourceY: Int32, sourceW: Int32, sourceH: Int32
        let area: RenderRect
        let tileW: Double, tileH: Double
    }

    private nonisolated static func sliceParts(width: Int, height: Int, _ slices: RenderImage.Slices,
                                             destWidth: Double, destHeight: Double) -> [SlicePart] {
        guard slices.width > 0, slices.height > 0 else { return [] }
        func spans(_ first: Double, _ last: Double, natural: Double, length: Double) -> [(from: ClosedRange<Double>, to: ClosedRange<Double>)] {
            let start = min(max(first, 0), natural), end = max(natural - max(last, 0), start)
            let edges = start + natural - end
            let scale = edges > length && edges > 0 ? length / edges : 1
            let low = start * scale, high = max(length - (natural - end) * scale, low)
            return [(0...start, 0...low), (start...end, low...high), (end...natural, high...length)]
        }
        let columns = spans(slices.left, slices.right, natural: slices.width, length: destWidth)
        let rows = spans(slices.top, slices.bottom, natural: slices.height, length: destHeight)
        let scaleX = Double(width) / slices.width, scaleY = Double(height) / slices.height
        var parts: [SlicePart] = []
        for row in rows {
            for column in columns {
                let cutX = column.from.lowerBound * scaleX, cutY = row.from.lowerBound * scaleY
                let cutW = (column.from.upperBound - column.from.lowerBound) * scaleX
                let cutH = (row.from.upperBound - row.from.lowerBound) * scaleY
                let w = column.to.upperBound - column.to.lowerBound, h = row.to.upperBound - row.to.lowerBound
                guard cutW > 0, cutH > 0, w > 0, h > 0 else { continue }
                let sx0 = max(0, Int(floor(cutX))), sy0 = max(0, Int(floor(cutY)))
                let sx1 = min(width, Int(ceil(cutX + cutW))), sy1 = min(height, Int(ceil(cutY + cutH)))
                guard sx1 > sx0, sy1 > sy0 else { continue }
                parts.append(SlicePart(
                    sourceX: Int32(sx0), sourceY: Int32(sy0), sourceW: Int32(sx1 - sx0), sourceH: Int32(sy1 - sy0),
                    area: RenderRect(x: column.to.lowerBound, y: row.to.lowerBound, width: w, height: h),
                    tileW: slices.tiles ? (column.from.upperBound - column.from.lowerBound) : 0,
                    tileH: slices.tiles ? (row.from.upperBound - row.from.lowerBound) : 0
                ))
            }
        }
        return parts
    }

    /// Draws `command`; false when it is to be drawn apart.
    func run(_ command: borrowing RenderCommand) -> Bool {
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
            guard supportsShaders else { return false }
            build(path)
            return host.runFillShader(shader, outset: 1, matrix: matrix, space: space) {
                skb_fill(context, rule == .evenOdd ? 1 : 0, 0, 0, 0, Float(a))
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
            guard supportsShaders else { return false }
            build(path)
            let outset = Float(style.width * max(style.miterLimit, 1) + 1)
            return host.runFillShader(shader, outset: outset, matrix: matrix, space: space) {
                stroke(style, 0, 0, 0, Float(a))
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
            return host.drawText(text, in: rect, core: self)
        case let .image(image, rect):
            guard let resolved = host.resolveImage(image, in: rect, matrix: matrix, scale: currentScale, frame: frame) else {
                lastApartReason = Self.imageApartReason(of: image)
                return false
            }
            let place = resolved.place
            if resolved.isInDevice {
                skb_image_draw(context, resolved.texture, Float(place.x), Float(place.y), Float(place.width), Float(place.height), Float(a))
                return true
            }
            let quality: Int32 = switch image.interpolation {
            case _ where resolved.isExact: 0
            case .nearest: 0
            case .low: 1
            case .medium: 2
            case .high: 3
            }
            let tint = resolved.tint
            func drawPart(_ sx: Int32, _ sy: Int32, _ sw: Int32, _ sh: Int32, _ area: RenderRect, tileW: Double, tileH: Double) {
                skb_image_draw_part(context, resolved.texture, sx, sy, sw, sh,
                                    Float(area.x), Float(area.y), Float(area.width), Float(area.height), Float(a), quality,
                                    image.isAntialiased ? 1 : 0, Float(tint?.red ?? 0), Float(tint?.green ?? 0),
                                    Float(tint?.blue ?? 0), Float(tint?.alpha ?? -1),
                                    Float(tileW), Float(tileH))
            }
            guard let slices = image.slices, !resolved.isExact else {
                drawPart(0, 0, 0, 0, place, tileW: 0, tileH: 0)
                return true
            }
            // Cut in nine at whole pixels, as most are: in one go.
            let scaleX = Double(resolved.width) / slices.width, scaleY = Double(resolved.height) / slices.height
            let edges = [slices.left * scaleX, slices.top * scaleY, slices.right * scaleX, slices.bottom * scaleY]
            if !slices.tiles, slices.width > 0, slices.height > 0, image.isAntialiased,
               edges.allSatisfy({ $0 >= 1 && abs($0 - $0.rounded()) < 0.001 }),
               edges[0] + edges[2] < Double(resolved.width), edges[1] + edges[3] < Double(resolved.height) {
                let pixels = edges.map { Int32($0.rounded()) }
                skb_image_draw_nine(context, resolved.texture, pixels[0], pixels[1], pixels[2], pixels[3],
                                    Float(place.x), Float(place.y), Float(place.width), Float(place.height),
                                    Float(a), quality, Float(tint?.red ?? 0),
                                    Float(tint?.green ?? 0), Float(tint?.blue ?? 0), Float(tint?.alpha ?? -1))
                return true
            }
            for part in Self.sliceParts(width: resolved.width, height: resolved.height, slices,
                                        destWidth: place.width, destHeight: place.height) {
                drawPart(part.sourceX, part.sourceY, part.sourceW, part.sourceH,
                         RenderRect(x: place.x + part.area.x, y: place.y + part.area.y,
                                    width: part.area.width, height: part.area.height),
                         tileW: part.tileW, tileH: part.tileH)
            }
        case let .control(control, rect):
            guard rect.width > 0, rect.height > 0 else { return true }
            if host.drawControl(control, in: rect, core: self) { return true }
            lastApartReason = Self.apartReason(of: command)
            return false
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
                guard supportsShaders,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .color, bounds: bounds, reach: RenderPoint(x: 0, y: 0)), cache: nextCache))
                open()
            case let .distortion(shader, reach):
                guard supportsShaders,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .distortion, bounds: bounds, reach: reach), cache: nextCache))
                open()
            case let .layer(shader, reach):
                guard supportsShaders,
                      skb_offscreen_begin(context, Float(bounds.x), Float(bounds.y), Float(bounds.width), Float(bounds.height),
                                          spread, 1) != 0 else { return false }
                effects.append(OpenEffect(kind: .shader(shader, use: .layer, bounds: bounds, reach: reach), cache: nextCache))
                open()
            }
        case .endBlur, .endColorMatrix, .endMask, .endProjection, .endFilter:
            endOffscreenEffect()
        case let .transform(t):
            skb_concat(context, t.a, t.b, t.c, t.d, t.tx, t.ty)
            matrix = t.concatenating(matrix)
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
                let scale = matrix.a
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
            keptID = host.finishShaderFilter(
                shader, use: use, bounds: bounds, reach: reach, matrix: matrix, space: space,
                outerAlpha: outerAlpha, mode: mode, keep: opened.cache != nil,
                outX: &outX, outY: &outY, outW: &outW, outH: &outH
            )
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
    nonisolated static func skia(_ mode: RenderBlendMode) -> Int32? {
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

    // MARK: What the platform draws apart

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

    private func drawApart(_ commands: ArraySlice<RenderCommand>, reason: String) {
        apartBreakdown[reason, default: 0] += 1
        SkiaApartRecorder.record(reason)
        let a = Float(alpha.last ?? 1)
        if let index = apart.firstIndex(where: { $0.commands.count == commands.count && $0.matrix == matrix && $0.commands == commands }) {
            apart[index].frame = frame
            let kept = apart[index]
            if kept.image != 0 { skb_image_draw(context, kept.image, kept.x, kept.y, kept.width, kept.height, a) }
            return
        }
        let width = backWidth, height = backHeight
        var kept = Apart(commands: commands, matrix: matrix, frame: frame)
        defer { apart.append(kept) }
        guard width > 0, height > 0,
              let rgba = host.rasterizeApart(commands, width: width, height: height,
                                             matrix: matrix, scale: currentScale, space: space),
              rgba.count >= width * height * 4 else { return }
        rgba.withUnsafeBufferPointer { buf in
            guard let pixels = buf.baseAddress else { return }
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
}
#endif
