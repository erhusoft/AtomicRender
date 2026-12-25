#if os(Windows)
import AtomicGraphics
import AtomicText
import Foundation

/// The pictures already decoded, by where they come from.
enum WindowsImages {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [RenderImage.Source: (image: D2DImage?, use: Int)] = [:]
    nonisolated(unsafe) private static var bytes = 0
    nonisolated(unsafe) private static var clock = 0
    private static let most = 256 << 20

    static func image(for source: RenderImage.Source) -> D2DImage? {
        if case .bitmap(let bitmap) = source { return bitmap.native as? D2DImage }
        lock.lock()
        defer { lock.unlock() }
        clock += 1
        if let found = known[source] {
            known[source]!.use = clock
            return found.image
        }
        let made: D2DImage? = switch source {
        case .encoded(let data): D2DImage(encoded: data)
        case .file(let url): (try? Data(contentsOf: url)).flatMap { D2DImage(encoded: $0) }
        case .named(let name, let path): file(name, path).flatMap { try? Data(contentsOf: $0) }.flatMap { D2DImage(encoded: $0) }
        case .bitmap, .systemSymbol: nil
        }
        bytes += made.map { $0.width * $0.height * 4 } ?? 0
        known[source] = (made, clock)
        while bytes > most, known.count > 1, let oldest = known.min(by: { $0.value.use < $1.value.use }) {
            bytes -= oldest.value.image.map { $0.width * $0.height * 4 } ?? 0
            known[oldest.key] = nil
        }
        return made
    }

    private static func file(_ name: String, _ path: String?) -> URL? {
        let bundle = path.flatMap(Bundle.init(path:)) ?? .main
        if let found = bundle.url(forResource: name, withExtension: nil) { return found }
        return ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "ico"].lazy.compactMap { bundle.url(forResource: name, withExtension: $0) }.first
    }
}

/// Executes the drawing commands with Direct2D and DirectWrite, as `NativeMacRenderer` does with the frameworks of the Mac.
@MainActor public final class WindowsRenderer {
    public typealias ImageResolver = (RenderImage.Source) -> D2DImage?

    let canvas: OpaquePointer
    private let imageResolver: ImageResolver?
    private var shown: RenderDisplayList?
    private var shownBounds = RenderRect(x: 0, y: 0, width: 0, height: 0), shownScale = 0.0
    /// Where the last frame was drawn again.
    public private(set) var paintedAreas: [RenderRect] = []

    public init(imageResolver: ImageResolver? = nil) {
        canvas = D2DCanvasCreate()
        self.imageResolver = imageResolver
    }

    isolated deinit { D2DCanvasDestroy(canvas) }

    /// The size in pixels of an image, when there is one.
    nonisolated public static func pixelSize(of source: RenderImage.Source) -> (width: Int, height: Int)? {
        WindowsImages.image(for: source).map { ($0.width, $0.height) }
    }

    /// Whether `list` looks just as the last frame drawn.
    public func isShowing(_ list: RenderDisplayList, width: Double, height: Double, scale: Double) -> Bool {
        let bounds = RenderRect(x: 0, y: 0, width: width, height: height)
        guard let shown, shownBounds == bounds, shownScale == scale else { return false }
        return list.changes(from: shown, in: bounds, pixelScale: scale, extent: WindowsTextLayout.extent(of:in:)).isEmpty
    }

    /// Draws `list` in an ID2D1RenderTarget, from `corner`. Only what changed since the last time is drawn again.
    /// Returns false when the device was lost, and it has to be drawn in another target.
    public func render(_ list: RenderDisplayList, in target: UnsafeMutableRawPointer, at corner: RenderPoint, width: Double, height: Double,
                       scale: Double) throws -> Bool {
        let bounds = RenderRect(x: 0, y: 0, width: width, height: height)
        var keeps = false
        guard D2DCanvasBegin(canvas, target, UInt32(max(0, (width * scale).rounded(.up))), UInt32(max(0, (height * scale).rounded(.up))), scale, &keeps) else {
            shown = nil
            return width <= 0 || height <= 0
        }
        let extent: RenderTextExtent = WindowsTextLayout.extent(of:in:)
        var areas = [bounds]
        if keeps, let shown { areas = list.changes(from: shown, in: bounds, pixelScale: scale, extent: extent) }
        paintedAreas = areas
        shown = nil
        var failure: (any Error)?
        for area in areas {
            D2DCanvasBeginArea(canvas, area.x, area.y, area.width, area.height)
            do { try execute(areas == [bounds] ? list : list.part(in: area, extent: extent)) } catch { failure = error }
            D2DCanvasEndArea(canvas)
        }
        guard D2DCanvasEnd(canvas, corner.x, corner.y) else { return false }
        shown = list
        (shownBounds, shownScale) = (bounds, scale)
        if let failure { throw failure }
        return true
    }

