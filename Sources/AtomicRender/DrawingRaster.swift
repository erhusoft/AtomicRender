import Foundation
#if canImport(simd)
import simd
#endif

/// Many lines and shapes of plain colors, drawn one over another into an image of their own.
///
/// A drawing library goes over all of the rectangle around a line to mix it with what is behind. Here a line takes only
/// the pixels it touches, and the image is made in horizontal bands at the same time: each goes through all there is, in
/// order, and writes its own rows only, so that what comes out does not depend on how many there are.
///
/// Everything is told in pixels, from the top left corner. Colors are mixed as they are given, in 8 bits.
struct DrawingRaster {
    /// The straight line drawn thinner than this looks the same with its ends cut upright.
    static let thinnestShape = 3.0
    /// How many draw at the same time.
    static let workers = 4

    fileprivate struct Item {
        enum Kind { case line, shape, alternateShape, mask }
        var kind: Kind
        /// Its edges, or the line itself: four coordinates each. For a mask, which one it is.
        var first: Int
        var count: Int
        var color: RasterColor
        /// For a line or a mask, where its color with each part of a pixel covered is.
        var shades = 0
        var left, top, right, bottom: Float
        var width: Float = 0
        /// How long a line is drawn and then not, and how far into that it starts. Nothing is left out when `off` is 0.
        var on: Float = 0
        var off: Float = 0
        var phase: Float = 0
    }

    let width: Int
    let height: Int
    private var items: [Item] = []
    private var coordinates: [Float] = []
    private var shades: [UInt32] = []
    private var shadesOf: [RasterColor: Int] = [:]
    private var masks: [RasterMask] = []

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    var isEmpty: Bool { items.isEmpty }

