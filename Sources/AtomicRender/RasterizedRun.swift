#if os(macOS)
import CoreGraphics
import Foundation

/// Lines and shapes that come one after another in a list, drawn at once by ``DrawingRaster`` when there are many: Core
/// Graphics would take longer.
enum RasterizedRun {
    /// With fewer than these there is nothing to gain.
    static let fewest = 12
    enum Use { case never, whenFaster, always }
    /// When they are drawn at once; tests compare with how Core Graphics draws them.
    nonisolated(unsafe) static var use = Use.whenFaster

    struct Run {
        var end: Int
        /// How many lines and shapes are in it.
        var count = 0
        /// The texts among them, that nothing after them in the run touches: they can be drawn over all of it.
        var others: Set<Int> = []
    }

    /// The run that starts at `start`; `area` tells where a text is drawn.
    @MainActor static func find(in commands: [RenderCommand], from start: Int, area: (RenderCommand) -> CGRect?) -> Run {
        var run = Run(end: start)
        guard start < commands.count, isPlain(commands[start]) || shadowed(commands[start...]) != nil else { return run }
        var places: [CGRect] = []
        var index: Int = start
        while index < commands.count {
            let command = commands[index]
            if let (shadow, shape) = shadowed(commands[index...]) {
                let area = bounds(of: shape), moved = area.offsetBy(dx: shadow.offset.x, dy: shadow.offset.y).insetBy(dx: -2 * shadow.blur, dy: -2 * shadow.blur)
                if places.contains(where: { $0.intersects(area) || $0.intersects(moved) }) { break }
                run.count += 4
                index += 3
                run.end = index
                continue
            } else if isPlain(command) {
                if !places.isEmpty, places.contains(where: { touches(command, $0) }) { break }
                run.count += 1
                run.end = index + (1 as Int)
            } else if case .text = command, places.count < 256, let place = area(command) {
                places.append(place.insetBy(dx: -2, dy: -2))
                run.others.insert(index)
            } else {
                break
            }
            index += 1
        }
        // Those after the last of the shapes are not in it.
        run.others = run.others.filter { $0 < run.end }
        return run
    }

    /// The shape with a shadow that `commands` start with, when they draw nothing else in the group.
    private static func shadowed(_ commands: ArraySlice<RenderCommand>) -> (RenderShadow, RenderCommand)? {
        let start = commands.startIndex
        guard commands.count >= 3, case let .beginLayer(1, shadow?, _) = commands[start], shadow.blur > 0,
              case .fill(_, .color, _) = commands[start + 1], case .endLayer = commands[start + 2] else { return nil }
        return (shadow, commands[start + 1])
    }

    /// Whether a line or a shape may reach `place`.
    private static func touches(_ command: RenderCommand, _ place: CGRect) -> Bool {
        guard bounds(of: command).intersects(place) else { return false }
        guard case let .stroke(path, _, style) = command, path.elements.count == 2, case let .move(a) = path.elements[0],
              case let .line(b) = path.elements[1] else { return true }
        // All the corners on one side of the line: it passes by.
        let x = b.x - a.x, y = b.y - a.y, reach = style.width * hypot(x, y)
        func side(_ px: Double, _ py: Double) -> Double { x * (py - a.y) - y * (px - a.x) }
        let sides = SIMD4<Double>(side(place.minX, place.minY), side(place.maxX, place.minY), side(place.minX, place.maxY), side(place.maxX, place.maxY))
        return sides.min() <= reach && sides.max() >= -reach
    }

    private static func isPlain(_ command: RenderCommand) -> Bool {
        switch command {
        case .fill(_, .color, _), .stroke(_, .color, _): true
        default: false
        }
    }