    /// The pixels of `list` over nothing: blue, green, red and alpha, premultiplied.
    public func pixels(of list: RenderDisplayList, width: Int, height: Int, scale: Double = 1) throws -> [UInt8] {
        shown = nil
        guard width > 0, height > 0 else { throw RenderError.invalidBitmapSize }
        guard D2DCanvasBeginBitmap(canvas, UInt32(width), UInt32(height), scale) else { throw RenderError.bitmapCreationFailed }
        var failure: (any Error)?
        do { try execute(list) } catch { failure = error }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard D2DCanvasEndBitmap(canvas, &pixels) else { throw RenderError.bitmapCreationFailed }
        if let failure { throw failure }
        return pixels
    }

    // MARK: - Commands

    private enum Scope { case state, layer, shadow(RenderShadow, Double), blend(RenderBlendMode), blur(Double), matrix(RenderColorMatrix)
        case filter(RenderFilter), mask, projection(RenderProjection, RenderRect) }

    private static func isBalanced(_ list: RenderDisplayList) -> Bool {
        var open: [Int] = []
        for command in list.commands {
            switch command {
            case .save: open.append(0)
            case .beginLayer, .beginBlend: open.append(1)
            case .beginBlur, .beginColorMatrix, .beginFilter: open.append(2)
            case .beginMask: open.append(3)
            case .beginProjection: open.append(4)
            case .restore: guard open.popLast() == 0 else { return false }
            case .endLayer: guard open.popLast() == 1 else { return false }
            case .endBlur, .endColorMatrix, .endFilter: guard open.popLast() == 2 else { return false }
            case .endMask: guard open.popLast() == 3 else { return false }
            case .endProjection: guard open.popLast() == 4 else { return false }
            default: break
            }
        }
        return open.isEmpty
    }

    private func execute(_ list: RenderDisplayList) throws {
        guard Self.isBalanced(list) else { throw RenderError.unbalancedState }
        var scopes: [Scope] = []
        // A missing image leaves its place empty; it is told once the rest of the frame has been drawn.
        var isMissingImage = false
        /// Draws what follows apart. The state goes back to what it is now when it ends.
        func apart(_ scope: Scope) {
            scopes.append(scope)
            D2DCanvasBeginApart(canvas)
        }
        for command in list.commands {
            switch command {
            case let .fill(path, paint, rule):
                fill(path, paint, isEvenOdd: rule == .evenOdd)
            case let .stroke(path, paint, style):
                stroke(path, paint, style)
            case let .text(text, rect):
                draw(text, in: rect)
            case let .glyphs(glyphs, place):
                draw(glyphs, at: place)
            case let .control(control, rect):
                draw(control, in: rect)
            case let .image(image, rect):
                if !draw(image, in: rect) { isMissingImage = true }
            case .save:
                scopes.append(.state)
                D2DCanvasSave(canvas)
            case let .transform(t):
                D2DCanvasConcatenate(canvas, t.a, t.b, t.c, t.d, t.tx, t.ty)
            case let .clip(path, rule): clip(path, isEvenOdd: rule == .evenOdd, isAliased: false)
            case let .clipAliased(path, rule): clip(path, isEvenOdd: rule == .evenOdd, isAliased: true)
            case let .opacity(alpha): D2DCanvasSetOpacity(canvas, alpha)
            case let .blend(mode): D2DCanvasSetBlend(canvas, mode.canvas)
            case let .beginLayer(opacity, shadow, _):
                if let shadow {
                    apart(.shadow(shadow, opacity))
                } else {
                    scopes.append(.layer)
                    D2DCanvasBeginLayer(canvas, opacity)
                }
            case let .beginBlend(mode): apart(.blend(mode))
            case let .beginBlur(radius, _): apart(.blur(radius))
            case let .beginColorMatrix(matrix, _): apart(.matrix(matrix))
            case let .beginProjection(projection, bounds): apart(.projection(projection, bounds))
            case let .beginFilter(filter, _): apart(.filter(filter))
            case let .beginMask(mask, bounds):
                scopes.append(.mask)
                D2DCanvasSave(canvas)
                try clip(to: mask, bounds)
            case let .clipToMask(mask, bounds):
                try clip(to: mask, bounds)
            case .restore, .endLayer, .endBlur, .endColorMatrix, .endFilter, .endMask, .endProjection:
                end(scopes.removeLast())
            }
        }
        if isMissingImage { throw RenderError.imageUnavailable }
    }