    /// Adds a line from `a` to `b`, `width` pixels wide.
    mutating func addLine(from a: RenderPoint, to b: RenderPoint, width: Double, dash: (on: Double, off: Double)? = nil,
                          phase: Double = 0, color: RasterColor) {
        guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return }
        let reach = Float(width / 2 + 1), ax = Float(a.x), ay = Float(a.y), bx = Float(b.x), by = Float(b.y)
        var item = Item(kind: .line, first: coordinates.count, count: 1, color: color,
                        left: min(ax, bx) - reach, top: min(ay, by) - reach, right: max(ax, bx) + reach, bottom: max(ay, by) + reach)
        item.width = Float(width)
        if let dash { (item.on, item.off, item.phase) = (Float(dash.on), Float(dash.off), Float(phase)) }
        item.shades = shades(of: color)
        coordinates.append(ax); coordinates.append(ay); coordinates.append(bx); coordinates.append(by)
        append(item)
    }

    /// Where the color is with each part of a pixel covered.
    private mutating func shades(of color: RasterColor) -> Int {
        if let known = shadesOf[color] { return known }
        let first = shades.count
        shadesOf[color] = first
        for level in 0...255 { shades.append(color.covering(level)) }
        return first
    }

    /// Adds a color as strong as `mask` tells, drawn larger or smaller to fill a rectangle.
    mutating func add(_ mask: RasterMask, left: Double, top: Double, right: Double, bottom: Double, color: RasterColor) {
        guard left < right, top < bottom, right > 0, bottom > 0, left < Double(width), top < Double(height) else { return }
        var item = Item(kind: .mask, first: masks.count, count: 1, color: color, left: Float(left), top: Float(top), right: Float(right), bottom: Float(bottom))
        item.shades = shades(of: color)
        masks.append(mask)
        items.append(item)
    }

    @inline(__always)
    private static func addEdge(to point: RenderPoint, last: inout RenderPoint, item: inout Item, coordinates: inout [Float]) {
        let x = Float(point.x), y = Float(point.y)
        let lx = Float(last.x), ly = Float(last.y)
        coordinates.append(lx); coordinates.append(ly); coordinates.append(x); coordinates.append(y)
        if x < item.left { item.left = x }
        if lx < item.left { item.left = lx }
        if x > item.right { item.right = x }
        if lx > item.right { item.right = lx }
        if y < item.top { item.top = y }
        if ly < item.top { item.top = ly }
        if y > item.bottom { item.bottom = y }
        if ly > item.bottom { item.bottom = ly }
        item.count += 1
        last = point
    }

    /// Adds what is inside of a path, with each of its points where `place` tells.
    mutating func addShape(_ elements: [RenderPath.Element], rule: RenderFillRule, color: RasterColor, place: (RenderPoint) -> RenderPoint) {
        let first = coordinates.count
        var start = RenderPoint(x: 0, y: 0), last = start
        var item = Item(kind: rule == .evenOdd ? .alternateShape : .shape, first: first, count: 0, color: color,
                        left: .infinity, top: .infinity, right: -.infinity, bottom: -.infinity)
        /// How many lines are as good as a curve that bends by `bend`.
        @inline(__always)
        func pieces(_ bend: Double) -> Int { bend.isFinite ? min(200, max(1, Int((bend * 12).squareRoot().rounded(.up)))) : 1 }
        @inline(__always)
        func distance(_ a: RenderPoint, _ b: RenderPoint, _ c: RenderPoint) -> Double {
            hypot(a.x - 2 * b.x + c.x, a.y - 2 * b.y + c.y)
        }
        for element in elements {
            switch element {
            case let .move(point):
                if last != start { Self.addEdge(to: start, last: &last, item: &item, coordinates: &coordinates) }
                start = place(point)
                last = start
            case let .line(point):
                Self.addEdge(to: place(point), last: &last, item: &item, coordinates: &coordinates)
            case let .quad(control, end):
                let from = last, control = place(control), end = place(end), count = pieces(distance(from, control, end) / 3)
                for step in 1..<max(2, count) where step < count {
                    let t = Double(step) / Double(count), u = 1 - t
                    Self.addEdge(to: RenderPoint(x: u * u * from.x + 2 * u * t * control.x + t * t * end.x,
                                                 y: u * u * from.y + 2 * u * t * control.y + t * t * end.y),
                                 last: &last, item: &item, coordinates: &coordinates)
                }
                Self.addEdge(to: end, last: &last, item: &item, coordinates: &coordinates)
            case let .cubic(control1, control2, end):
                let from = last, a = place(control1), b = place(control2), end = place(end)
                let count = pieces(max(distance(from, a, b), distance(a, b, end)))
                for step in 1..<max(2, count) where step < count {
                    let t = Double(step) / Double(count), u = 1 - t
                    let (p, q, r, s) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
                    Self.addEdge(to: RenderPoint(x: p * from.x + q * a.x + r * b.x + s * end.x,
                                                 y: p * from.y + q * a.y + r * b.y + s * end.y),
                                 last: &last, item: &item, coordinates: &coordinates)
                }
                Self.addEdge(to: end, last: &last, item: &item, coordinates: &coordinates)
            case .close:
                if last != start { Self.addEdge(to: start, last: &last, item: &item, coordinates: &coordinates) }
            }
        }
        if last != start { Self.addEdge(to: start, last: &last, item: &item, coordinates: &coordinates) }
        guard item.count > 0, item.left.isFinite, item.top.isFinite, item.right.isFinite, item.bottom.isFinite else {
            coordinates.removeSubrange(first...)
            return
        }
        append(item)
    }

    private mutating func append(_ item: Item) {
        guard item.right > 0, item.bottom > 0, item.left < Float(width), item.top < Float(height) else {
            coordinates.removeSubrange(item.first...)
            return
        }
        items.append(item)
    }

    /// Draws all of it into `pixels`, `width` for each of the `height` rows: red, green, blue and alpha, in this order,
    /// the colors multiplied by their alpha.
    func draw(into pixels: UnsafeMutablePointer<UInt32>, bands: Int? = nil, workers: Int = Self.workers) {
        guard width > 0, height > 0, !items.isEmpty else { return }
        items.withUnsafeBufferPointer { items in
            coordinates.withUnsafeBufferPointer { coordinates in
                shades.withUnsafeBufferPointer { shades in
                    let band = RasterBand(pixels: pixels, width: width, items: items, coordinates: coordinates.baseAddress, shades: shades.baseAddress, masks: masks)
                    // Several for each one that draws, as some have more to draw and some go slower.
                    let workers = max(1, min(workers, ProcessInfo.processInfo.activeProcessorCount)), height = height
                    let count = max(1, min(bands ?? workers * 8, height / 16))
                    guard count > 1 else { return band.draw(0..<height) }
                    let next = NextBand(count: count)
                    DispatchQueue.concurrentPerform(iterations: min(workers, count)) { @Sendable _ in
                        while let index = next.take() { band.draw(height * index / count..<height * (index + 1) / count) }
                    }
                }
            }
        }
    }
}

