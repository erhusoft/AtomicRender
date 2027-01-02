// What a list draws differently from the one before it, so that only that is drawn again.

extension RenderDisplayList {
    /// Where this list draws something else than `old`, inside of `bounds`: rectangles on whole pixels, `pixelScale` to a
    /// point. None when both draw the same, and `bounds` alone when most of it changes.
    ///
    /// Drawing in each of them what ``part(in:extent:)`` gives, over nothing, leaves the same pixels as drawing the whole
    /// list. `extent` is where a text set in a rectangle draws, which may be more than that.
    public func changes(from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double = 1,
                        extent: @escaping RenderTextExtent = RenderText.extent(of:in:)) -> [RenderRect] {
        changes(from: old, in: bounds, pixelScale: pixelScale, extent: extent, isWhole: \.isIndivisible)
    }

    /// As `changes(from:in:pixelScale:extent:)`, where `isWhole` says what opens a group, or is a drawing, that is drawn
    /// whole or not at all.
    func changes(from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double, extent: @escaping RenderTextExtent,
                 isWhole: (RenderCommand) -> Bool) -> [RenderRect] {
        var comparison = Comparison(old: old.commands, new: commands, extent: extent)
        comparison.run()
        guard !comparison.region.rects.isEmpty else { return [] }
        /// The pixels `rect` touches, and one more around, that is in `bounds`.
        func onPixels(_ rect: RenderRect) -> RenderRect? {
            let left = max(bounds.x, ((rect.x * pixelScale).rounded(.down) - 1) / pixelScale)
            let top = max(bounds.y, ((rect.y * pixelScale).rounded(.down) - 1) / pixelScale)
            let right = min(bounds.x + bounds.width, ((rect.right * pixelScale).rounded(.up) + 1) / pixelScale)
            let bottom = min(bounds.y + bounds.height, ((rect.bottom * pixelScale).rounded(.up) + 1) / pixelScale)
            guard right > left, bottom > top else { return nil }
            return RenderRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        var rects = comparison.region.rects.compactMap(onPixels)
        // What cannot be drawn in part is drawn whole, which may reach another.
        var whole = indivisible(extent: extent, isWhole: isWhole).compactMap(onPixels)
        var isGrowing = true
        while isGrowing {
            isGrowing = false
            whole.removeAll { group in
                guard let index = rects.firstIndex(where: { $0.meets(group) }) else { return false }
                rects[index] = rects[index].union(group)
                isGrowing = true
                return true
            }
        }
        var region = RenderRegion()
        for rect in rects { region.add(rect) }
        region.joinNeighbors()
        let share = region.rects.reduce(0) { $0 + $1.width * $1.height } / (bounds.width * bounds.height)
        return share > 0.8 ? [bounds] : region.rects
    }

    /// What of the list draws in `rect`, along with what applies to it.
    public func part(in rect: RenderRect, extent: @escaping RenderTextExtent = RenderText.extent(of:in:)) -> RenderDisplayList {
        part(in: [rect], extent: extent)
    }

    /// What of the list draws in any of `rects`, along with what applies to it.
    func part(in rects: [RenderRect], extent: @escaping RenderTextExtent = RenderText.extent(of:in:)) -> RenderDisplayList {
        var place = RenderPlace(extent: extent)
        var kept: [RenderCommand] = []
        var open: [(start: Int, isKept: Bool)] = []
        for command in commands {
            if command.opensScope {
                open.append((kept.count, place.reachesAll(command)))
                kept.append(command)
            } else if command.closesScope {
                guard let last = open.popLast() else { return self }
                if last.isKept {
                    kept.append(command)
                    if !open.isEmpty { open[open.count - 1].isKept = true }
                } else {
                    kept.removeSubrange(last.start...)
                }
            } else if command.changesState {
                kept.append(command)
            } else if let area = place.area(of: command), rects.contains(where: { area.meets($0) }) {
                kept.append(command)
                if !open.isEmpty { open[open.count - 1].isKept = true }
            }
            place.pass(command)
        }
        return open.isEmpty ? RenderDisplayList(commands: kept) : self
    }

    /// Where things are drawn that come out different, if only by a little, when a part of them is left out.
    private func indivisible(extent: @escaping RenderTextExtent, isWhole: (RenderCommand) -> Bool) -> [RenderRect] {
        guard commands.contains(where: isWhole) else { return [] }
        var place = RenderPlace(extent: extent)
        var found: [RenderRect] = []
        // How many scopes are open in the group being gone through, and all that is drawn in it.
        var depth = 0
        var area: RenderRect?
        for command in commands {
            if depth > 0 {
                if command.opensScope { depth += 1 } else if command.closesScope { depth -= 1 }
                if let more = place.area(of: command) { area = area?.union(more) ?? more }
                if depth == 0, let area { found.append(area) }
            } else if isWhole(command) {
                if command.opensScope {
                    (depth, area) = (1, nil)
                } else if let alone = place.area(of: command) {
                    found.append(alone)
                }
            }
            place.pass(command)
        }
        return found
    }
}

/// A few rectangles that cover all that was added.
private struct RenderRegion {
    private(set) var rects: [RenderRect] = []

    mutating func add(_ rect: RenderRect) {
        guard rect.width > 0, rect.height > 0, !contains(rect) else { return }
        rects.removeAll { rect.contains($0) }
        rects.append(rect)
        while rects.count > 4 { joinNearest() }
    }

    func contains(_ rect: RenderRect) -> Bool { rects.contains { $0.contains(rect) } }

    /// How much more would be covered with both as one.
    private func cost(_ a: Int, _ b: Int) -> Double {
        let all = rects[a].union(rects[b])
        return all.width * all.height - rects[a].width * rects[a].height - rects[b].width * rects[b].height
    }

    private mutating func join(_ a: Int, _ b: Int) {
        let all = rects[a].union(rects[b])
        // Rounding may leave them a bit out of what holds both.
        rects = rects.indices.filter { $0 != a && $0 != b && !all.contains(rects[$0]) }.map { rects[$0] } + [all]
    }

    private mutating func joinNearest() {
        var best = (a: 0, b: 1, cost: Double.infinity)
        for a in rects.indices {
            for b in rects.indices where b > a {
                let cost = cost(a, b)
                if cost < best.cost { best = (a, b, cost) }
            }
        }
        join(best.a, best.b)
    }

    /// Makes one of those that are drawn sooner together than apart.
    mutating func joinNeighbors() {
        var isJoining = true
        while isJoining {
            isJoining = false
            search: for a in rects.indices {
                for b in rects.indices where b > a {
                    let apart = rects[a].width * rects[a].height + rects[b].width * rects[b].height
                    guard cost(a, b) <= max(400, apart * 0.1) else { continue }
                    join(a, b)
                    isJoining = true
                    break search
                }
            }
        }
    }
}

/// Goes through two lists side by side, and finds where what is in only one of them is drawn.
///
/// The commands both have, in the same order and with the same around them, draw the same; so nothing changes where only
/// those draw.
private struct Comparison {
    let old: [RenderCommand]
    let new: [RenderCommand]
    /// What applies to the commands that come next, which is the same in both lists.
    private var place: RenderPlace
    private(set) var region = RenderRegion()