    private func clip(to mask: RenderDisplayList, _ bounds: RenderRect) throws {
        D2DCanvasBeginMask(canvas)
        defer { D2DCanvasClipToMask(canvas, bounds.x, bounds.y, bounds.width, bounds.height) }
        try execute(mask)
    }

    private func end(_ scope: Scope) {
        func shadow(_ shadow: RenderShadow, _ blend: RenderBlendMode, _ options: RenderFilter.ShadowOptions, _ opacity: Double) {
            var native = D2DCanvasShadow()
            (native.blur, native.offsetX, native.offsetY) = (shadow.blur, shadow.offset.x, shadow.offset.y)
            native.color = (shadow.color.red, shadow.color.green, shadow.color.blue, shadow.color.alpha)
            native.blend = blend.canvas
            (native.isAbove, native.isAlone, native.isInverted) = (options.contains(.above), options.contains(.only), options.contains(.inverted))
            D2DCanvasEndShadow(canvas, &native, opacity)
        }
        switch scope {
        case .state, .mask: D2DCanvasRestore(canvas)
        case .layer: D2DCanvasEndLayer(canvas)
        case let .shadow(given, opacity): shadow(given, .normal, [], opacity)
        case let .blend(mode): D2DCanvasEndBlend(canvas, mode.canvas, 1)
        case let .blur(radius): D2DCanvasEndBlur(canvas, radius)
        case let .matrix(matrix): D2DCanvasEndColorMatrix(canvas, matrix.r + matrix.g + matrix.b + matrix.a)
        case let .projection(p, bounds):
            D2DCanvasEndProjection(canvas, [p.affine.a, p.affine.b, p.affine.c, p.affine.d, p.affine.tx, p.affine.ty,
                                            p.xPerspective, p.yPerspective, p.depth], bounds.x, bounds.y)
        case let .filter(filter):
            switch filter {
            case let .shadow(given, blend, options): shadow(given, blend, options, 1)
            case let .alphaThreshold(low, high, color):
                D2DCanvasEndThreshold(canvas, low, high, [color.red, color.green, color.blue, color.alpha])
            // The functions of the app are written for the GPU of the Mac: here what they change is left as it is.
            case .color, .distortion, .layer: D2DCanvasEndBlend(canvas, RenderBlendMode.normal.canvas, 1)
            }
        }
    }

    // MARK: - Shapes

    private var verbs: [UInt8] = []
    private var points: [Double] = []

    /// Gives the path as the canvas takes it.
    private func with(_ path: RenderPath, isEvenOdd: Bool = false, _ body: (inout D2DCanvasPath) -> Void) {
        verbs.removeAll(keepingCapacity: true)
        points.removeAll(keepingCapacity: true)
        func add(_ point: RenderPoint) { points.append(point.x); points.append(point.y) }
        for element in path.elements {
            switch element {
            case let .move(p): verbs.append(0); add(p)
            case let .line(p): verbs.append(1); add(p)
            case let .quad(c, p): verbs.append(2); add(c); add(p)
            case let .cubic(a, b, p): verbs.append(3); add(a); add(b); add(p)
            case .close: verbs.append(4)
            }
        }
        verbs.withUnsafeBufferPointer { verbs in
            points.withUnsafeBufferPointer { points in
                var native = D2DCanvasPath(verbs: verbs.baseAddress, count: verbs.count, points: points.baseAddress, isEvenOdd: isEvenOdd)
                body(&native)
            }
        }
    }