    /// Draws `commands` in `context`, or returns `false` when they are better drawn one by one.
    static func draw(_ commands: ArraySlice<RenderCommand>, in context: CGContext, clippedTo clips: [RoundedClip]) -> Bool {
        let ctm = context.ctm, scale = hypot(ctm.a, ctm.b)
        // What is as wide in all directions stays so.
        guard use != .never, scale > 0, abs(scale - hypot(ctm.c, ctm.d)) < 1e-6 * scale, abs(ctm.a * ctm.c + ctm.b * ctm.d) < 1e-6 * scale * scale,
              let space = context.colorSpace, space.model == .rgb, !CGColorSpaceUsesExtendedRange(space) else { return false }
        let seen = context.boundingBoxOfClipPath
        // How long Core Graphics and this take, in billionths of a second: a shape by each of the pixels around it.
        var area = CGRect.null, oneByOne = 0.0, atOnce = 0.0
        let visible = seen.isInfinite ? nil : seen.applying(ctm).integral
        for index in commands.indices {
            let command = commands[index]
            if let (shadow, shape) = shadowed(commands[index...]) {
                // Not turned, as the shadow is not either.
                guard ctm.b == 0, ctm.c == 0, ctm.a > 0, ctm.d < 0 else { return false }
                var box = bounds(of: shape).offsetBy(dx: shadow.offset.x, dy: shadow.offset.y).insetBy(dx: -2 * shadow.blur, dy: -2 * shadow.blur).applying(ctm)
                if let visible { box = box.intersection(visible) }
                guard !box.isNull else { continue }
                guard box.width.isFinite, box.height.isFinite else { return false }
                oneByOne += 15000 + box.width * box.height * 4
                atOnce += 3000 + box.width * box.height * 0.7
                area = area.union(box)
            }
            guard isPlain(command) else { continue }
            var box = bounds(of: command).applying(ctm).insetBy(dx: -1, dy: -1)
            if let visible { box = box.intersection(visible) }
            guard !box.isNull else { continue }
            guard box.width.isFinite, box.height.isFinite else { return false }
            let pixels = box.width * box.height
            if case let .fill(_, .color(color), _) = command {
                let each: Double = color.alpha < 1 ? 1.8 : 0.3
                oneByOne += 4000 + pixels * each
                atOnce += 2000 + pixels * 0.4
            } else {
                oneByOne += 4000 + pixels * 0.45
                atOnce += 2000 + (bounds(of: command).isEmpty || isStraight(command) ? 0 : pixels * 0.3)
            }
            area = area.union(box)
        }
        area = area.integral
        guard !area.isNull, area.width >= 1, area.height >= 1 else { return !area.isInfinite }
        guard area.width <= 16384, area.height <= 16384 else { return false }
        guard use == .always || oneByOne > atOnce + area.width * area.height * 1.5 else { return false }

        let width = Int(area.width), height = Int(area.height)
        var raster = DrawingRaster(width: width, height: height, expectedItems: commands.count)
        func place(_ point: RenderPoint) -> RenderPoint {
            RenderPoint(x: ctm.a * point.x + ctm.c * point.y + ctm.tx - area.minX, y: area.maxY - (ctm.b * point.x + ctm.d * point.y + ctm.ty))
        }
        var colors: [RenderColor: RasterColor] = [:]
        var lastColor: RenderColor?
        var lastRaw: RasterColor?
        func raw(_ color: RenderColor) -> RasterColor? {
            if let lastColor, lastColor == color { return lastRaw }
            if let known = colors[color] {
                lastColor = color; lastRaw = known
                return known
            }
            guard let parts = color.cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components, parts.count == 4 else { return nil }
            let raw = RasterColor(red: parts[0], green: parts[1], blue: parts[2], alpha: parts[3])
            colors[color] = raw
            lastColor = color; lastRaw = raw
            return raw
        }
        for index in commands.indices {
            let command = commands[index]
            switch command {
            case .beginLayer:
                guard let (shadow, shape) = shadowed(commands[index...]), case let .fill(path, .color(cast), rule) = shape else { return false }
                var color = shadow.color
                color.alpha *= cast.alpha
                guard let color = raw(color), let kept = KeptShadows.shadow(of: path, rule: rule, blur: shadow.blur, bounds: bounds(of: shape), space: space)
                else { return false }
                let frame = kept.place.offsetBy(dx: shadow.offset.x, dy: shadow.offset.y)
                let first = place(RenderPoint(x: frame.minX, y: frame.minY)), last = place(RenderPoint(x: frame.maxX, y: frame.maxY))
                raster.add(kept.mask, left: first.x, top: first.y, right: last.x, bottom: last.y, color: color)
            case let .fill(path, .color(color), rule):
                guard let color = raw(color) else { return false }
                if case let .ellipse(rect) = path.primitive,
                   rect.width > 0, abs(rect.width - rect.height) < max(0.05, rect.width * 0.01) {
                    let center = place(RenderPoint(x: rect.x + rect.width * 0.5, y: rect.y + rect.height * 0.5))
                    raster.addDisc(cx: center.x, cy: center.y, radius: rect.width * 0.5 * scale, color: color)
                } else {
                    raster.addShape(path.elements, rule: rule, color: color, place: place)
                }
            case let .stroke(path, .color(color), style):
                guard let color = raw(color) else { return false }
                if let (a, b, dash) = line(path, style, scale: scale) {
                    raster.addLine(from: place(a), to: place(b), width: style.width * scale, dash: dash, phase: style.dashPhase * scale, color: color)
                } else {
                    raster.addShape(outline(of: path, style), rule: .nonZero, color: color, place: place)
                }
            default: break
            }
        }
        guard !raster.isEmpty else { return true }
        let byteCount = width * height * 4
        guard let memory = RasterBufferPool.shared.acquire(byteCount: byteCount) else { return false }
        raster.draw(into: memory.bindMemory(to: UInt32.self, capacity: width * height))
        guard let provider = CGDataProvider(dataInfo: nil, data: memory, size: byteCount, releaseData: { _, data, size in
            RasterBufferPool.shared.release(UnsafeMutableRawPointer(mutating: data), byteCount: size)
        }) else {
            RasterBufferPool.shared.release(memory, byteCount: byteCount)
            return false
        }
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return false }
        context.saveGState()
        for clip in clips {
            context.addPath(clip.path)
            context.clip()
        }
        context.concatenate(ctm.inverted())
        context.interpolationQuality = .none
        context.draw(image, in: area)
        context.restoreGState()
        return true
    }

    private static func isStraight(_ command: RenderCommand) -> Bool {
        if case let .stroke(path, _, _) = command {
            if case .line? = path.primitive { return true }
            return path.elements.count == 2
        }
        return false
    }

    /// Where a line or a shape is, and perhaps a little more.
    private static func bounds(of command: RenderCommand) -> CGRect {
        let path: RenderPath, reach: Double
        switch command {
        case let .fill(shape, _, _):
            if case let .ellipse(r) = shape.primitive {
                return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            }
            (path, reach) = (shape, 0)
        case let .stroke(line, _, style):
            if case let .line(a, b) = line.primitive {
                let left = min(a.x, b.x), right = max(a.x, b.x), top = min(a.y, b.y), bottom = max(a.y, b.y)
                let r = style.width
                return CGRect(x: left - r, y: top - r, width: right - left + 2 * r, height: bottom - top + 2 * r)
            }
            if case let .ellipse(e) = line.primitive {
                let r = style.width * max(1, style.miterLimit)
                return CGRect(x: e.x - r, y: e.y - r, width: e.width + 2 * r, height: e.height + 2 * r)
            }
            (path, reach) = (line, style.width * (line.elements.count > 2 ? max(1, style.miterLimit) : 1))
        default: return .null
        }
        var left = Double.infinity, top = Double.infinity, right = -Double.infinity, bottom = -Double.infinity
        func add(_ point: RenderPoint) {
            left = min(left, point.x); right = max(right, point.x)
            top = min(top, point.y); bottom = max(bottom, point.y)
        }
        for element in path.elements {
            switch element {
            case let .move(point), let .line(point): add(point)
            case let .quad(control, end): add(control); add(end)
            case let .cubic(control1, control2, end): add(control1); add(control2); add(end)
            case .close: break
            }
        }
        guard left <= right else { return .null }
        return CGRect(x: left - reach, y: top - reach, width: right - left + 2 * reach, height: bottom - top + 2 * reach)
    }

    /// The ends of a thin straight line, and its dashes in pixels.
    private static func line(_ path: RenderPath, _ style: RenderStroke, scale: Double) -> (RenderPoint, RenderPoint, (on: Double, off: Double)?)? {
        guard style.lineCap == .butt, style.width * scale <= DrawingRaster.thinnestShape, style.dashPhase >= 0 else { return nil }
        let a: RenderPoint, b: RenderPoint
        if case let .line(p0, p1) = path.primitive {
            (a, b) = (p0, p1)
        } else {
            let elems = path.elements
            guard elems.count == 2, case let .move(p0) = elems[0], case let .line(p1) = elems[1] else { return nil }
            (a, b) = (p0, p1)
        }
        switch style.dash.count {
        case 0: return (a, b, nil)
        case 1 where style.dash[0] > 0: return (a, b, (style.dash[0] * scale, style.dash[0] * scale))
        case 2 where style.dash[0] > 0 && style.dash[1] > 0: return (a, b, (style.dash[0] * scale, style.dash[1] * scale))
        default: return nil
        }
    }

    /// The shape that a stroke fills.
    private static func outline(of path: RenderPath, _ style: RenderStroke) -> [RenderPath.Element] {
        let cap: CGLineCap = switch style.lineCap { case .butt: .butt; case .round: .round; case .square: .square }
        let join: CGLineJoin = switch style.lineJoin { case .miter: .miter; case .round: .round; case .bevel: .bevel }
        var line = path.cgPath
        if !style.dash.isEmpty { line = line.copy(dashingWithPhase: style.dashPhase, lengths: style.dash.map { CGFloat($0) }) }
        var elements: [RenderPath.Element] = []
        line.copy(strokingWithWidth: style.width, lineCap: cap, lineJoin: join, miterLimit: style.miterLimit).applyWithBlock { element in
            let points = element.pointee.points
            func point(_ index: Int) -> RenderPoint { RenderPoint(x: points[index].x, y: points[index].y) }
            switch element.pointee.type {
            case .moveToPoint: elements.append(.move(point(0)))
            case .addLineToPoint: elements.append(.line(point(0)))
            case .addQuadCurveToPoint: elements.append(.quad(control: point(0), end: point(1)))
            case .addCurveToPoint: elements.append(.cubic(control1: point(0), control2: point(1), end: point(2)))
            case .closeSubpath: elements.append(.close)
            @unknown default: break
            }
        }
        return elements
    }
}

