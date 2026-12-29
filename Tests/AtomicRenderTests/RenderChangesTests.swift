import AtomicRender
import Testing
#if os(macOS)
import CoreGraphics
import Darwin

/// What is drawn again when a list changes.
@MainActor @Suite struct RenderChangesTests {
    private static let side = 160
    private let all = RenderRect(x: 0, y: 0, width: 160, height: 160)
    private let red = RenderColor(red: 1, green: 0, blue: 0), blue = RenderColor(red: 0, green: 0, blue: 1)

    private func square(_ x: Double, _ y: Double, _ side: Double = 10, _ color: RenderColor? = nil) -> RenderCommand {
        .fill(.rect(.init(x: x, y: y, width: side, height: side)), paint: .color(color ?? red))
    }

    private func changes(_ old: [RenderCommand], _ new: [RenderCommand]) -> [RenderRect] {
        RenderDisplayList(commands: new).changes(from: .init(commands: old), in: all)
    }

    @Test func nothingIsDrawnAgainWhenNothingChanges() {
        let list = [square(10, 10), .save, .opacity(0.5), square(40, 40), .restore]
        #expect(changes(list, list).isEmpty)
    }

    @Test func onlyWhereSomethingChanges() {
        let same = (0..<5).map { square(Double($0) * 20, 100) }
        #expect(changes(same + [square(10, 10)] + same, same + [square(10, 10, 10, blue)] + same) == [.init(x: 9, y: 9, width: 12, height: 12)])
        // Something more, something less.
        #expect(changes(same, Array(same[..<2]) + [square(10, 10)] + same[2...]) == [.init(x: 9, y: 9, width: 12, height: 12)])
        #expect(changes(Array(same[..<2]) + [square(10, 10)] + same[2...], same) == [.init(x: 9, y: 9, width: 12, height: 12)])
        // Something that moves, from where it was and to where it is.
        let moved = changes(same + [square(10, 10)], same + [square(130, 60)])
        #expect(moved.count == 2 && moved.allSatisfy { $0.width == 12 && $0.height == 12 })
    }

    @Test func whatIsAroundTellsWhere() {
        func list(_ color: RenderColor, clip: Double = 5) -> [RenderCommand] {
            [.save, .transform(.init(a: 2, d: 2, tx: 20, ty: 0)), .clip(.rect(.init(x: 0, y: 0, width: clip, height: 50))),
             square(0, 0, 20, color), .restore, square(100, 100)]
        }
        #expect(changes(list(red), list(blue)) == [.init(x: 19, y: 0, width: 12, height: 41)])
        // What the clip leaves changes with it.
        #expect(changes(list(red), list(red, clip: 10)) == [.init(x: 19, y: 0, width: 22, height: 41)])
    }

    @Test func aShadowIsDrawnWhole() throws {
        func list(_ color: RenderColor) -> [RenderCommand] {
            [.beginLayer(shadow: .init(offset: .init(x: 0, y: 4), blur: 4, color: .black)), square(20, 20, 40), .endLayer,
             square(66, 30, 4, color), square(120, 120)]
        }
        let area = try #require(changes(list(red), list(blue)).first)
        #expect(area.x < 20 && area.y < 20 && area.x + area.width > 70 && area.y + area.height > 64)
        #expect(area.x + area.width < 100)
        #expect(!RenderDisplayList(commands: list(blue)).part(in: area).commands.contains(square(120, 120)))
    }

    @Test func aConicGradientIsDrawnWhole() {
        // Its wedges are not antialiased, and the pixels between two of them depend on what is seen.
        let wheel = RenderCommand.fill(.rect(.init(x: 20, y: 20, width: 80, height: 80)),
                                       paint: .conicGradient(stops: [.init(color: red, location: 0), .init(color: blue, location: 1)],
                                                             center: .init(x: 60, y: 60), angle: 0))
        #expect(changes([wheel, square(30, 30)], [wheel, square(30, 30, 10, blue)]) == [.init(x: 19, y: 19, width: 82, height: 82)])
    }

    @Test func aPartKeepsWhatAppliesToIt() {
        let list = RenderDisplayList(commands: [
            .save, .opacity(0.5), square(10, 10), .restore, .save, .opacity(0.5), square(100, 100), square(10, 14), .restore,
        ])
        #expect(list.part(in: .init(x: 0, y: 0, width: 50, height: 12)).commands == [.save, .opacity(0.5), square(10, 10), .restore])
        #expect(list.part(in: .init(x: 90, y: 90, width: 50, height: 50)).commands == [.save, .opacity(0.5), square(100, 100), .restore])
    }