    func fill(_ path: RenderPath, _ paint: RenderPaint, isEvenOdd: Bool = false) {
        guard !path.elements.isEmpty else { return }
        paint.withCanvas { paint in
            if let rect = path.plainRect { return D2DCanvasFillRect(canvas, rect.x, rect.y, rect.width, rect.height, &paint) }
            with(path, isEvenOdd: isEvenOdd) { D2DCanvasFill(canvas, &$0, &paint) }
        }
    }

    func stroke(_ path: RenderPath, _ paint: RenderPaint, _ style: RenderStroke) {
        guard !path.elements.isEmpty, style.width > 0 else { return }
        paint.withCanvas { paint in
            style.dash.withUnsafeBufferPointer { dash in
                var native = D2DCanvasStroke()
                (native.width, native.miterLimit) = (style.width, style.miterLimit)
                native.cap = switch style.lineCap { case .butt: 0; case .round: 1; case .square: 2 }
                native.join = switch style.lineJoin { case .miter: 0; case .round: 1; case .bevel: 2 }
                (native.dash, native.dashCount, native.dashPhase) = (dash.baseAddress, dash.count, style.dashPhase)
                with(path) { D2DCanvasStrokePath(canvas, &$0, &paint, &native) }
            }
        }
    }

    private func clip(_ path: RenderPath, isEvenOdd: Bool, isAliased: Bool) {
        if !isAliased, let rect = path.plainRect { return D2DCanvasClipRect(canvas, rect.x, rect.y, rect.width, rect.height) }
        with(path, isEvenOdd: isEvenOdd) { D2DCanvasClip(canvas, &$0, isAliased) }
    }

    // MARK: - Texts