/// Hands out the bands, each once.
private final class NextBand: @unchecked Sendable {
    private let lock = NSLock()
    private var index = 0
    private let count: Int

    init(count: Int) { self.count = count }

    func take() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard index < count else { return nil }
        index += 1
        return index - 1
    }
}

/// How much of a color there is at each place, from 0 to 255, by rows from the top.
final class RasterMask: @unchecked Sendable {
    let width: Int
    let height: Int
    fileprivate let levels: UnsafeMutablePointer<UInt8>

    init(width: Int, height: Int, level: (Int) -> UInt8) {
        (self.width, self.height) = (width, height)
        levels = .allocate(capacity: width * height)
        for index in 0..<width * height { levels[index] = level(index) }
    }

    deinit { levels.deallocate() }
}

/// A color to draw with: its components times its alpha, up to 65536.
struct RasterColor: Hashable {
    fileprivate var red, green, blue, alpha: UInt32

    /// The components are not multiplied by the alpha.
    init(red: Double, green: Double, blue: Double, alpha: Double) {
        let alpha = min(1, max(0, alpha)) * 65536
        func part(_ value: Double) -> UInt32 { UInt32((min(1, max(0, value)) * alpha).rounded()) }
        (self.red, self.green, self.blue, self.alpha) = (part(red), part(green), part(blue), part(1))
    }

    /// What it is over a pixel of which it covers `level` parts of 255.
    @inline(__always)
    fileprivate func covering(_ level: Int) -> UInt32 {
        let level = UInt32(level)
        func part(_ value: UInt32) -> UInt32 { (value &* level &+ 32768) >> 16 }
        return part(red) | part(green) << 8 | part(blue) << 16 | part(alpha) << 24
    }
}

/// Draws some of the rows. What it reads does not change meanwhile, and nobody else writes in its rows.
private struct RasterBand: @unchecked Sendable {
    let pixels: UnsafeMutablePointer<UInt32>
    let width: Int
    let items: UnsafeBufferPointer<DrawingRaster.Item>
    let coordinates: UnsafePointer<Float>?
    let shades: UnsafePointer<UInt32>?
    let masks: [RasterMask]

    func draw(_ rows: Range<Int>) {
        var cells: UnsafeMutablePointer<Float>?
        defer { cells?.deallocate() }
        for item in items {
            guard item.bottom > Float(rows.lowerBound), item.top < Float(rows.upperBound) else { continue }
            if item.kind == .line {
                drawLine(item, in: rows)
            } else if item.kind == .mask {
                drawMask(item, in: rows)
            } else {
                let room = cells ?? .allocate(capacity: rows.count * (width + 2))
                cells = room
                drawShape(item, in: rows, cells: room)
            }
        }
    }

    // MARK: Masks