    @Test func aBlendThatTakesAwayReachesAll() {
        let hole: [RenderCommand] = [square(0, 0, 80), .save, .blend(.destinationIn), .beginLayer(), square(10, 10), .endLayer, .restore]
        #expect(changes([square(0, 0, 80)], hole) == [all])
    }

    // MARK: The same pixels

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 22 ^ state) &* 0x9E37_79B9_7F4A_7C15 >> 7 ^ state >> 31
        }
    }

    private func rect(_ dice: inout Dice) -> RenderRect {
        .init(x: Double.random(in: -10...140, using: &dice).rounded() / (Bool.random(using: &dice) ? 1 : 2),
              y: Double.random(in: -10...140, using: &dice).rounded(),
              width: Double.random(in: 6...50, using: &dice).rounded(), height: Double.random(in: 6...40, using: &dice).rounded())
    }

    private func color(_ dice: inout Dice) -> RenderColor {
        .init(red: .random(in: 0...1, using: &dice), green: .random(in: 0...1, using: &dice), blue: .random(in: 0...1, using: &dice),
              alpha: Bool.random(using: &dice) ? 1 : 0.5)
    }

    private func leaf(_ dice: inout Dice) -> RenderCommand {
        let rect = rect(&dice), color = color(&dice)
        let stops = [RenderGradientStop(color: color, location: 0), .init(color: .white, location: 1)]
        switch Int.random(in: 0..<12, using: &dice) {
        case 0, 1: return .fill(.rect(rect), paint: .color(color))
        case 2: return .fill(.ellipse(in: rect), paint: .color(color))
        case 3: return .fill(.continuousRoundedRect(rect, radius: 6), paint: .color(color))
        case 4: return .stroke(.roundedRect(rect, radius: 5), paint: .color(color), style: .init(width: 1.5))
        case 5: return .stroke(.init(elements: [.move(.init(x: rect.x, y: rect.y)), .line(.init(x: rect.x + rect.width, y: rect.y)),
                                                .line(.init(x: rect.x, y: rect.y + 4))]), paint: .color(color), style: .init(width: 2))
        case 6: return .fill(.rect(rect), paint: .linearGradient(stops: stops, start: .init(x: rect.x, y: rect.y), end: .init(x: rect.x + rect.width, y: rect.y)))
        case 7: return .fill(.ellipse(in: rect), paint: .radialGradient(stops: stops, center: .init(x: rect.x + 9, y: rect.y + 9), startRadius: 0, endRadius: 20))
        case 8, 9: return .text(RenderText(["Hola", "gjpqy", "Texto de dos palabras", "ÁÑ"].randomElement(using: &dice)!, fontSize: 13, color: color), in: rect)
        case 10: return .control(.init(.pushButton), in: rect)
        default:
            return .image(.init(source: .systemSymbol("star.fill", pointSize: 14, tint: color)), in: rect)
        }
    }

    private func node(_ dice: inout Dice, depth: Int) -> [RenderCommand] {
        guard depth > 0, Int.random(in: 0..<3, using: &dice) == 0 else { return [leaf(&dice)] }
        let inside = (0..<Int.random(in: 1...4, using: &dice)).flatMap { _ in node(&dice, depth: depth - 1) }
        let area = rect(&dice)
        switch Int.random(in: 0..<13, using: &dice) {
        case 0: return [.save, .opacity(0.5)] + inside + [.restore]
        case 1: return [.save, .clip(.roundedRect(area, radius: 6))] + inside + [.restore]
        case 2:
            // On whole pixels: otherwise Core Graphics covers those on the edge less once it has drawn inside of the clip.
            let whole = RenderRect(x: area.x.rounded(), y: area.y, width: area.width, height: area.height)
            return [.save, .clip(.rect(whole))] + inside + [.restore]
        case 3: return [.save, .transform(.init(a: 1.3, d: 1.3, tx: -20, ty: 7.5))] + inside + [.restore]
        case 4: return [.save, .transform(.init(a: 0.9, b: 0.4, c: -0.4, d: 0.9, tx: 30, ty: -9))] + inside + [.restore]
        case 5: return [.beginLayer(opacity: 0.6)] + inside + [.endLayer]
        case 6: return [.beginLayer(shadow: .init(offset: .init(x: 2, y: 3), blur: 6, color: .black))] + inside + [.endLayer]
        case 7: return [.beginBlend([.multiply, .destinationIn, .sourceAtop].randomElement(using: &dice)!)] + inside + [.endLayer]
        case 8: return [.save, .blend([.screen, .sourceIn, .destinationOut].randomElement(using: &dice)!)] + inside + [.restore]
        case 9: return [.beginMask(.init(commands: [leaf(&dice)]), bounds: area)] + inside + [.endMask]
        case 10: return [.save, .clipToMask(.init(commands: [leaf(&dice)]), bounds: area)] + inside + [.restore]
        case 11: return [.beginBlur(radius: 2, bounds: area)] + inside + [.endBlur]
        default:
            return [.beginProjection(.init(affine: .init(a: 1, d: 1), xPerspective: 0.004, yPerspective: 0), bounds: area)] + inside + [.endProjection]
        }
    }

    private func canvas() throws -> CGContext {
        let context = try #require(CGContext(data: nil, width: Self.side, height: Self.side, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: Double(Self.side))
        context.scaleBy(x: 1, y: -1)
        return context
    }

    /// The largest difference between the components of two pixels at the same place, and where.
    private func difference(_ a: CGContext, _ b: CGContext) throws -> (Int, at: [Int]) {
        let p = try #require(a.data), q = try #require(b.data), row = a.bytesPerRow
        guard memcmp(p, q, row * Self.side) != 0 else { return (0, []) }
        var worst = (0, at: [0, 0])
        for y in 0..<Self.side where memcmp(p + y * row, q + y * row, Self.side * 4) != 0 {
            for x in 0..<Self.side * 4 {
                let one = p.load(fromByteOffset: y * row + x, as: UInt8.self), other = q.load(fromByteOffset: y * row + x, as: UInt8.self)
                if one != other, abs(Int(one) - Int(other)) > worst.0 { worst = (abs(Int(one) - Int(other)), [x / 4, y]) }
            }
        }
        return worst
    }

    /// Layers are only as large as what is in them, which has to come out as when they are as large as the canvas.
    @Test(arguments: 0..<60) func layersHoldAllThatIsInThem(seed: Int) throws {
        var dice = Dice(state: UInt64(seed) &* 104_729 &+ 5)
        for _ in 0..<20 { _ = dice.next() }
        let renderer = NativeMacRenderer(), everywhere = RenderRect(x: -1000, y: -1000, width: 3000, height: 3000)
        for _ in 0..<6 {
            var list: [RenderCommand] = [square(0, 0, 160, .init(red: 0.9, green: 0.95, blue: 1))]
            for _ in 0..<4 {
                let inside = Bool.random(using: &dice) ? [leaf(&dice)] : node(&dice, depth: 3) + node(&dice, depth: 2)
                list += [.save, .transform(.init(a: 1, d: 1, tx: .random(in: 0...1, using: &dice), ty: .random(in: 0...1, using: &dice))),
                         .beginLayer(opacity: 0.6)] + inside + [.endLayer, .restore]
            }
            let tight = try canvas(), wide = try canvas()
            try renderer.render(.init(commands: list), in: tight)
            try renderer.render(.init(commands: list.map {
                if case let .beginLayer(opacity, nil, nil) = $0 { .beginLayer(opacity: opacity, bounds: everywhere) } else { $0 }
            }), in: wide)
            let (worst, place) = try difference(tight, wide)
            #expect(worst <= 2, "at \(place)")
        }
    }

    @Test func largeLettersAreNotCutByTheirLayer() throws {
        let text = RenderCommand.text(RenderText("Áfjg", fontSize: 110, color: red), in: .init(x: 30, y: 60, width: 60, height: 20))
        let tight = try canvas(), wide = try canvas(), renderer = NativeMacRenderer()
        try renderer.render(.init(commands: [.beginLayer(opacity: 0.5), text, .endLayer]), in: tight)
        try renderer.render(.init(commands: [.beginLayer(opacity: 0.5, bounds: all), text, .endLayer]), in: wide)
        #expect(try difference(tight, wide).0 == 0)
    }

    /// Changes something of a list time and again, and draws only that, over what there was.
    @Test(arguments: 0..<40) func drawingOnlyWhatChangesLeavesTheSamePixels(seed: Int) throws {
        var dice = Dice(state: UInt64(seed) &* 7919 &+ 17)
        for _ in 0..<20 { _ = dice.next() }
        let renderer = NativeMacRenderer()
        var nodes = (0..<Int.random(in: 3...14, using: &dice)).map { _ in node(&dice, depth: 3) }
        var shown = RenderDisplayList(commands: nodes.flatMap { $0 })
        let kept = try canvas()
        try renderer.render(shown, in: kept)
        for step in 0..<12 {
            let place = Int.random(in: 0..<nodes.count, using: &dice)
            switch Int.random(in: 0..<5, using: &dice) {
            case 0: nodes.insert(node(&dice, depth: 2), at: place)
            case 1 where nodes.count > 3: nodes.remove(at: place)
            case 2: nodes.swapAt(place, Int.random(in: 0..<nodes.count, using: &dice))
            case 3:
                // Something inside of a group.
                if let index = nodes[place].indices.filter({ if case .fill = nodes[place][$0] { true } else { false } }).randomElement(using: &dice) {
                    nodes[place][index] = leaf(&dice)
                }
            default: nodes[place] = node(&dice, depth: 3)
            }
            let next = RenderDisplayList(commands: nodes.flatMap { $0 })
            for area in renderer.changes(in: next, from: shown, in: all, pixelScale: 1) {
                try renderer.render(next, onlyIn: area, of: kept)
            }
            let whole = try canvas()
            try renderer.render(next, in: whole)
            let (difference, spot) = try difference(kept, whole)
            // The pixels on the edge of what is turned may be covered a bit more or less.
            #expect(difference <= 16, "seed \(seed), step \(step), at \(spot)")
            if difference > 16 { return }
            shown = next
        }
    }

    @Test func promotedTransformBlocksOuterBlendAndClipToMask() {
        let inner: [RenderCommand] = (0..<20).map { i in
            square(Double(i * 6), 10, 5, red)
        }
        let t1 = RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        let t2 = RenderTransform(a: 1.5, b: 0, c: 0, d: 1.5, tx: 0, ty: 0)

        // Depth-0 .blend must block promotion.
        let blendPrev = RenderDisplayList(commands: [.blend(.multiply), .save, .transform(t1)] + inner + [.restore])
        let blendNext = RenderDisplayList(commands: [.blend(.multiply), .save, .transform(t2)] + inner + [.restore])
        #expect(blendNext.promotedTransform(matching: blendPrev) == nil)

        // Outer .clipToMask must block promotion.
        let mask = RenderDisplayList(commands: [square(0, 0, 100, red)])
        let maskRect = RenderRect(x: 0, y: 0, width: 100, height: 100)
        let maskPrev = RenderDisplayList(commands: [.save, .clipToMask(mask, bounds: maskRect), .save, .transform(t1)] + inner + [.restore, .restore])
        let maskNext = RenderDisplayList(commands: [.save, .clipToMask(mask, bounds: maskRect), .save, .transform(t2)] + inner + [.restore, .restore])
        #expect(maskNext.promotedTransform(matching: maskPrev) == nil)
    }

    @Test func promotedTransformPreservesDepthZeroStateInFrontCommands() throws {
        let inner: [RenderCommand] = (0..<20).map { i in
            square(Double(i * 6), 10, 5, red)
        }
        let outerShift = RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 25, ty: 15)
        let t1 = RenderTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        let t2 = RenderTransform(a: 1.4, b: 0, c: 0, d: 1.4, tx: 0, ty: 0)
        let frontSquare = square(5, 5, 10, blue)

        let prev = RenderDisplayList(commands: [.transform(outerShift), .save, .transform(t1)] + inner + [.restore, frontSquare])
        let next = RenderDisplayList(commands: [.transform(outerShift), .save, .transform(t2)] + inner + [.restore, frontSquare])
        let split = try #require(next.promotedTransform(matching: prev))
        #expect(split.front.commands == [.transform(outerShift), frontSquare])
        #expect(split.transform.tx == 25 && split.transform.ty == 15)
        #expect(split.transform.a == 1.4 && split.transform.d == 1.4)
    }
}
#endif