    func draw(_ text: RenderText, in rect: RenderRect) {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return }
        draw(WindowsTextLayout.placed(text, width: rect.width, height: rect.height), at: RenderPoint(x: rect.x, y: rect.y))
    }

    private func draw(_ layout: WindowsTextLayout, at place: RenderPoint) {
        let text = layout.text
        let box = RenderRect(x: place.x, y: place.y, width: max(layout.widest, 1), height: max(layout.height, 1))
        func paint(_ gradient: RenderTextGradient?, _ color: RenderColor) -> RenderPaint {
            guard let gradient else { return .color(color) }
            return gradient.paint(in: gradient.bounds.map { RenderRect(x: place.x + $0.x, y: place.y + $0.y, width: $0.width, height: $0.height) } ?? box)
        }
        var parts: [(location: Int, length: Int, paint: RenderPaint)] = []
        for run in text.runs {
            let start = min(max(0, run.location), layout.native.length), length = min(max(0, run.length), layout.native.length - start)
            guard length > 0 else { continue }
            if let background = run.background {
                for area in layout.native.areas(from: start, length: length) {
                    fill(.rect(RenderRect(x: place.x + area.x, y: place.y + area.y, width: area.width, height: area.height)), .color(background))
                }
            }
            if run.color != nil || run.gradient != nil { parts.append((start, length, paint(run.gradient, run.color ?? text.color))) }
        }
        // The stops of all of them have to stay while they are used.
        func add(_ index: Int, _ native: inout [D2DCanvasTextPart]) {
            guard index < parts.count else {
                return paint(text.gradient, text.color).withCanvas { whole in
                    D2DCanvasDrawText(canvas, layout.native.native, place.x, place.y, &whole, native, native.count)
                }
            }
            parts[index].paint.withCanvas { paint in
                native.append(D2DCanvasTextPart(location: UInt32(parts[index].location), length: UInt32(parts[index].length), paint: paint))
                add(index + 1, &native)
            }
        }
        var native: [D2DCanvasTextPart] = []
        add(0, &native)
        for image in layout.images {
            guard let area = layout.native.areas(from: image.location, length: 1).first else { continue }
            var line = 0
            while line < layout.lineCount - 1, area.y >= layout.metrics.pitch * Double(line + 1) - 0.5 { line += 1 }
            let base = place.y + layout.baseline(of: line)
            _ = draw(image.image, in: RenderRect(x: place.x + area.x, y: base - image.size.y + image.drop, width: image.size.x, height: image.size.y))
        }
    }

    private func draw(_ glyphs: RenderGlyphs, at place: RenderPoint) {
        guard glyphs.lines.lines.indices.contains(glyphs.line) else { return }
        let text = glyphs.lines.text, line = glyphs.lines.lines[glyphs.line], units = Array(text.string.utf16)
        for index in glyphs.run.map({ $0..<$0 + 1 }) ?? line.runs.indices where line.runs.indices.contains(index) {
            let run = line.runs[index], range = (glyphs.range ?? run.glyphs.indices).clamped(to: run.glyphs.indices)
            guard !range.isEmpty, let first = run.glyphs[range].map(\.index).min(), let last = run.glyphs[range].map(\.index).max() else { continue }
            // Up to where the character after the last one starts.
            let string = String(decoding: units[..<min(units.count, last)], as: UTF16.self).utf16.count
            let after = text.string.index(after: String.Index(utf16Offset: min(string, max(0, units.count - 1)), in: text.string)).utf16Offset(in: text.string)
            var part = run.part.map { WindowsTextLayout.part($0, of: text) } ?? text
            part.runs = []
            part.gradient = nil
            part.string = String(decoding: units[first..<min(units.count, max(after, first + 1))], as: UTF16.self)
            part.color = glyphs.color ?? run.part?.color ?? text.color
            part.color.alpha *= glyphs.opacity
            (part.lineLimit, part.maxHeight, part.minimumScaleFactor, part.allowsTightening, part.alignment) = (nil, nil, 1, false, .leading)
            let x = run.glyphs[range].map(\.x).min() ?? 0
            if var background = run.part?.background {
                background.alpha *= glyphs.opacity
                let width = (run.glyphs[range].map { $0.x + $0.width }.max() ?? x) - x
                fill(.rect(RenderRect(x: place.x + x, y: place.y + line.baseline - run.ascent, width: width, height: run.ascent + run.descent)), .color(background))
            }
            let layout = WindowsTextLayout.placed(part, width: 1e6, height: 1e6)
            draw(layout, at: RenderPoint(x: place.x + x, y: place.y + line.baseline - layout.metrics.ascent))
        }
    }

    // MARK: - Images

    /// Returns whether there is such an image.
    private func draw(_ image: RenderImage, in rect: RenderRect) -> Bool {
        guard rect.width > 0, rect.height > 0 else { return true }
        if case let .systemSymbol(name, _, tint, mode) = image.source {
            var place = rect
            if let ink = image.symbolInk {
                place = RenderRect(x: rect.x + ink.x * rect.width, y: rect.y + ink.y * rect.height, width: ink.width * rect.width, height: ink.height * rect.height)
            }
            var color = image.tint ?? tint ?? .black
            if case let .palette(colors) = mode, let first = colors.first { color = first }
            return drawSymbol(name, in: place, color: color, weight: image.symbolWeight ?? 400)
        }
        guard let native = imageResolver?(image.source) ?? WindowsImages.image(for: image.source) else { return false }
        let quality: Int32 = switch image.interpolation { case .nearest: 0; case .low: 1; case .medium, .high: 2 }
        let tint = image.tint.map { [$0.red, $0.green, $0.blue, $0.alpha] }
        func put(_ source: [Double]?, _ place: RenderRect) {
            let place = [place.x, place.y, place.width, place.height]
            func put(_ source: UnsafePointer<Double>?) {
                if let tint { D2DCanvasDrawImage(canvas, native.native, source, place, quality, tint, image.isAntialiased) }
                else { D2DCanvasDrawImage(canvas, native.native, source, place, quality, nil, image.isAntialiased) }
            }
            if let source { source.withUnsafeBufferPointer { put($0.baseAddress) } } else { put(nil) }
        }
        guard let slices = image.slices, slices.width > 0, slices.height > 0 else {
            put(nil, rect)
            return true
        }
        /// Where each of the three parts of a side starts and ends, in the image and in the rectangle.
        func spans(_ first: Double, _ last: Double, natural: Double, length: Double) -> [(from: (Double, Double), to: (Double, Double))] {
            let start = min(max(first, 0), natural), end = max(natural - max(last, 0), start), edges = start + natural - end
            let scale = edges > length && edges > 0 ? length / edges : 1
            let low = start * scale, high = max(length - (natural - end) * scale, low)
            return [((0, start), (0, low)), ((start, end), (low, high)), ((end, natural), (high, length))]
        }
        let columns = spans(slices.left, slices.right, natural: slices.width, length: rect.width)
        let rows = spans(slices.top, slices.bottom, natural: slices.height, length: rect.height)
        let across = Double(native.width) / slices.width, down = Double(native.height) / slices.height
        for row in rows {
            for column in columns {
                let from = (width: column.from.1 - column.from.0, height: row.from.1 - row.from.0)
                let to = RenderRect(x: rect.x + column.to.0, y: rect.y + row.to.0, width: column.to.1 - column.to.0, height: row.to.1 - row.to.0)
                guard from.width > 0, from.height > 0, to.width > 0, to.height > 0 else { continue }
                let source = [column.from.0 * across, row.from.0 * down, from.width * across, from.height * down]
                guard slices.tiles else { put(source, to); continue }
                D2DCanvasSave(canvas)
                D2DCanvasClipRect(canvas, to.x, to.y, to.width, to.height)
                for y in stride(from: to.y, to: to.y + to.height, by: from.height) {
                    for x in stride(from: to.x, to: to.x + to.width, by: from.width) {
                        put(source, RenderRect(x: x, y: y, width: from.width, height: from.height))
                    }
                }
                D2DCanvasRestore(canvas)
            }
        }
        return true
    }
}