    /// Between the places of the mask the levels go from one to the next.
    private func drawMask(_ item: DrawingRaster.Item, in rows: Range<Int>) {
        guard let shades else { return }
        let mask = masks[item.first], tones = shades + item.shades
        let top = max(rows.lowerBound, Int(item.top.rounded(.down))), bottom = min(rows.upperBound, Int(item.bottom.rounded(.up)))
        let left = Int(max(0, item.left.rounded(.down))), right = Int(min(Float(width), item.right.rounded(.up)))
        guard top < bottom, left < right else { return }
        let across = Float(mask.width) / (item.right - item.left), down = Float(mask.height) / (item.bottom - item.top)
        let last = Float(mask.width - 1), lowest = Float(mask.height - 1)
        let edge = SIMD4<Float>(repeating: last), next = SIMD4<Float>(0, 1, 2, 3) * across, start: Float = (0.5 - item.left) * across - 0.5
        withUnsafeTemporaryAllocation(of: Float.self, capacity: mask.width + 1) { (room: UnsafeMutableBufferPointer<Float>) -> Void in
            let line: UnsafeMutablePointer<Float> = room.baseAddress!
            for row in top..<bottom {
                let y = min(max((Float(row) + 0.5 - item.top) * down - 0.5, 0), lowest), above = Int(y), part = y - Float(above)
                let a = mask.levels + above * mask.width, b = mask.levels + min(above + 1, mask.height - 1) * mask.width
                for column in 0..<mask.width {
                    let one = Float(a[column]), other = Float(b[column])
                    line[column] = one + (other - one) * part
                }
                line[mask.width] = line[mask.width - 1]
                let pixels: UnsafeMutablePointer<UInt32> = pixels + row * width
                var column = left
                while column + 4 <= right {
                    let x: SIMD4<Float> = least(greatest(next + (Float(column) * across + start), .zero), edge)
                    let before: SIMD4<Int32> = whole(x), part: SIMD4<Float> = x - SIMD4<Float>(before)
                    let from = SIMD4<Float>(line[Int(before.x)], line[Int(before.y)], line[Int(before.z)], line[Int(before.w)])
                    let to = SIMD4<Float>(line[Int(before.x) + 1], line[Int(before.y) + 1], line[Int(before.z) + 1], line[Int(before.w) + 1])
                    let levels: SIMD4<Int32> = whole(from + (to - from) * part + 0.5)
                    let colors = SIMD4<UInt32>(tones[Int(levels.x)], tones[Int(levels.y)], tones[Int(levels.z)], tones[Int(levels.w)])
                    let four = UnsafeMutableRawPointer(pixels + column)
                    four.storeBytes(of: Self.mixed(colors, over: four.loadUnaligned(as: SIMD4<UInt32>.self)), as: SIMD4<UInt32>.self)
                    column += 4
                }
                while column < right {
                    let x = min(max(Float(column) * across + start, 0), last), before = Int(x)
                    let level: Float = line[before] + (line[before + 1] - line[before]) * (x - Float(before))
                    Self.mix(tones[Int(level + 0.5)], over: pixels + column)
                    column += 1
                }
            }
        }
    }

    // MARK: Shapes

    /// Each edge adds to the pixels it crosses the area it leaves on their right; adding these up along a row tells how
    /// much of each pixel is inside.
    private func drawShape(_ item: DrawingRaster.Item, in rows: Range<Int>, cells: UnsafeMutablePointer<Float>) {
        let top = max(rows.lowerBound, Int(item.top.rounded(.down))), bottom = min(rows.upperBound, Int(item.bottom.rounded(.up)))
        let left = Int(max(0, item.left.rounded(.down))), right = Int(min(Float(width), item.right.rounded(.up)))
        guard let coordinates, top < bottom, left < right else { return }
        let stride = right - left + 2
        cells.update(repeating: 0, count: (bottom - top) * stride)
        for index in 0..<item.count {
            let edge = coordinates + item.first + index * 4
            add((edge[0], edge[1]), (edge[2], edge[3]), to: cells, stride: stride, left: Float(left), right: Float(right), top: top, bottom: bottom)
        }
        let color = item.color, isAlternate = item.kind == .alternateShape
        for row in top..<bottom {
            let cells = cells + (row - top) * stride, pixels = pixels + row * width + left
            var sum: Float = 0, last = 0, shade: UInt32 = 0, column = 0
            while column < right - left {
                sum += cells[column]
                defer { column += 1 }
                var inside = min(abs(sum), isAlternate ? .infinity : 1)
                if isAlternate { inside = 1 - abs(1 - inside.truncatingRemainder(dividingBy: 2)) }
                let level = Int(inside * 255 + 0.5)
                guard level > 0 else { continue }
                if level != last { (last, shade) = (level, color.covering(level)) }
                Self.mix(shade, over: pixels + column)
                // Between two edges all are covered the same.
                var end = column + 1
                while end + 8 <= right - left, UnsafeRawPointer(cells + end).loadUnaligned(as: SIMD8<UInt32>.self) == .zero { end += 8 }
                guard end > column + 1 else { continue }
                Self.mix(shade, over: pixels + column + 1, count: end - column - 1)
                column = end - 1
            }
        }
    }