    init(old: [RenderCommand], new: [RenderCommand], extent: @escaping RenderTextExtent) {
        self.old = old
        self.new = new
        place = RenderPlace(extent: extent)
    }

    /// How many things ahead in each list one is searched for that both have.
    private static let window = 8

    mutating func run() {
        var i = 0, j = 0
        // How many things in a row were in only one of the lists, inside of the same scope.
        var misses = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                if old[i].opensScope || old[i].closesScope { misses = 0 }
                place.pass(old[i])
                i += 1
                j += 1
                continue
            }
            let oldEnds = i == old.count || old[i].closesScope, newEnds = j == new.count || new[j].closesScope
            if oldEnds, newEnds {
                // They are not closed as they were opened.
                region.add(.everywhere)
                return
            }
            let around = place.visible
            let isCovered = around.map { region.contains($0) } ?? false
            if isCovered || oldEnds || newEnds || old[i].changesState || new[j].changesState || misses >= 24 && around != nil {
                // The rest of the scope.
                let oldEnd = oldEnds ? i : Self.scopeEnd(from: i, in: old), newEnd = newEnds ? j : Self.scopeEnd(from: j, in: new)
                if !isCovered {
                    if misses >= 24, let around { region.add(around) } else {
                        add(i..<oldEnd, of: old)
                        add(j..<newEnd, of: new)
                    }
                }
                (i, j) = (oldEnd, newEnd)
                continue
            }
            let oldStarts = Self.starts(from: i, in: old, count: misses < 4 ? Self.window : 2)
            let newStarts = Self.starts(from: j, in: new, count: misses < 4 ? Self.window : 2)
            var next: (Int, Int)?
            search: for distance in 1..<oldStarts.count + newStarts.count {
                // First those that take as many from each.
                for a in (0...distance).sorted(by: { abs($0 * 2 - distance) < abs($1 * 2 - distance) }) {
                    let b = distance - a
                    guard a < oldStarts.count, b < newStarts.count, isSame(oldStarts[a], newStarts[b]) else { continue }
                    next = (oldStarts[a], newStarts[b])
                    break search
                }
            }
            if next == nil { misses += 1 } else { misses = 0 }
            let end = next ?? (Self.end(of: i, in: old), Self.end(of: j, in: new))
            add(i..<end.0, of: old)
            add(j..<end.1, of: new)
            (i, j) = end
        }
    }

    /// Whether the things that begin there look alike by how they begin.
    private func isSame(_ i: Int, _ j: Int) -> Bool {
        guard old[i] == new[j] else { return false }
        guard old[i].opensScope else { return true }
        for step in 1...2 {
            guard i + step < old.count, j + step < new.count else { return false }
            guard old[i + step] == new[j + step] else { return false }
            if old[i + step].closesScope { return true }
        }
        return true
    }

    /// Adds where the commands at `range` draw.
    private mutating func add(_ range: Range<Int>, of commands: [RenderCommand]) {
        var place = place
        for command in commands[range] {
            if command.opensScope, place.reachesAll(command), let all = place.area(over: .everywhere) { region.add(all) }
            if let area = place.area(of: command) { region.add(area) }
            place.pass(command)
        }
    }

    /// The place after the command at `index`, or after all that is in the scope it opens.
    private static func end(of index: Int, in commands: [RenderCommand]) -> Int {
        guard commands[index].opensScope else { return index + 1 }
        return min(scopeEnd(from: index + 1, in: commands) + 1, commands.count)
    }

    /// Where the scope that `index` is in ends.
    private static func scopeEnd(from index: Int, in commands: [RenderCommand]) -> Int {
        var depth = 0
        for other in index..<commands.count {
            if commands[other].opensScope { depth += 1 } else if commands[other].closesScope {
                if depth == 0 { return other }
                depth -= 1
            }
        }
        return commands.count
    }

    /// Where the next things of the scope begin, up to one that changes how those after it are drawn.
    private static func starts(from index: Int, in commands: [RenderCommand], count: Int) -> [Int] {
        var starts: [Int] = [], next = index
        while starts.count < count, next < commands.count, !commands[next].closesScope, !commands[next].changesState {
            starts.append(next)
            next = end(of: next, in: commands)
        }
        return starts
    }
}

extension RenderDisplayList {
    /// Where all that is in the scope that the command at `index` opens is drawn, in the coordinates around it; `nil` when it
    /// may be anywhere.
    func area(inScopeAt index: Int, extent: @escaping RenderTextExtent) -> RenderRect? {
        var place = RenderPlace(extent: extent), depth = 0
        var all: RenderRect?
        for command in commands[(index + 1)...] {
            if command.opensScope {
                if place.reachesAll(command) { return nil }
                depth += 1
            } else if command.closesScope {
                if depth == 0 { break }
                depth -= 1
            } else if let area = place.area(of: command) {
                all = all?.union(area) ?? area
            }
            place.pass(command)
        }
        guard let all else { return RenderRect(x: 0, y: 0, width: 0, height: 0) }
        return all.width < 1e6 && all.height < 1e6 ? all : nil
    }
}

/// Where what the commands of a list draw ends up, going through them in order.
private struct RenderPlace {
    /// A shadow or a blur, which take what is drawn inside further, and the clip around them.
    private struct Spread {
        var reach: Double
        var clip: RenderRect?
    }

    private struct State {
        var transform = RenderTransform()
        var clip: RenderRect?
        var spreads: [Spread] = []
        /// Whether what is drawn also changes what is behind and around it.
        var reachesAll = false
        /// Where all that is inside is drawn, when its own place says nothing of it.
        var projected: RenderRect?
    }

    private var state = State()
    private var outer: [State] = []
    private let extent: RenderTextExtent

    init(extent: @escaping RenderTextExtent) { self.extent = extent }

    /// What the clips let through, when there are any.
    var visible: RenderRect? { state.clip == nil && state.spreads.isEmpty ? nil : area(over: .everywhere) }

    mutating func pass(_ command: RenderCommand) {
        switch command {
        case .fill, .stroke, .text, .glyphs, .control, .image, .opacity:
            break
        case .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter:
            if let last = outer.popLast() { state = last }
        case let .transform(transform):
            state.transform = transform.concatenating(state.transform)
        case let .clip(path, _), let .clipAliased(path, _):
            clip(to: path.bounds ?? RenderRect(x: 0, y: 0, width: 0, height: 0))
        case let .clipToMask(_, bounds):
            clip(to: bounds)
        case let .blend(mode):
            state.reachesAll = mode.reachesAll
        case .save:
            outer.append(state)
        case let .beginLayer(_, shadow, _):
            open()
            // The offset turns with what casts the shadow.
            if let shadow { spread(shadow.blur * 1.5 + (shadow.offset.x * shadow.offset.x + shadow.offset.y * shadow.offset.y).squareRoot()) }
        case .beginBlend:
            open()
        case let .beginMask(_, bounds), let .beginColorMatrix(_, bounds):
            open()
            clip(to: bounds)
        case let .beginBlur(radius, _):
            open()
            spread(radius * 3)
        case let .beginFilter(filter, bounds):
            open()
            guard state.projected == nil else { break }
            if case let .shadow(_, _, options) = filter, options.contains(.inverted) {
                fill(.everywhere)
            } else if filter.isBounded {
                // A function may color all of it for anything that is inside.
                fill(bounds.insetBy(-filter.reach).applying(state.transform))
            } else {
                spread(filter.reach)
            }
        case let .beginProjection(projection, bounds):
            open()
            if state.projected == nil { fill(projection.area(of: bounds)?.applying(state.transform) ?? .everywhere) }
        }
    }