extension RenderPaint {
    /// Gives the paint as the canvas takes it.
    func withCanvas(_ body: (inout D2DCanvasPaint) -> Void) {
        var native = D2DCanvasPaint()
        func graded(_ stops: [RenderGradientStop], _ kind: Int32, _ values: (Double, Double, Double, Double, Double)) {
            guard !stops.isEmpty else { return }
            let numbers = stops.flatMap { [$0.location, $0.color.red, $0.color.green, $0.color.blue, $0.color.alpha] }
            numbers.withUnsafeBufferPointer {
                (native.kind, native.stops, native.stopCount, native.values) = (kind, $0.baseAddress, stops.count, values)
                body(&native)
            }
        }
        switch self {
        case let .color(color):
            native.color = (color.red, color.green, color.blue, color.alpha)
            body(&native)
        case let .linearGradient(stops, start, end): graded(stops, 1, (start.x, start.y, end.x, end.y, 0))
        case let .radialGradient(stops, center, start, end, heightScale):
            guard end > 0, end > start else { return }
            graded(stops, 2, (center.x, center.y, start, end, heightScale))
        case let .conicGradient(stops, center, angle): graded(stops, 3, (center.x, center.y, angle, 0, 0))
        // As on the Mac without the function, nothing is painted.
        case .shader: break
        }
    }
}

private extension RenderPath {
    /// The rectangle it is, when it is one with its sides upright.
    var plainRect: RenderRect? {
        guard elements.count == 5, case let .move(a) = elements[0], case let .line(b) = elements[1], case let .line(c) = elements[2],
              case let .line(d) = elements[3], case .close = elements[4],
              a.y == b.y, b.x == c.x, c.y == d.y, d.x == a.x, c.x >= a.x, c.y >= a.y else { return nil }
        return RenderRect(x: a.x, y: a.y, width: c.x - a.x, height: c.y - a.y)
    }
}

extension RenderBlendMode {
    /// Its place in the list of the canvas.
    var canvas: Int32 {
        switch self {
        case .normal: 0
        case .multiply: 1
        case .screen: 2
        case .overlay: 3
        case .darken: 4
        case .lighten: 5
        case .colorDodge: 6
        case .colorBurn: 7
        case .softLight: 8
        case .hardLight: 9
        case .difference: 10
        case .exclusion: 11
        case .hue: 12
        case .saturation: 13
        case .color: 14
        case .luminosity: 15
        case .sourceAtop: 16
        case .destinationOver: 17
        case .destinationOut: 18
        case .plusDarker: 19
        case .plusLighter: 20
        case .sourceIn: 21
        case .sourceOut: 22
        case .destinationIn: 23
        case .destinationAtop: 24
        case .xor: 25
        case .copy: 26
        case .clear: 27
        }
    }
}
#endif
