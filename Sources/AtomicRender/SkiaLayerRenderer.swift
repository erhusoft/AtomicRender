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
    }
    private static let gpu: GPU? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let context = skb_create_with(Unmanaged.passUnretained(device).toOpaque(),
                                            Unmanaged.passUnretained(queue).toOpaque()) else { return nil }
        return GPU(device: device, queue: queue, context: context)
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

    /// The layer it draws in, to be put where the content of the window goes.
    public let layer = CAMetalLayer()
    private let context: OpaquePointer
    private let drawingApart: () -> NativeMacRenderer
    /// The opacity and the transform of each open group, the last one being the current.
    private var alpha: [Double] = [1]
    private var matrices: [CGAffineTransform] = []
    private var matrix = CGAffineTransform.identity
    /// What was drawn apart, as a texture, with what it was drawn from.
    private struct Apart {
        let commands: ArraySlice<RenderCommand>
        let matrix: CGAffineTransform
        var image: Int32 = 0
        var x: Float = 0, y: Float = 0, width: Float = 0, height: Float = 0
        var used = true
    }
    private var apart: [Apart] = []

    private init(gpu: GPU, drawingApart: @escaping () -> NativeMacRenderer) {
        context = gpu.context
        self.drawingApart = drawingApart
        layer.device = gpu.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.isOpaque = false
        layer.anchorPoint = .zero
        layer.zPosition = -1
        layer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull()]
    }

    /// Draws `list`, whose `origin` is at the corner of the layer, in the layer at `frame`.
    public func render(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect, scale: CGFloat) {
        guard begin(origin: origin, frame: frame, scale: scale) else { return }
        draw(list)
        skb_present(context)
        endFrame()
    }

    /// Draws `list` as `render` does and gives its BGRA pixels, premultiplied, with the width they are in.
    public func renderAndRead(_ list: RenderDisplayList, origin: RenderPoint, frame: CGRect,
                              scale: CGFloat) -> (pixels: [UInt8], width: Int)? {
        layer.framebufferOnly = false
        guard begin(origin: origin, frame: frame, scale: scale) else { return nil }
        draw(list)
        let width = Int(layer.drawableSize.width), height = Int(layer.drawableSize.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { skb_present_read(context, $0.baseAddress, width * 4) }
        endFrame()
        return (pixels, width)
    }

    private func begin(origin: RenderPoint, frame: CGRect, scale: CGFloat) -> Bool {
        if layer.frame != frame { layer.frame = frame }
        if layer.contentsScale != scale { layer.contentsScale = scale }
        let size = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        guard size.width > 0, size.height > 0 else { return false }
        if layer.drawableSize != size { layer.drawableSize = size }
        guard skb_begin_drawable(context, Unmanaged.passUnretained(layer).toOpaque(), Double(scale), 0, 0, 0, 0) != 0 else {
            return false
        }
        skb_concat(context, 1, 0, 0, 1, -origin.x, -origin.y)
        matrix = CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: -origin.x, y: -origin.y)
        matrices = []
        alpha = [1]
        return true
    }

    private func draw(_ list: RenderDisplayList) {
        let commands = list.commands
        let size = layer.drawableSize
        var index = 0
        while index < commands.count {
            if Self.isDrawn(commands[index]), run(commands[index]) {
                index += 1
                continue
            }
            let end = Self.end(of: commands, from: index)
            drawApart(commands[index..<end], size: size)
            index = end
        }
    }

    /// Lets go of the textures this frame did not use.
    private func endFrame() {
        for kept in apart where !kept.used && kept.image != 0 { skb_image_free(context, kept.image) }
        apart.removeAll { !$0.used }
        for index in apart.indices { apart[index].used = false }
    }

    // MARK: What Skia draws

    /// Whether Skia draws `command` itself.
    private static func isDrawn(_ command: RenderCommand) -> Bool {
        switch command {
        case let .fill(_, paint, _), let .stroke(_, paint, _):
            return isDrawn(paint)
        case let .text(text, rect):
            return text.runs.isEmpty && (text.design == .default || text.design == .monospaced) && text.gradient == nil
                && text.width == 0 && text.kerning == 0 && !text.isUnderlined && !text.isStrikethrough
                && !text.lowercaseSmallCaps && !text.uppercaseSmallCaps && rect.height < text.fontSize * 1.9
        case .save, .restore, .transform, .clip, .clipAliased, .opacity, .endLayer:
            return true
        case .beginLayer:
            return true
        default:
            return false
        }
    }

    /// Whether Skia paints `paint` itself: a color, or a gradient CoreGraphics would draw too.
    private static func isDrawn(_ paint: RenderPaint) -> Bool {
        func valid(_ stops: [RenderGradientStop]) -> Bool {
            !stops.isEmpty && stops.allSatisfy { $0.location.isFinite && (0...1).contains($0.location) }
                && zip(stops, stops.dropFirst()).allSatisfy { $0.location <= $1.location }
        }
        switch paint {
        case .color: return true
        case let .linearGradient(stops, _, _): return valid(stops)
        case let .radialGradient(stops, _, start, end, heightScale):
            return valid(stops) && start.isFinite && end.isFinite && start >= 0 && end > start && heightScale.isFinite
                && heightScale > 0
        case let .conicGradient(stops, _, angle): return valid(stops) && angle.isFinite
        case .shader: return false
        }
    }

    /// Makes the fills and strokes that follow paint the gradient `paint`, until `skb_shader_clear`.
    private func setShader(_ paint: RenderPaint) {
        func stops(_ stops: [RenderGradientStop], _ set: (UnsafePointer<Float>, UnsafePointer<Float>, Int32) -> Void) {
            // One stop is its color all over.
            let stops = stops.count == 1 ? [RenderGradientStop(color: stops[0].color, location: 0),
                                            RenderGradientStop(color: stops[0].color, location: 1)] : stops
            let colors = stops.flatMap { [Float($0.color.red), Float($0.color.green), Float($0.color.blue), Float($0.color.alpha)] }
            let locations = stops.map { Float($0.location) }
            colors.withUnsafeBufferPointer { c in
                locations.withUnsafeBufferPointer { l in set(c.baseAddress!, l.baseAddress!, Int32(stops.count)) }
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

    private static func opens(_ command: RenderCommand) -> Bool {
        switch command {
        case .save, .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter: true
        default: false
        }
    }

    private static func closes(_ command: RenderCommand) -> Bool {
        switch command {
        case .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter: true
        default: false
        }
    }

    /// Where a run of what Skia does not draw, from `start`, ends: whole groups, up to the next thing it draws.
    private static func end(of commands: [RenderCommand], from start: Int) -> Int {
        var depth = 0, index = start
        while index < commands.count {
            let command = commands[index]
            if closes(command) {
                if depth == 0 { break }
                depth -= 1
            } else if opens(command) {
                depth += 1
            }
            index += 1
            if depth == 0, index < commands.count, isDrawn(commands[index]) || closes(commands[index]) { break }
            // A text Skia could not set alone is drawn apart alone.
            if depth == 0, index - start == 1, case .text = command { break }
        }
        return max(index, start + 1)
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

    /// Whether the system has each font asked for by name; one it does not have is the system's, as in the text layout.
    private static var fontExists: [String: Bool] = [:]
    /// The weights of CSS and the ones of CoreText that match them.
    private static let weights: [(Double, Double)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23),
                                                      (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]

    private static func exists(_ name: String) -> Bool {
        if let known = fontExists[name] { return known }
        let font = CTFontCreateWithName(name as CFString, 12, nil)
        let exists = CTFontCopyPostScriptName(font) as String == name || CTFontCopyFamilyName(font) as String == name
        fontExists[name] = exists
        return exists
    }

    private static func cap(_ cap: RenderStroke.LineCap) -> Int32 { cap == .round ? 1 : cap == .square ? 2 : 0 }

    /// Draws `command`; false when it is to be drawn apart.
    private func run(_ command: RenderCommand) -> Bool {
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
            build(path)
            skb_fill(context, rule == .evenOdd ? 1 : 0, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
        case let .fill(path, paint, rule):
            build(path)
            setShader(paint)
            skb_fill(context, rule == .evenOdd ? 1 : 0, 0, 0, 0, Float(a))
            skb_shader_clear(context)
        case let .stroke(path, paint, style) where !Self.isColor(paint):
            build(path)
            setShader(paint)
            stroke(style, 0, 0, 0, Float(a))
            skb_shader_clear(context)
        case let .stroke(path, .color(c), style):
            build(path)
            stroke(style, Float(c.red), Float(c.green), Float(c.blue), Float(c.alpha * a))
        case let .text(text, rect):
            let weight = text.weight.map { w in Self.weights.min { abs($0.0 - w) < abs($1.0 - w) }!.1 } ?? (text.isBold ? 0.4 : 0)
            let align: Int32 = text.alignment == .center ? 1 : text.alignment == .trailing ? 2 : 0
            var string = text.string
            let name = text.fontName.flatMap { Self.exists($0) ? $0 : nil }
            let drawn = string.withUTF8 { utf8 in
                utf8.withMemoryRebound(to: CChar.self) { chars in
                    skb_text(context, chars.baseAddress, chars.count, name, text.design == .monospaced ? 1 : 0,
                             Float(text.fontSize), Float(weight), text.isItalic ? 1 : 0,
                             Float(rect.x), Float(rect.y), Float(rect.width), Float(rect.height), align,
                             Float(text.color.red), Float(text.color.green), Float(text.color.blue), Float(text.color.alpha * a))
                }
            }
            return drawn != 0
        case .save:
            skb_save(context)
            alpha.append(a)
            matrices.append(matrix)
        case .restore, .endLayer:
            skb_restore(context)
            if alpha.count > 1 { alpha.removeLast() }
            if let last = matrices.popLast() { matrix = last }
        case let .transform(t):
            skb_concat(context, t.a, t.b, t.c, t.d, t.tx, t.ty)
            matrix = CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty).concatenating(matrix)
        case let .clip(path, rule):
            build(path)
            skb_clip(context, rule == .evenOdd ? 1 : 0, 1)
        case let .clipAliased(path, rule):
            build(path)
            skb_clip(context, rule == .evenOdd ? 1 : 0, 0)
        case let .opacity(o):
            alpha[alpha.count - 1] = a * o
        case let .beginLayer(opacity, shadow?, _):
            // Its blur is a radius of CoreGraphics, twice the deviation of the Gaussian.
            skb_save_layer_shadow(context, Float(opacity), Float(shadow.offset.x), Float(shadow.offset.y), Float(shadow.blur / 2),
                                  Float(shadow.color.red), Float(shadow.color.green), Float(shadow.color.blue),
                                  Float(shadow.color.alpha))
            alpha.append(1)
            matrices.append(matrix)
        case let .beginLayer(opacity, nil, _):
            skb_save_layer(context, Float(opacity))
            alpha.append(1)
            matrices.append(matrix)
        default:
            return false
        }
        return true
    }

    private static func isColor(_ paint: RenderPaint) -> Bool {
        if case .color = paint { return true }
        return false
    }

    /// Strokes the path that is built in `style`, with the color or the shader that is set.
    private func stroke(_ style: RenderStroke, _ r: Float, _ g: Float, _ b: Float, _ a: Float) {
        let dash = style.dash.map(Float.init)
        let join: Int32 = style.lineJoin == .round ? 1 : style.lineJoin == .bevel ? 2 : 0
        dash.withUnsafeBufferPointer { d in
            skb_stroke(context, Float(style.width), Self.cap(style.lineCap), join, Float(style.miterLimit), d.baseAddress,
                       Int32(d.count), Float(style.dashPhase), r, g, b, a)
        }
    }

    // MARK: What CoreGraphics draws apart

    private func drawApart(_ commands: ArraySlice<RenderCommand>, size: CGSize) {
        let a = Float(alpha.last ?? 1)
        if let index = apart.firstIndex(where: { $0.commands.count == commands.count && $0.matrix == matrix && $0.commands == commands }) {
            apart[index].used = true
            let kept = apart[index]
            if kept.image != 0 { skb_image_draw(context, kept.image, kept.x, kept.y, kept.width, kept.height, a) }
            return
        }
        let width = Int(size.width), height = Int(size.height)
        var kept = Apart(commands: commands, matrix: matrix)
        defer { apart.append(kept) }
        guard width > 0, height > 0, let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                     space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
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
        kept.image = skb_image_make(context, pixels + (minY * width + minX) * 4, Int32(w), Int32(h), width * 4)
        (kept.x, kept.y, kept.width, kept.height) = (Float(minX), Float(minY), Float(w), Float(h))
        skb_image_draw(context, kept.image, kept.x, kept.y, kept.width, kept.height, a)
    }
}
#endif