/// Reuses recent raster backing buffers across frames to avoid per-frame `vm_allocate` / `madvise` churn on large canvases.
private final class RasterBufferPool: @unchecked Sendable {
    static let shared = RasterBufferPool()
    private let lock = NSLock()
    private var buffers: [(ptr: UnsafeMutableRawPointer, capacity: Int)] = []
    private static let maxCached = 2
    private static let maxBytes = 32 * 1024 * 1024

    func acquire(byteCount: Int) -> UnsafeMutableRawPointer? {
        guard byteCount > 0 else { return nil }
        lock.lock()
        var found: UnsafeMutableRawPointer?
        if let idx = buffers.firstIndex(where: { $0.capacity >= byteCount && $0.capacity <= byteCount * 2 }) {
            found = buffers.remove(at: idx).ptr
        }
        lock.unlock()
        if let ptr = found {
            memset(ptr, 0, byteCount)
            return ptr
        }
        return calloc(1, byteCount)
    }

    func release(_ ptr: UnsafeMutableRawPointer, byteCount: Int) {
        guard byteCount <= Self.maxBytes else { free(ptr); return }
        lock.lock()
        if buffers.count < Self.maxCached {
            buffers.append((ptr, byteCount))
            lock.unlock()
            return
        }
        // Evict the smallest buffer if this one is larger, otherwise drop this one.
        if let minIdx = buffers.indices.min(by: { buffers[$0].capacity < buffers[$1].capacity }),
           buffers[minIdx].capacity < byteCount {
            let evicted = buffers[minIdx].ptr
            buffers[minIdx] = (ptr, byteCount)
            lock.unlock()
            free(evicted)
            return
        }
        lock.unlock()
        free(ptr)
    }
}
#endif