    @inline(__always)
    private func add(_ a: (Float, Float), _ b: (Float, Float), to cells: UnsafeMutablePointer<Float>, stride: Int,
                     left: Float, right: Float, top: Int, bottom: Int) {
        guard a.1 != b.1 else { return }
        let direction: Float = a.1 < b.1 ? 1 : -1
        let (ax, ay, bx, by) = a.1 < b.1 ? (a.0, a.1, b.0, b.1) : (b.0, b.1, a.0, a.1)
        let first = Int(max(Float(top), ay.rounded(.down))), end = Int(min(Float(bottom), by.rounded(.up)))
        guard first < end else { return }
        let slope = (bx - ax) / (by - ay)
        for row in first..<end {
            let from = max(ay, Float(row)), to = min(by, Float(row + 1))
            guard to > from else { continue }
            let xTop = ax + (from - ay) * slope, span = (to - from) * slope, xBottom = xTop + span
            let cells = cells + (row - top) * stride, height = (to - from) * direction
            if min(xTop, xBottom) >= left, max(xTop, xBottom) <= right {
                add(from: xTop - left, to: xBottom - left, height: height, to: cells)
                continue
            }
            // What is past the left covers the whole row, and what is past the right nothing of it.
            var cuts: (Float, Float) = (1, 1)
            if (xTop - left) * (xBottom - left) < 0 { cuts.0 = (left - xTop) / span }
            if (xTop - right) * (xBottom - right) < 0 { cuts.1 = (right - xTop) / span }
            if cuts.0 > cuts.1 { swap(&cuts.0, &cuts.1) }
            for (start, end) in [(0, cuts.0), (cuts.0, cuts.1), (cuts.1, 1)] where end > start {
                var x0 = xTop + span * start, x1 = xTop + span * end
                let middle = (x0 + x1) / 2
                if middle >= right { continue }
                if middle <= left { (x0, x1) = (left, left) }
                add(from: min(max(x0, left), right) - left, to: min(max(x1, left), right) - left, height: height * (end - start), to: cells)
            }
        }
    }

    /// Adds a piece of an edge in one row, `height` tall.
    @inline(__always)
    private func add(from a: Float, to b: Float, height: Float, to cells: UnsafeMutablePointer<Float>) {
        let x0 = min(a, b), x1 = max(a, b), start = x0.rounded(.down), end = x1.rounded(.up)
        let first = Int(start), last = Int(end)
        if last <= first + 1 {
            let part = height * (0.5 * (a + b) - start)
            cells[first] += height - part
            cells[first + 1] += part
            return
        }
        let s = 1 / (x1 - x0), into = 1 - (x0 - start), out = x1 - end + 1
        let a0 = 0.5 * s * into * into, am = 0.5 * s * out * out
        cells[first] += height * a0
        if last == first + 2 {
            cells[first + 1] += height * (1 - a0 - am)
        } else {
            let a1 = s * (0.5 + into)
            cells[first + 1] += height * (a1 - a0)
            for cell in first + 2..<last - 1 { cells[cell] += height * s }
            cells[last - 1] += height * (1 - a1 - Float(last - first - 3) * s - am)
        }
        cells[last] += height * am
    }

    // MARK: Lines