    /// Takes all that follows as drawn over all of `area`.
    private mutating func fill(_ area: RenderRect) {
        state.projected = area
        state.spreads.append(Spread(reach: 0, clip: state.clip))
        state.clip = nil
    }

    private mutating func open() {
        outer.append(state)
        state.reachesAll = false
    }

    private mutating func clip(to rect: RenderRect) {
        // What is inside of a projection is cut before it is moved.
        guard state.projected == nil else { return }
        let rect = rect.applying(state.transform)
        state.clip = state.clip?.intersection(rect) ?? rect
    }

    private mutating func spread(_ distance: Double) {
        state.spreads.append(Spread(reach: distance * state.transform.scale + 2, clip: state.clip))
        state.clip = nil
    }

    /// Whether a scope changes more than where something is drawn inside of it.
    func reachesAll(_ command: RenderCommand) -> Bool {
        if state.reachesAll { return true }
        if case let .beginBlend(mode) = command { return mode.reachesAll }
        return false
    }

    /// Where `command` draws, on the target; `nil` when nothing is seen of it.
    func area(of command: RenderCommand) -> RenderRect? {
        guard let rect = command.area(extent) else { return nil }
        return area(over: state.reachesAll ? .everywhere : (state.projected ?? rect.applying(state.transform)))
    }

    /// What is seen of something drawn in `rect` on the target.
    func area(over rect: RenderRect) -> RenderRect? {
        var rect = rect
        func isCut(by clip: RenderRect?) -> Bool {
            if let clip { rect = rect.intersection(clip) }
            return !(rect.width > 0 && rect.height > 0)
        }
        if isCut(by: state.clip) { return nil }
        for spread in state.spreads.reversed() {
            rect = rect.insetBy(-spread.reach)
            if isCut(by: spread.clip) { return nil }
        }
        return rect
    }
}

extension RenderCommand {
    var opensScope: Bool {
        switch self {
        case .save, .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter: true
        default: false
        }
    }

    var closesScope: Bool {
        switch self {
        case .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter: true
        default: false
        }
    }

    /// Whether it applies to what follows in its scope.
    var changesState: Bool {
        switch self {
        case .transform, .clip, .clipAliased, .clipToMask, .opacity, .blend: true
        default: false
        }
    }

    /// Whether it has to be drawn whole to come out the same. The shadow and the blur of what is left out would be missing,
    /// and the wedges of a conic gradient depend on how much of it is seen.
    var isIndivisible: Bool {
        switch self {
        case let .beginLayer(_, shadow, _): shadow != nil
        case .beginBlur, .beginFilter, .beginProjection: true
        case .fill(_, .conicGradient, _), .stroke(_, .conicGradient, _): true
        case .fill(_, .shader, _), .stroke(_, .shader, _): true
        case let .text(text, _): text.gradient.map { switch $0.paint { case .conicGradient, .shader: true; default: false } } ?? false
        default: false
        }
    }

    /// Where it draws in its own coordinates, and maybe a bit around; `nil` for what draws nothing.
    func area(_ extent: RenderTextExtent) -> RenderRect? {
        switch self {
        case let .fill(path, _, _):
            return path.bounds
        case let .stroke(path, _, style):
            // Sharp corners reach further than half of the width.
            let isSharp = style.lineJoin == .miter && path.elements.count > 2
            return path.bounds?.insetBy(-style.width * (isSharp ? max(1, style.miterLimit / 2) : 1))
        case let .text(text, rect):
            return extent(text, rect)
        case let .glyphs(glyphs, place):
            guard glyphs.lines.lines.indices.contains(glyphs.line) else { return nil }
            let line = glyphs.lines.lines[glyphs.line]
            let left = line.runs.map(\.x).min() ?? line.x, right = line.runs.map { $0.x + $0.width }.max() ?? line.x + line.width
            return RenderRect(x: place.x + left, y: place.y + line.baseline - line.ascent, width: right - left,
                              height: line.ascent + line.descent).insetBy(-glyphs.lines.text.reach)
        case let .control(_, rect):
            return rect.insetBy(-RenderControl.reach)
        case let .image(image, rect):
            guard let ink = image.symbolInk else { return rect.insetBy(-2) }
            return rect.union(RenderRect(x: rect.x + ink.x * rect.width, y: rect.y + ink.y * rect.height,
                                         width: ink.width * rect.width, height: ink.height * rect.height)).insetBy(-2)
        default:
            return nil
        }
    }
}

/// Where a text that is set in a rectangle draws.
public typealias RenderTextExtent = (RenderText, RenderRect) -> RenderRect

extension RenderText {
    /// Where `text` draws in `rect` as far as it can be told without its fonts, when it fits there.
    public static func extent(of text: RenderText, in rect: RenderRect) -> RenderRect { rect.insetBy(-text.reach) }

    /// How far around its rectangle its letters may be drawn.
    var reach: Double {
        max(12, runs.reduce(fontSize) { max($0, $1.fontSize ?? 0, abs($1.baselineOffset ?? 0) + fontSize) })
    }
}

extension RenderBlendMode {
    /// Whether it also changes what is behind where nothing is drawn.
    var reachesAll: Bool {
        switch self {
        case .sourceIn, .sourceOut, .destinationIn, .destinationAtop, .copy, .clear: true
        default: false
        }
    }
}

private extension RenderPath {
    /// A rectangle that holds all its points, those that only pull from its curves too; `nil` without any.
    var bounds: RenderRect? {
        if let primitive {
            switch primitive {
            case .ellipse(let r): return r
            case .line(let a, let b):
                let left = min(a.x, b.x), right = max(a.x, b.x), top = min(a.y, b.y), bottom = max(a.y, b.y)
                return RenderRect(x: left, y: top, width: right - left, height: bottom - top)
            }
        }
        var left = Double.infinity, top = Double.infinity, right = -Double.infinity, bottom = -Double.infinity
        func add(_ p: RenderPoint) {
            left = min(left, p.x)
            right = max(right, p.x)
            top = min(top, p.y)
            bottom = max(bottom, p.y)
        }
        for element in elements {
            switch element {
            case let .move(p), let .line(p): add(p)
            case let .quad(control, end): add(control); add(end)
            case let .cubic(control1, control2, end): add(control1); add(control2); add(end)
            case .close: break
            }
        }
        return left <= right && top <= bottom ? RenderRect(x: left, y: top, width: right - left, height: bottom - top) : nil
    }
}