    /// Goes along the line by columns, or by rows when it is steep, and shares its thickness among the pixels across it.
    private func drawLine(_ item: DrawingRaster.Item, in rows: Range<Int>) {
        guard let shades, let coordinates else { return }
        let line = coordinates + item.first, tones = shades + item.shades
        let isSteep = abs(line[2] - line[0]) < abs(line[3] - line[1])
        var (a0, b0, a1, b1) = isSteep ? (line[1], line[0], line[3], line[2]) : (line[0], line[1], line[2], line[3])
        let isBackward = a0 > a1
        if isBackward { (a0, b0, a1, b1) = (a1, b1, a0, b0) }
        let long = a1 - a0
        guard long > 1e-4 else { return }
        let slope = (b1 - b0) / long, longer = (1 + slope * slope).squareRoot(), length = long * longer
        let half = item.width * longer / 2
        // The rows are those of the band, and the columns those of the image.
        let along = isSteep ? rows : 0..<width, across = isSteep ? 0..<width : rows
        var from = max(a0, Float(along.lowerBound)), to = min(a1, Float(along.upperBound))
        if abs(slope) > 1e-6 {
            let x = a0 + (Float(across.lowerBound) - half - 1 - b0) / slope, y = a0 + (Float(across.upperBound) + half + 1 - b0) / slope
            from = max(from, min(x, y).rounded(.down)); to = min(to, max(x, y).rounded(.up))
        }
        guard from < to else { return }
        let first = Int(from.rounded(.down)), end = Int(to.rounded(.up))
        let step = isSteep ? width : 1, side = isSteep ? 1 : width
        let period = item.on + item.off, isDashed = item.off > 0 && period > 0
        /// How much is drawn of the first `distance` of the pattern.
        func drawn(_ distance: Float) -> Float {
            let whole = (distance / period).rounded(.down)
            return whole * item.on + min(distance - whole * period, item.on)
        }
        // How far the center moves in a column drawn from side to side, and what adds up its borders.
        let moves = abs(slope), isMoving = moves > 0.01, shorter = isMoving ? 1 / moves : 0
        let lowestPlace = across.lowerBound, highestPlace = across.upperBound
        for position in first..<end {
            let start = max(a0, Float(position)), stop = min(a1, Float(position + 1))
            guard stop > start else { continue }
            var part = stop - start
            let isWhole = part == 1
            if isDashed {
                var s0 = (start - a0) * longer, s1 = (stop - a0) * longer
                if isBackward { (s0, s1) = (length - s1, length - s0) }
                part = (drawn(s1 + item.phase) - drawn(s0 + item.phase)) / longer
                guard part > 0.002 else { continue }
            }
            let center = b0 + slope * ((start + stop) / 2 - a0), move = isWhole ? moves : moves * (stop - start)
            let before = center - move / 2, after = center + move / 2
            let lowest = max(lowestPlace, Int((before - half).rounded(.down))), highest = min(highestPlace, Int((after + half).rounded(.up)))
            guard lowest < highest else { continue }
            var pixel = pixels + position * step + lowest * side
            var place = lowest
            while place < highest {
                // Four pixels across the line at a time.
                let places = Float(place) + SIMD4<Float>(0, 1, 2, 3)
                let covered: SIMD4<Float>
                if isMoving, isWhole || move > 0.01 {
                    // The borders of the line move while it goes through the column: added up from one end to the other.
                    let sums = Self.sum(after + half - places) - Self.sum(before + half - places)
                        - Self.sum(after - half - places) + Self.sum(before - half - places)
                    covered = sums * (isWhole ? shorter : 1 / move)
                } else {
                    covered = least(greatest(center + half - places, .zero), .one) - least(greatest(center - half - places, .zero), .one)
                }
                let levels = whole(least(greatest(covered, .zero), .one) * (part * 255) + 0.5)
                if place + 4 <= highestPlace {
                    // Those that are not covered stay as they are.
                    let colors = SIMD4(tones[Int(levels.x)], tones[Int(levels.y)], tones[Int(levels.z)], tones[Int(levels.w)])
                    if isSteep {
                        let four = UnsafeMutableRawPointer(pixel)
                        four.storeBytes(of: Self.mixed(colors, over: four.loadUnaligned(as: SIMD4<UInt32>.self)), as: SIMD4<UInt32>.self)
                    } else {
                        let four = Self.mixed(colors, over: SIMD4(pixel[0], pixel[side], pixel[2 * side], pixel[3 * side]))
                        (pixel[0], pixel[side], pixel[2 * side], pixel[3 * side]) = (four.x, four.y, four.z, four.w)
                    }
                    pixel += 4 * side
                    place += 4
                    continue
                }
                let left = highest - place
                if levels.x > 0 { Self.mix(tones[Int(levels.x)], over: pixel) }
                if left > 1, levels.y > 0 { Self.mix(tones[Int(levels.y)], over: pixel + side) }
                if left > 2, levels.z > 0 { Self.mix(tones[Int(levels.z)], over: pixel + 2 * side) }
                if left > 3, levels.w > 0 { Self.mix(tones[Int(levels.w)], over: pixel + 3 * side) }
                pixel += 4 * side
                place += 4
            }
        }
    }

    /// How much of the pixels is before a border that comes from far on the left up to `end`, all added up.
    @inline(__always)
    private static func sum(_ end: SIMD4<Float>) -> SIMD4<Float> {
        let inside = least(greatest(end, .zero), .one)
        return inside * inside * 0.5 + greatest(end - 1, .zero)
    }

    // MARK: Colors

    private static func mix(_ color: UInt32, over pixels: UnsafeMutablePointer<UInt32>, count: Int) {
        let rest = 255 - color >> 24
        guard rest > 0 else { return pixels.update(repeating: color, count: count) }
        for index in 0..<count {
            let old = pixels[index]
            var even = (old & 0x00FF_00FF) &* rest &+ 0x0080_0080
            even = ((even &+ ((even >> 8) & 0x00FF_00FF)) >> 8) & 0x00FF_00FF
            var odd = ((old >> 8) & 0x00FF_00FF) &* rest &+ 0x0080_0080
            odd = (odd &+ ((odd >> 8) & 0x00FF_00FF)) & 0xFF00_FF00
            pixels[index] = color &+ (even | odd)
        }
    }

    /// The same for four pixels, each with its color.
    @inline(__always)
    private static func mixed(_ colors: SIMD4<UInt32>, over old: SIMD4<UInt32>) -> SIMD4<UInt32> {
        let rest = 255 &- colors &>> 24, half = SIMD4<UInt32>(repeating: 0x0080_0080), low = SIMD4<UInt32>(repeating: 0x00FF_00FF)
        var even = (old & low) &* rest &+ half
        even = ((even &+ ((even &>> 8) & low)) &>> 8) & low
        var odd = ((old &>> 8) & low) &* rest &+ half
        odd = (odd &+ ((odd &>> 8) & low)) & SIMD4(repeating: 0xFF00_FF00)
        return colors &+ (even | odd)
    }

    @inline(__always)
    private static func mix(_ color: UInt32, over pixel: UnsafeMutablePointer<UInt32>) {
        let rest = 255 - color >> 24, old = pixel.pointee
        guard rest > 0, old != 0 else { pixel.pointee = color; return }
        // Each channel times `rest / 255`, rounded.
        var even = (old & 0x00FF_00FF) &* rest &+ 0x0080_0080
        even = ((even &+ ((even >> 8) & 0x00FF_00FF)) >> 8) & 0x00FF_00FF
        var odd = ((old >> 8) & 0x00FF_00FF) &* rest &+ 0x0080_0080
        odd = (odd &+ ((odd >> 8) & 0x00FF_00FF)) & 0xFF00_FF00
        pixel.pointee = color &+ (even | odd)
    }
}

// Each is a single instruction, which those of the standard library are not.
#if canImport(simd)
@inline(__always) private func least(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> { simd_min(a, b) }
@inline(__always) private func greatest(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> { simd_max(a, b) }
@inline(__always) private func whole(_ a: SIMD4<Float>) -> SIMD4<Int32> { simd_int(a) }
#else
@inline(__always) private func least(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> { pointwiseMin(a, b) }
@inline(__always) private func greatest(_ a: SIMD4<Float>, _ b: SIMD4<Float>) -> SIMD4<Float> { pointwiseMax(a, b) }
@inline(__always) private func whole(_ a: SIMD4<Float>) -> SIMD4<Int32> { SIMD4<Int32>(a) }
#endif