private extension RenderProjection {
    /// What it makes of `rect`, or `nil` when some of it is behind the eye.
    func area(of rect: RenderRect) -> RenderRect? {
        var all: RenderRect?
        for (x, y) in [(0, 0), (rect.width, 0), (0, rect.height), (rect.width, rect.height)] {
            let w = x * xPerspective + y * yPerspective + depth
            guard w > 0.001 else { return nil }
            let corner = RenderRect(x: (affine.a * x + affine.c * y + affine.tx) / w + rect.x,
                                    y: (affine.b * x + affine.d * y + affine.ty) / w + rect.y, width: 0, height: 0)
            all = all?.union(corner) ?? corner
        }
        return all?.insetBy(-2)
    }
}

private extension RenderTransform {
    /// How much longer it makes things, at most.
    var scale: Double { max((a * a + b * b).squareRoot(), (c * c + d * d).squareRoot()) }

    /// This one, and then `other`.
    func concatenating(_ other: RenderTransform) -> RenderTransform {
        RenderTransform(a: a * other.a + b * other.c, b: a * other.b + b * other.d, c: c * other.a + d * other.c,
                        d: c * other.b + d * other.d, tx: tx * other.a + ty * other.c + other.tx,
                        ty: tx * other.b + ty * other.d + other.ty)
    }
}

private extension RenderRect {
    static let everywhere = RenderRect(x: -1e9, y: -1e9, width: 2e9, height: 2e9)

    var right: Double { x + width }
    var bottom: Double { y + height }

    func insetBy(_ distance: Double) -> RenderRect {
        RenderRect(x: x + distance, y: y + distance, width: width - distance * 2, height: height - distance * 2)
    }

    func meets(_ other: RenderRect) -> Bool {
        x < other.right && other.x < right && y < other.bottom && other.y < bottom
    }

    func contains(_ other: RenderRect) -> Bool {
        x <= other.x && y <= other.y && right >= other.right && bottom >= other.bottom
    }

    func union(_ other: RenderRect) -> RenderRect {
        let left = min(x, other.x), top = min(y, other.y)
        return RenderRect(x: left, y: top, width: max(right, other.right) - left, height: max(bottom, other.bottom) - top)
    }

    func intersection(_ other: RenderRect) -> RenderRect {
        let left = max(x, other.x), top = max(y, other.y)
        return RenderRect(x: left, y: top, width: max(0, min(right, other.right) - left), height: max(0, min(bottom, other.bottom) - top))
    }

    /// What it covers once transformed.
    func applying(_ t: RenderTransform) -> RenderRect {
        if t.b == 0, t.c == 0 {
            let x1 = x * t.a + t.tx, x2 = right * t.a + t.tx, y1 = y * t.d + t.ty, y2 = bottom * t.d + t.ty
            return RenderRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
        }
        var left = Double.infinity, top = Double.infinity, right = -Double.infinity, bottom = -Double.infinity
        for (px, py) in [(x, y), (self.right, y), (x, self.bottom), (self.right, self.bottom)] {
            let tx = px * t.a + py * t.c + t.tx, ty = px * t.b + py * t.d + t.ty
            left = min(left, tx)
            right = max(right, tx)
            top = min(top, ty)
            bottom = max(bottom, ty)
        }
        return RenderRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}

/// A transformed command subtree that can be promoted to its own composited layer while only its transform changes.
public struct PromotedTransformSplit: Sendable {
    public let back: RenderDisplayList
    public let group: RenderDisplayList
    public let front: RenderDisplayList
    public let groupBounds: RenderRect
    public let transform: RenderTransform
    public let clipRect: RenderRect?
}

extension RenderDisplayList {
    /// Finds a large `.save` + `.transform` ... `.restore` group whose inner commands are unchanged from `activeGroup`
    /// or `previous` while its transform changed, so the host can composite it on a dedicated layer during gestures.
    public func promotedTransform(
        matching previous: RenderDisplayList?,
        activeGroup: RenderDisplayList? = nil,
        extent: @escaping RenderTextExtent = RenderText.extent(of:in:)
    ) -> PromotedTransformSplit? {
        guard commands.count >= 18 else { return nil }
        let prevCommands = previous?.commands
        let activeCommands = activeGroup?.commands

        struct SavedScope {
            let startIndex: Int
            var transform: RenderTransform
            var clip: RenderRect?
            var nonSeparable: Bool
        }

        var stack: [SavedScope] = []
        var currentTransform = RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        var currentClip: RenderRect?
        var nonSeparableDepth = 0

        func axisAlignedRect(of path: RenderPath) -> RenderRect? {
            if let primitive = path.primitive {
                switch primitive {
                case .ellipse, .line: return nil
                }
            }
            guard path.elements.count == 5,
                  case let .move(p0) = path.elements[0],
                  case let .line(p1) = path.elements[1],
                  case let .line(p2) = path.elements[2],
                  case let .line(p3) = path.elements[3],
                  case .close = path.elements[4] else { return nil }
            let xs = [p0.x, p1.x, p2.x, p3.x], ys = [p0.y, p1.y, p2.y, p3.y]
            let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
            for p in [p0, p1, p2, p3] {
                let onX = abs(p.x - minX) < 1e-6 || abs(p.x - maxX) < 1e-6
                let onY = abs(p.y - minY) < 1e-6 || abs(p.y - maxY) < 1e-6
                if !onX || !onY { return nil }
            }
            return RenderRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        var i = 0
        while i < commands.count {
            let cmd = commands[i]
            switch cmd {
            case .save:
                if nonSeparableDepth == 0, i + 1 < commands.count, case let .transform(localTransform) = commands[i + 1] {
                    // Find matching .restore for this .save
                    var depth = 1
                    var end = i + 2
                    var hasBlend = false
                    while end < commands.count && depth > 0 {
                        switch commands[end] {
                        case .save: depth += 1
                        case .restore: depth -= 1
                        case .blend, .beginBlend: hasBlend = true
                        default: break
                        }
                        if depth > 0 { end += 1 }
                    }
                    if depth == 0, !hasBlend, end - (i + 2) >= 16 {
                        let innerSlice = commands[(i + 2)..<end]
                        var matched = false
                        if let activeCommands, innerSlice.elementsEqual(activeCommands) {
                            matched = true
                        } else if let prevCommands, end < prevCommands.count,
                                  prevCommands[i] == .save,
                                  case let .transform(oldTransform) = prevCommands[i + 1],
                                  oldTransform != localTransform,
                                  innerSlice.elementsEqual(prevCommands[(i + 2)..<end]) {
                            matched = true
                        }
                        if matched {
                            var place = RenderPlace(extent: extent)
                            var bounds: RenderRect?
                            for innerCmd in innerSlice {
                                if let area = place.area(of: innerCmd) {
                                    bounds = bounds?.union(area) ?? area
                                }
                                place.pass(innerCmd)
                            }
                            if let rawBounds = bounds {
                                let groupBounds = rawBounds.insetBy(-2)
                                if groupBounds.width > 0, groupBounds.height > 0,
                                   groupBounds.width.isFinite, groupBounds.height.isFinite {
                                    var backCommands = Array(commands[0..<i])
                                    for _ in 0..<stack.count { backCommands.append(.restore) }

                                    var frontCommands: [RenderCommand] = []
                                    let tail = commands[(end + 1)...]
                                    let tailHasDrawable = tail.contains { c in
                                        switch c {
                                        case .save, .restore, .transform, .clip, .clipAliased, .opacity, .endLayer, .endMask,
                                             .endProjection, .endBlur, .endColorMatrix, .endFilter:
                                            return false
                                        default:
                                            return true
                                        }
                                    }
                                    if tailHasDrawable {
                                        // Reconstruct enclosing state commands (including depth-0 transforms/clips)
                                        // before appending the remaining tail commands.
                                        for k in 0..<i {
                                            let c = commands[k]
                                            switch c {
                                            case .save, .restore, .transform, .clip, .clipAliased, .opacity:
                                                frontCommands.append(c)
                                            default:
                                                break
                                            }
                                        }
                                        frontCommands.append(contentsOf: tail)
                                    }
                                    let totalTransform = localTransform.concatenating(currentTransform)
                                    return PromotedTransformSplit(
                                        back: RenderDisplayList(commands: backCommands),
                                        group: RenderDisplayList(commands: Array(innerSlice)),
                                        front: RenderDisplayList(commands: frontCommands),
                                        groupBounds: groupBounds,
                                        transform: totalTransform,
                                        clipRect: currentClip
                                    )
                                }
                            }
                        }
                    }
                }
                stack.append(SavedScope(startIndex: i, transform: currentTransform, clip: currentClip, nonSeparable: false))
            case .restore:
                if let popped = stack.popLast() {
                    currentTransform = popped.transform
                    currentClip = popped.clip
                    if popped.nonSeparable { nonSeparableDepth -= 1 }
                }
            case let .transform(t):
                currentTransform = t.concatenating(currentTransform)
            case let .clip(path, rule), let .clipAliased(path, rule):
                if rule == .nonZero, currentTransform.b == 0, currentTransform.c == 0,
                   let rect = axisAlignedRect(of: path) {
                    let transformed = rect.applying(currentTransform)
                    currentClip = currentClip?.intersection(transformed) ?? transformed
                } else {
                    if !stack.isEmpty {
                        if !stack[stack.count - 1].nonSeparable {
                            stack[stack.count - 1].nonSeparable = true
                            nonSeparableDepth += 1
                        }
                    } else {
                        nonSeparableDepth += 1
                    }
                }
            case let .opacity(value):
                if value < 1 {
                    if !stack.isEmpty {
                        if !stack[stack.count - 1].nonSeparable {
                            stack[stack.count - 1].nonSeparable = true
                            nonSeparableDepth += 1
                        }
                    } else {
                        nonSeparableDepth += 1
                    }
                }
            case .blend, .clipToMask:
                if !stack.isEmpty {
                    if !stack[stack.count - 1].nonSeparable {
                        stack[stack.count - 1].nonSeparable = true
                        nonSeparableDepth += 1
                    }
                } else {
                    nonSeparableDepth += 1
                }
            case .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter:
                nonSeparableDepth += 1
            case .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter:
                if nonSeparableDepth > 0 { nonSeparableDepth -= 1 }
            default:
                break
            }
            i += 1
        }
        return nil
    }
}

/// A clipped scroll region whose already-painted pixels can be blitted by `(dx, dy)` before repainting only `dirty`.
struct RenderScrollUpdate {
    let viewport: RenderRect
    let dx: Double
    let dy: Double
    let dirty: [RenderRect]
}

extension RenderDisplayList {
    /// Detects a clipped viewport whose content scrolled by an integer number of device pixels from `old` to `self`,
    /// returning the viewport to blit and the dirty strips/overlays to repaint.
    func scrollUpdate(from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double,
                      extent: @escaping RenderTextExtent, isWhole: (RenderCommand) -> Bool) -> RenderScrollUpdate? {
        guard pixelScale > 0 else { return nil }
        let oldCmds = old.commands, newCmds = commands
        let minCount = min(oldCmds.count, newCmds.count)
        var firstDiff = 0
        while firstDiff < minCount && oldCmds[firstDiff] == newCmds[firstDiff] { firstDiff += 1 }
        guard firstDiff < max(oldCmds.count, newCmds.count) else { return nil }

        func axisAlignedRect(of path: RenderPath) -> RenderRect? {
            if path.primitive != nil { return nil }
            guard path.elements.count == 5,
                  case let .move(p0) = path.elements[0],
                  case let .line(p1) = path.elements[1],
                  case let .line(p2) = path.elements[2],
                  case let .line(p3) = path.elements[3],
                  case .close = path.elements[4] else { return nil }
            let xs = [p0.x, p1.x, p2.x, p3.x], ys = [p0.y, p1.y, p2.y, p3.y]
            let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
            for p in [p0, p1, p2, p3] {
                if (abs(p.x - minX) >= 1e-6 && abs(p.x - maxX) >= 1e-6) ||
                   (abs(p.y - minY) >= 1e-6 && abs(p.y - maxY) >= 1e-6) { return nil }
            }
            return RenderRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        // Find the innermost enclosing `.save` + `.clip(.rect(viewport))` before `firstDiff` with pure translation state.
        struct Candidate {
            let saveIndex: Int
            let viewport: RenderRect
            let transform: RenderTransform
        }
        var stack: [(transform: RenderTransform, nonSeparable: Bool, candidate: Candidate?)] = []
        var transform = RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        var nonSeparableDepth = 0
        var i = 0
        while i < firstDiff {
            switch newCmds[i] {
            case .save:
                var cand: Candidate?
                if nonSeparableDepth == 0, transform.a == 1, transform.b == 0, transform.c == 0, transform.d == 1,
                   i + 1 < firstDiff {
                    switch newCmds[i + 1] {
                    case let .clip(path, .nonZero), let .clipAliased(path, .nonZero):
                        if let rect = axisAlignedRect(of: path) {
                            cand = Candidate(saveIndex: i, viewport: rect.applying(transform), transform: transform)
                        }
                    default: break
                    }
                }
                stack.append((transform, false, cand))
            case .restore:
                if let popped = stack.popLast() {
                    transform = popped.transform
                    if popped.nonSeparable { nonSeparableDepth -= 1 }
                }
            case let .transform(t):
                transform = t.concatenating(transform)
            case .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter:
                nonSeparableDepth += 1
            case .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter:
                if nonSeparableDepth > 0 { nonSeparableDepth -= 1 }
            case let .opacity(value):
                if value < 1 {
                    if !stack.isEmpty {
                        if !stack[stack.count - 1].nonSeparable {
                            stack[stack.count - 1].nonSeparable = true
                            nonSeparableDepth += 1
                        }
                    } else {
                        nonSeparableDepth += 1
                    }
                }
            case let .blend(mode):
                if mode != .normal {
                    if !stack.isEmpty {
                        if !stack[stack.count - 1].nonSeparable {
                            stack[stack.count - 1].nonSeparable = true
                            nonSeparableDepth += 1
                        }
                    } else {
                        nonSeparableDepth += 1
                    }
                }
            case .clipToMask:
                if !stack.isEmpty {
                    if !stack[stack.count - 1].nonSeparable {
                        stack[stack.count - 1].nonSeparable = true
                        nonSeparableDepth += 1
                    }
                } else {
                    nonSeparableDepth += 1
                }
            default: break
            }
            i += 1
        }
        guard let cand = stack.reversed().compactMap(\.candidate).first else { return nil }
        let rawClip = cand.viewport.intersection(bounds)
        guard rawClip.width > 0, rawClip.height > 0 else { return nil }
        // Shrink to interior whole device pixels so antialiased clip edges are never blitted.
        let vx0 = (rawClip.x * pixelScale).rounded(.up) / pixelScale
        let vy0 = (rawClip.y * pixelScale).rounded(.up) / pixelScale
        let vx1 = (rawClip.right * pixelScale).rounded(.down) / pixelScale
        let vy1 = (rawClip.bottom * pixelScale).rounded(.down) / pixelScale
        guard vx1 - vx0 > 2, vy1 - vy0 > 2 else { return nil }
        let viewport = RenderRect(x: vx0, y: vy0, width: vx1 - vx0, height: vy1 - vy0)

        func matchingRestore(in cmds: [RenderCommand], from start: Int) -> Int? {
            var depth = 0, idx = start
            while idx < cmds.count {
                if cmds[idx].opensScope { depth += 1 }
                else if cmds[idx].closesScope {
                    depth -= 1
                    if depth == 0 { return idx }
                }
                idx += 1
            }
            return nil
        }
        guard let oldEnd = matchingRestore(in: oldCmds, from: cand.saveIndex),
              let newEnd = matchingRestore(in: newCmds, from: cand.saveIndex) else { return nil }

        let innerStart = cand.saveIndex + 2
        guard innerStart < oldEnd, innerStart < newEnd else { return nil }
        let oldInner = oldCmds[innerStart..<oldEnd]
        let newInner = newCmds[innerStart..<newEnd]

        var dx = 0.0, dy = 0.0
        var isTransformScroll = false
        if case let .transform(t1) = oldInner.first, case let .transform(t2) = newInner.first,
           t1.a == t2.a, t1.b == t2.b, t1.c == t2.c, t1.d == t2.d,
           t1.a == 1, t1.b == 0, t1.c == 0, t1.d == 1,
           oldInner.dropFirst().elementsEqual(newInner.dropFirst()) {
            dx = t2.tx - t1.tx
            dy = t2.ty - t1.ty
            isTransformScroll = true
        } else {
            // Coordinate-shifted scroll (e.g. AtomicCore ScrollView): find delta robustly without assuming unique paints.
            func anchor(of cmd: borrowing RenderCommand) -> (priority: Int, rect: RenderRect)? {
                switch cmd {
                case let .text(_, r): return (0, r)
                case let .image(_, r): return (0, r)
                case let .fill(p, _, _): return axisAlignedRect(of: p).map { (1, $0) }
                default: return nil
                }
            }
            func sameContent(_ a: borrowing RenderCommand, _ b: borrowing RenderCommand) -> Bool {
                switch a {
                case let .text(t1, r1):
                    switch b {
                    case let .text(t2, r2):
                        return abs(r1.width - r2.width) < 1e-4 && abs(r1.height - r2.height) < 1e-4 && t1 == t2
                    default: return false
                    }
                case let .image(i1, r1):
                    switch b {
                    case let .image(i2, r2):
                        return abs(r1.width - r2.width) < 1e-4 && abs(r1.height - r2.height) < 1e-4 && i1 == i2
                    default: return false
                    }
                case let .fill(_, p1, f1):
                    switch b {
                    case let .fill(_, p2, f2): return f1 == f2 && p1 == p2
                    default: return false
                    }
                default: return false
                }
            }
            var foundDelta: (Double, Double)?
            // Fast path when command counts match (non-lazy ScrollView): compare same-position commands directly,
            // confirming at least the first command agrees so lazy lists with equal counts fall through to voting.
            if oldInner.count == newInner.count {
                // Quick reject for non-scroll scenes (e.g. animations inside a clipped canvas): if multiple sampled
                // drawable commands across the clip are completely unchanged at the same index, nothing scrolled.
                let step = max(1, oldInner.count / 12)
                var unchangedDrawables = 0
                var probe = oldInner.startIndex
                while probe < oldInner.endIndex {
                    switch oldInner[probe] {
                    case .text, .image, .stroke:
                        if oldInner[probe] == newInner[probe] {
                            unchangedDrawables += 1
                            if unchangedDrawables >= 2 { return nil }
                        }
                    default:
                        break
                    }
                    probe += step
                }
                let mid = oldInner.startIndex + oldInner.count / 2
                var checked = 0
                for offset in 0..<oldInner.count where checked < 12 {
                    let idx = oldInner.startIndex + ((mid - oldInner.startIndex + offset) % oldInner.count)
                    guard let a1 = anchor(of: oldInner[idx]), sameContent(oldInner[idx], newInner[idx]),
                          let a2 = anchor(of: newInner[idx]) else { continue }
                    checked += 1
                    let cdx = a2.rect.x - a1.rect.x, cdy = a2.rect.y - a1.rect.y
                    if (cdx != 0 || cdy != 0),
                       oldInner[oldInner.startIndex].equalsShifted(newInner[newInner.startIndex], dx: cdx, dy: cdy) {
                        foundDelta = (cdx, cdy)
                        break
                    }
                }
            }
            // General voting path (handles lazy lists and repeated row paints by requiring neighbor agreement).
            if foundDelta == nil {
                struct DeltaKey: Hashable { let px, py: Int }
                var votes: [DeltaKey: (count: Int, dx: Double, dy: Double)] = [:]
                let mid = oldInner.startIndex + oldInner.count / 2
                var sampleIndices: [Int] = []
                for pass in 0...1 {
                    for offset in 0..<oldInner.count where sampleIndices.count < 8 {
                        let idx = oldInner.startIndex + ((mid - oldInner.startIndex + offset) % oldInner.count)
                        if let a = anchor(of: oldInner[idx]), a.priority == pass { sampleIndices.append(idx) }
                    }
                }
                let searchRadius = 64
                for idx in sampleIndices {
                    guard let a1 = anchor(of: oldInner[idx]) else { continue }
                    let lo = max(newInner.startIndex, idx - searchRadius)
                    let hi = min(newInner.endIndex, idx + searchRadius + 1)
                    for nIdx in lo..<hi {
                        guard sameContent(oldInner[idx], newInner[nIdx]),
                              let a2 = anchor(of: newInner[nIdx]) else { continue }
                        let cdx = a2.rect.x - a1.rect.x, cdy = a2.rect.y - a1.rect.y
                        guard cdx != 0 || cdy != 0 else { continue }
                        guard abs(cdx * pixelScale - (cdx * pixelScale).rounded()) < 1e-3,
                              abs(cdy * pixelScale - (cdy * pixelScale).rounded()) < 1e-3 else { continue }
                        // Verify at least one neighbor agrees when multiple commands exist, to reject repeated paints.
                        var neighborOK = oldInner.count == 1
                        if !neighborOK, idx + 1 < oldInner.endIndex, nIdx + 1 < newInner.endIndex,
                           oldInner[idx + 1].equalsShifted(newInner[nIdx + 1], dx: cdx, dy: cdy) { neighborOK = true }
                        if !neighborOK, idx > oldInner.startIndex, nIdx > newInner.startIndex,
                           oldInner[idx - 1].equalsShifted(newInner[nIdx - 1], dx: cdx, dy: cdy) { neighborOK = true }
                        guard neighborOK else { continue }
                        let key = DeltaKey(px: Int((cdx * pixelScale).rounded()), py: Int((cdy * pixelScale).rounded()))
                        if let existing = votes[key] {
                            votes[key] = (existing.count + 1, existing.dx, existing.dy)
                        } else {
                            votes[key] = (1, cdx, cdy)
                        }
                    }
                }
                if let best = votes.values.max(by: {
                    $0.count != $1.count ? $0.count < $1.count : (abs($0.dx) + abs($0.dy)) > (abs($1.dx) + abs($1.dy))
                }) {
                    foundDelta = (best.dx, best.dy)
                }
            }
            guard let (cdx, cdy) = foundDelta else { return nil }
            dx = cdx; dy = cdy
        }

        // Must be a non-zero integer device pixel shift smaller than 60% of the viewport.
        guard (dx != 0 || dy != 0),
              abs(dx * pixelScale - (dx * pixelScale).rounded()) < 1e-3,
              abs(dy * pixelScale - (dy * pixelScale).rounded()) < 1e-3,
              abs(dx) < viewport.width * 0.6, abs(dy) < viewport.height * 0.6 else { return nil }

        let overlap = RenderRect(
            x: max(viewport.x, viewport.x + dx),
            y: max(viewport.y, viewport.y + dy),
            width: viewport.width - abs(dx),
            height: viewport.height - abs(dy)
        )
        guard overlap.width > 0, overlap.height > 0 else { return nil }

        if !isTransformScroll {
            // Verify every command in oldInner/newInner matches shifted by (dx, dy), allowing leading/trailing
            // lazy items outside `overlap` to be dropped/added (even when oldInner.count == newInner.count).
            var exactMatch = false
            if oldInner.count == newInner.count {
                exactMatch = true
                var o = oldInner.startIndex, n = newInner.startIndex
                while o < oldInner.endIndex {
                    if !oldInner[o].equalsShifted(newInner[n], dx: dx, dy: dy) {
                        exactMatch = false
                        break
                    }
                    o += 1; n += 1
                }
            }
            if !exactMatch {
                // Collect top-level spans of oldInner and newInner and verify the overlapping middle matches shifted.
                func topLevelSpans(_ slice: ArraySlice<RenderCommand>) -> [(range: Range<Int>, area: RenderRect?)] {
                    var result: [(Range<Int>, RenderRect?)] = []
                    var place = RenderPlace(extent: extent)
                    if cand.transform.tx != 0 || cand.transform.ty != 0 {
                        place.pass(.transform(cand.transform))
                    }
                    var idx = slice.startIndex
                    while idx < slice.endIndex {
                        let start = idx
                        var area: RenderRect?
                        if slice[idx].opensScope {
                            var depth = 0
                            while idx < slice.endIndex {
                                let c = slice[idx]
                                if c.opensScope { depth += 1 } else if c.closesScope { depth -= 1 }
                                if let a = place.area(of: c) { area = area?.union(a) ?? a }
                                place.pass(c)
                                idx += 1
                                if depth == 0 { break }
                            }
                        } else {
                            let c = slice[idx]
                            if let a = place.area(of: c) { area = a }
                            place.pass(c)
                            idx += 1
                        }
                        result.append((start..<idx, area))
                    }
                    return result
                }
                let oldSpans = topLevelSpans(oldInner)
                let newSpans = topLevelSpans(newInner)
                let oldInOverlap = oldSpans.filter { span in
                    guard let a = span.area else { return true }
                    return RenderRect(x: a.x + dx, y: a.y + dy, width: a.width, height: a.height).meets(overlap)
                }
                let newInOverlap = newSpans.filter { span in
                    guard let a = span.area else { return true }
                    return a.meets(overlap)
                }
                guard !oldInOverlap.isEmpty, oldInOverlap.count == newInOverlap.count else { return nil }
                for (os, ns) in zip(oldInOverlap, newInOverlap) {
                    guard os.range.count == ns.range.count else { return nil }
                    for (oc, nc) in zip(oldCmds[os.range], newCmds[ns.range]) {
                        guard oc.equalsShifted(nc, dx: dx, dy: dy) else { return nil }
                    }
                }
            }
        }

        // Prefix before the scroll clip must not paint a non-uniform backdrop inside `viewport`.
        // Checked after confirming a valid scroll delta so non-scroll frames skip RenderPlace/extent work.
        var prefixPlace = RenderPlace(extent: extent)
        for idx in 0..<cand.saveIndex {
            let cmd = newCmds[idx]
            if let area = prefixPlace.area(of: cmd), area.meets(viewport) {
                guard case let .fill(path, .color, .nonZero) = cmd,
                      let fillRect = axisAlignedRect(of: path),
                      fillRect.applying(RenderTransform()).contains(viewport) || area.contains(viewport)
                else { return nil }
            }
            prefixPlace.pass(cmd)
        }

        // Build dirty rects: newly exposed strip(s) + any suffix/overlay rects (old shifted + new).
        let pad = 1.0 / pixelScale
        var dirty: [RenderRect] = []
        if dy < 0 {
            dirty.append(RenderRect(x: viewport.x, y: max(viewport.y, viewport.bottom + dy - pad),
                                    width: viewport.width, height: min(viewport.height, -dy + pad)))
        } else if dy > 0 {
            dirty.append(RenderRect(x: viewport.x, y: viewport.y,
                                    width: viewport.width, height: min(viewport.height, dy + pad)))
        }
        if dx < 0 {
            dirty.append(RenderRect(x: max(viewport.x, viewport.right + dx - pad), y: viewport.y,
                                    width: min(viewport.width, -dx + pad), height: viewport.height))
        } else if dx > 0 {
            dirty.append(RenderRect(x: viewport.x, y: viewport.y,
                                    width: min(viewport.width, dx + pad), height: viewport.height))
        }

        // Suffix after the scroll clip (e.g. scrollbars or overlays): repaint both their old (shifted) and new places.
        // What is still open around the scroll clip, such as the transform of a view it is in, applies to them too.
        var oldSuffixPlace = RenderPlace(extent: extent)
        for cmd in oldCmds[...oldEnd] { oldSuffixPlace.pass(cmd) }
        for idx in (oldEnd + 1)..<oldCmds.count {
            let cmd = oldCmds[idx]
            if let area = oldSuffixPlace.area(of: cmd) {
                if area.meets(viewport) {
                    let shifted = RenderRect(x: area.x + dx, y: area.y + dy, width: area.width, height: area.height).intersection(viewport)
                    if shifted.width > 0, shifted.height > 0 {
                        dirty.append(shifted.insetBy(-pad))
                    }
                    dirty.append(area.insetBy(-pad))
                } else {
                    dirty.append(area.insetBy(-pad))
                }
            }
            oldSuffixPlace.pass(cmd)
        }
        var newSuffixPlace = RenderPlace(extent: extent)
        for cmd in newCmds[...newEnd] { newSuffixPlace.pass(cmd) }
        for idx in (newEnd + 1)..<newCmds.count {
            let cmd = newCmds[idx]
            if let area = newSuffixPlace.area(of: cmd) {
                dirty.append(area.insetBy(-pad))
            }
            newSuffixPlace.pass(cmd)
        }

        func onPixels(_ rect: RenderRect) -> RenderRect? {
            let left = max(bounds.x, (rect.x * pixelScale).rounded(.down) / pixelScale)
            let top = max(bounds.y, (rect.y * pixelScale).rounded(.down) / pixelScale)
            let right = min(bounds.x + bounds.width, (rect.right * pixelScale).rounded(.up) / pixelScale)
            let bottom = min(bounds.y + bounds.height, (rect.bottom * pixelScale).rounded(.up) / pixelScale)
            guard right > left, bottom > top else { return nil }
            return RenderRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        var rects = dirty.compactMap(onPixels)
        var whole = indivisible(extent: extent, isWhole: isWhole).compactMap(onPixels)
        var isGrowing = true
        while isGrowing {
            isGrowing = false
            whole.removeAll { group in
                guard let index = rects.firstIndex(where: { $0.meets(group) }) else { return false }
                rects[index] = rects[index].union(group)
                isGrowing = true
                return true
            }
        }
        var region = RenderRegion()
        for rect in rects { region.add(rect) }
        region.joinNeighbors()
        let share = region.rects.reduce(0) { $0 + $1.width * $1.height } / (viewport.width * viewport.height)
        guard share < 0.75 else { return nil }
        return RenderScrollUpdate(viewport: viewport, dx: dx, dy: dy, dirty: region.rects)
    }
}

private extension RenderRect {
    func equalsShifted(_ other: RenderRect, dx: Double, dy: Double) -> Bool {
        abs((x + dx) - other.x) < 1e-4 && abs((y + dy) - other.y) < 1e-4
            && abs(width - other.width) < 1e-4 && abs(height - other.height) < 1e-4
    }
}

private extension RenderPoint {
    func equalsShifted(_ other: RenderPoint, dx: Double, dy: Double) -> Bool {
        abs((x + dx) - other.x) < 1e-4 && abs((y + dy) - other.y) < 1e-4
    }
}

private extension RenderPath {
    func equalsShifted(_ other: RenderPath, dx: Double, dy: Double) -> Bool {
        if let p1 = primitive, let p2 = other.primitive {
            switch (p1, p2) {
            case let (.ellipse(r1), .ellipse(r2)): return r1.equalsShifted(r2, dx: dx, dy: dy)
            case let (.line(a1, b1), .line(a2, b2)): return a1.equalsShifted(a2, dx: dx, dy: dy) && b1.equalsShifted(b2, dx: dx, dy: dy)
            default: return false
            }
        }
        guard primitive == nil, other.primitive == nil, elements.count == other.elements.count else { return false }
        for (e1, e2) in zip(elements, other.elements) {
            switch (e1, e2) {
            case let (.move(a), .move(b)), let (.line(a), .line(b)):
                guard a.equalsShifted(b, dx: dx, dy: dy) else { return false }
            case let (.quad(c1, p1), .quad(c2, p2)):
                guard c1.equalsShifted(c2, dx: dx, dy: dy), p1.equalsShifted(p2, dx: dx, dy: dy) else { return false }
            case let (.cubic(a1, b1, p1), .cubic(a2, b2, p2)):
                guard a1.equalsShifted(a2, dx: dx, dy: dy), b1.equalsShifted(b2, dx: dx, dy: dy), p1.equalsShifted(p2, dx: dx, dy: dy)
                else { return false }
            case (.close, .close):
                break
            default:
                return false
            }
        }
        return true
    }
}

private extension RenderPaint {
    func equalsShifted(_ other: RenderPaint, dx: Double, dy: Double) -> Bool {
        switch (self, other) {
        case let (.color(c1), .color(c2)):
            return c1 == c2
        case let (.linearGradient(s1, a1, b1), .linearGradient(s2, a2, b2)):
            return s1 == s2 && a1.equalsShifted(a2, dx: dx, dy: dy) && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.radialGradient(s1, c1, r10, r11, h1), .radialGradient(s2, c2, r20, r21, h2)):
            return s1 == s2 && c1.equalsShifted(c2, dx: dx, dy: dy) && r10 == r20 && r11 == r21 && h1 == h2
        case let (.conicGradient(s1, c1, a1), .conicGradient(s2, c2, a2)):
            return s1 == s2 && c1.equalsShifted(c2, dx: dx, dy: dy) && a1 == a2
        default:
            return false
        }
    }
}

private extension RenderCommand {
    func equalsShifted(_ other: RenderCommand, dx: Double, dy: Double) -> Bool {
        switch (self, other) {
        case let (.fill(p1, k1, r1), .fill(p2, k2, r2)):
            return r1 == r2 && p1.equalsShifted(p2, dx: dx, dy: dy) && k1.equalsShifted(k2, dx: dx, dy: dy)
        case let (.stroke(p1, k1, s1), .stroke(p2, k2, s2)):
            return s1 == s2 && p1.equalsShifted(p2, dx: dx, dy: dy) && k1.equalsShifted(k2, dx: dx, dy: dy)
        case let (.text(t1, r1), .text(t2, r2)):
            return t1 == t2 && r1.equalsShifted(r2, dx: dx, dy: dy)
        case let (.image(i1, r1), .image(i2, r2)):
            return i1 == i2 && r1.equalsShifted(r2, dx: dx, dy: dy)
        case let (.clip(p1, r1), .clip(p2, r2)), let (.clipAliased(p1, r1), .clipAliased(p2, r2)):
            return r1 == r2 && p1.equalsShifted(p2, dx: dx, dy: dy)
        case let (.beginLayer(o1, s1, b1), .beginLayer(o2, s2, b2)):
            guard o1 == o2, s1 == s2 else { return false }
            switch (b1, b2) {
            case (nil, nil): return true
            case let (r1?, r2?): return r1.equalsShifted(r2, dx: dx, dy: dy)
            default: return false
            }
        case let (.beginBlur(r1, b1), .beginBlur(r2, b2)):
            return r1 == r2 && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.beginColorMatrix(m1, b1), .beginColorMatrix(m2, b2)):
            return m1 == m2 && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.beginMask(m1, b1), .beginMask(m2, b2)), let (.clipToMask(m1, b1), .clipToMask(m2, b2)):
            return m1 == m2 && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.beginProjection(p1, b1), .beginProjection(p2, b2)):
            return p1 == p2 && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.beginFilter(f1, b1), .beginFilter(f2, b2)):
            return f1 == f2 && b1.equalsShifted(b2, dx: dx, dy: dy)
        case let (.transform(t1), .transform(t2)):
            return t1 == t2 && t1.a == 1 && t1.b == 0 && t1.c == 0 && t1.d == 1
        case (.save, .save), (.restore, .restore), (.endLayer, .endLayer), (.endBlur, .endBlur),
             (.endColorMatrix, .endColorMatrix), (.endMask, .endMask), (.endProjection, .endProjection),
             (.endFilter, .endFilter):
            return true
        case let (.opacity(a), .opacity(b)):
            return a == b
        case let (.blend(a), .blend(b)), let (.beginBlend(a), .beginBlend(b)):
            return a == b
        default:
            return false
        }
    }
}
