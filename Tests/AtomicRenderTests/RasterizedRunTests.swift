import Foundation
import Testing
@testable import AtomicRender
#if os(macOS)
import CoreGraphics

/// Many lines and shapes in a row are drawn at once. They have to look as Core Graphics draws them one by one.
@MainActor @Suite("Runs of lines and shapes", .serialized) struct RasterizedRunTests {
    private struct Dice {
        var state: UInt64
        mutating func next(_ range: ClosedRange<Double>) -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + (range.upperBound - range.lowerBound) * Double(state >> 40) / Double(1 << 24)
        }
        mutating func point(_ width: Double, _ height: Double) -> RenderPoint { .init(x: next(0...width), y: next(0...height)) }
        mutating func color(_ alpha: ClosedRange<Double>) -> RenderPaint {
            .color(.init(red: next(0...1), green: next(0...1), blue: next(0...1), alpha: next(alpha)))
        }
    }

    private static let ground = RenderCommand.fill(.rect(.init(x: 0, y: 0, width: 400, height: 300)),
                                                   paint: .color(.init(red: 0.11, green: 0.11, blue: 0.12)))

    private func pixels(_ commands: [RenderCommand], scale: Double, isAtOnce: Bool, space: CFString = CGColorSpace.displayP3) throws -> [UInt8] {
        RasterizedRun.use = isAtOnce ? .always : .never
        defer { RasterizedRun.use = .whenFaster }
        let width = Int(400 * scale), height = Int(300 * scale)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: space)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: Double(height))
        context.scaleBy(x: scale, y: -scale)
        try NativeMacRenderer().render(RenderDisplayList(commands: commands), in: context)
        return Array(UnsafeRawBufferPointer(start: context.data, count: width * height * 4))
    }

    /// The largest difference of a channel, and the mean of all those of the pixels where either drew.
    private func difference(_ commands: [RenderCommand], from expected: [RenderCommand]? = nil, scale: Double = 2) throws -> (most: Int, mean: Double) {
        let a = try pixels(commands, scale: scale, isAtOnce: true), b = try pixels(expected ?? commands, scale: scale, isAtOnce: false)
        let ground = Array(b[0..<4])
        var most = 0, total = 0, count = 0
        for index in a.indices where a[index] != ground[index % 4] || b[index] != ground[index % 4] {
            let difference = abs(Int(a[index]) - Int(b[index]))
            most = max(most, difference); total += difference; count += 1
        }
        #expect(count > 1000)
        #expect(a != b, "None were drawn at once")
        return (most, Double(total) / Double(max(count, 1)))
    }

    static func lines(_ count: Int, dashed: Bool = false, width: Double = 0.65, alpha: ClosedRange<Double> = 0.06...0.3, seed: UInt64 = 1) -> [RenderCommand] {
        var dice = Dice(state: seed)
        return (0..<count).map { _ in
            .stroke(.init(elements: [.move(dice.point(400, 300)), .line(dice.point(400, 300))]), paint: dice.color(alpha),
                    style: .init(width: width, dash: dashed ? [4, 3] : []))
        }
    }

    static func shapes(_ count: Int, size: ClosedRange<Double>, alpha: ClosedRange<Double> = 0.1...0.95, seed: UInt64 = 2) -> [RenderCommand] {
        var dice = Dice(state: seed)
        return (0..<count).map { index in
            let at = dice.point(400, 300), side = dice.next(size), rect = RenderRect(x: at.x - side, y: at.y - side, width: 2 * side, height: 2 * side)
            let path: RenderPath = switch index % 3 {
            case 0: .ellipse(in: rect)
            case 1: .roundedRect(rect, radius: side / 3)
            default: .init(elements: [.move(at), .line(.init(x: at.x + side, y: at.y)), .line(.init(x: at.x, y: at.y + side)), .close])
            }
            return .fill(path, paint: dice.color(alpha))
        }
    }

    static func outlines(_ count: Int) -> [RenderCommand] {
        shapes(count, size: 20...90, alpha: 0.4...0.5, seed: 5).map { command in
            guard case let .fill(path, paint, _) = command else { return command }
            return .stroke(path, paint: paint, style: .init(width: 1))
        }
    }

    @Test(arguments: [1.0, 2.0]) func linesLookTheSame(scale: Double) throws {
        for (name, commands) in [("thin", Self.lines(300)), ("thick", Self.lines(200, width: 1.4)),
                                 ("dashed", Self.lines(300, dashed: true)), ("strong", Self.lines(80, alpha: 1...1))] {
            // At the edges both are near of how it would be, each on its own side.
            let (_, mean) = try difference([Self.ground] + commands, scale: scale)
            #expect(mean < (name == "strong" ? 9 : 2.5), "\(name): \(mean)")
        }
    }

    @Test(arguments: [1.0, 2.0]) func shapesLookTheSame(scale: Double) throws {
        for (name, commands) in [("small", Self.shapes(1200, size: 1.5...6)), ("large", Self.shapes(60, size: 20...90, alpha: 0.1...0.2)),
                                 ("outlines", Self.outlines(60))] {
            let (most, mean) = try difference([Self.ground] + commands, scale: scale)
            #expect(mean < 1 && (name == "outlines" || most <= 12), "\(name): \(most), \(mean)")
        }
    }

    /// Names among the shapes, some of which are covered later and some not.
    @Test func textsStayInTheirPlace() throws {
        let shapes = Self.shapes(60, size: 20...60, alpha: 0.2...0.8)
        let commands = shapes.enumerated().flatMap { index, shape in
            index % 4 == 3 ? [shape, .text(.init("Name \(index)", fontSize: 14, color: .white), in: .init(x: Double(index * 37 % 330), y: Double(index * 61 % 270), width: 70, height: 20))]
                : [shape]
        }
        let (most, mean) = try difference([Self.ground] + commands)
        #expect(most <= 12 && mean < 1, "\(most), \(mean)")
    }

    @Test func whatIsAroundApplies() throws {
        let around: [([RenderCommand], [RenderCommand])] = [
            ([.save, .transform(.init(a: 0, b: 1, c: -1, d: 0, tx: 300, ty: 10))], [.restore]),
            ([.save, .clip(.roundedRect(.init(x: 40, y: 30, width: 280, height: 200), radius: 40))], [.restore]),
            ([.beginLayer(opacity: 0.4)], [.endLayer]),
        ]
        for (before, after) in around {
            let shapes = Self.shapes(300, size: 5...40)
            // A clip cuts all of them as one: cut one by one, their edges would add up.
            let (most, mean) = try difference([Self.ground] + before + shapes + after,
                                              from: [Self.ground] + before + [.beginLayer()] + shapes + [.endLayer] + after)
            #expect(most <= 14 && mean < 1, "\(before): \(most), \(mean)")
        }
    }

    /// A shadow is kept at one size, and drawn at any other from there.
    @Test(arguments: [0.4, 0.773, 1, 1.37, 2, 3.1]) func shadowsLookTheSame(scale: Double) throws {
        for (name, blur, offset, radius) in [("small", 4.0, RenderPoint(x: 0, y: 0), 6.0), ("moved", 9, .init(x: 3, y: 5), 12), ("wide", 24, .init(x: 0, y: 8), 0)] {
            var dice = Dice(state: 7)
            let commands = (0..<12).flatMap { index -> [RenderCommand] in
                let rect = RenderRect(x: Double(index % 4) * 95 + dice.next(4...30), y: Double(index / 4) * 95 + dice.next(4...30), width: dice.next(40...60), height: dice.next(20...50))
                return [.beginLayer(shadow: .init(offset: offset, blur: blur, color: .init(red: 0.1, green: 0, blue: 0.2, alpha: 0.5))),
                        .fill(index % 3 == 0 ? .ellipse(in: rect) : .roundedRect(rect, radius: radius), paint: dice.color(index % 2 == 0 ? 1...1 : 0.4...0.9)), .endLayer]
            }
            let ground = RenderCommand.fill(.rect(.init(x: 0, y: 0, width: 400, height: 300)), paint: .color(.init(red: 0.6, green: 0.85, blue: 0.95)))
            let (most, mean) = try difference([ground] + commands, scale: scale)
            #expect(most <= 14 && mean < 1.6, "\(name): \(most), \(mean)")
        }
    }

    @Test func itDoesNotDependOnTheBands() {
        var raster = DrawingRaster(width: 300, height: 200)
        for (index, shape) in (Self.lines(200) + Self.shapes(200, size: 3...40)).enumerated() {
            let color = RasterColor(red: Double(index % 3) / 2, green: 0.5, blue: 0.2, alpha: 0.4)
            switch shape {
            case let .stroke(path, _, _):
                guard case let .move(a) = path.elements[0], case let .line(b) = path.elements[1] else { continue }
                raster.addLine(from: a, to: b, width: 1.3, dash: index % 2 == 0 ? (6, 3) : nil, color: color)
            case let .fill(path, _, rule): raster.addShape(path.elements, rule: rule, color: color) { $0 }
            default: break
            }
        }
        let images = [1, 5, 12].map { bands in
            var pixels = [UInt32](repeating: 0, count: 300 * 200)
            pixels.withUnsafeMutableBufferPointer { raster.draw(into: $0.baseAddress!, bands: bands) }
            return pixels
        }
        #expect(images[0].contains { $0 != 0 })
        #expect(images[0] == images[1] && images[0] == images[2])
    }

    @Test func rasterUsesNativeBGRAPixelOrderOnMacOS() {
        var raster = DrawingRaster(width: 4, height: 4)
        raster.addShape(
            [.move(.init(x: 0, y: 0)), .line(.init(x: 4, y: 0)), .line(.init(x: 4, y: 4)), .line(.init(x: 0, y: 4)), .close],
            rule: .nonZero,
            color: RasterColor(red: 1, green: 0.25, blue: 0, alpha: 1)
        ) { $0 }
        var pixels = [UInt32](repeating: 0, count: 16)
        pixels.withUnsafeMutableBufferPointer { raster.draw(into: $0.baseAddress!, bands: 1, workers: 1) }
        let pixel = pixels[5]
        let byte0 = pixel & 0xFF
        let byte2 = (pixel >> 16) & 0xFF
        let byte3 = (pixel >> 24) & 0xFF
        #expect(byte0 == 0 && byte2 == 255 && byte3 == 255)
    }

    @Test func drawClearsUncoveredPixelsInDirtyBuffer() {
        var raster = DrawingRaster(width: 16, height: 16)
        raster.addShape(
            [.move(.init(x: 2, y: 2)), .line(.init(x: 6, y: 2)), .line(.init(x: 6, y: 6)), .line(.init(x: 2, y: 6)), .close],
            rule: .nonZero,
            color: RasterColor(red: 0, green: 1, blue: 0, alpha: 1)
        ) { $0 }
        var pixels = [UInt32](repeating: 0xDEAD_BEEF, count: 16 * 16)
        pixels.withUnsafeMutableBufferPointer { raster.draw(into: $0.baseAddress!, bands: 2, workers: 2) }
        #expect(pixels[0] == 0)
        #expect(pixels[15 * 16 + 15] == 0)
        #expect(pixels[4 * 16 + 4] != 0 && pixels[4 * 16 + 4] != 0xDEAD_BEEF)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RASTER_TIMES"] != nil)) func times() throws {
        func grown(_ commands: [RenderCommand]) -> [RenderCommand] { [.transform(.init(a: 2.15, d: 2.15))] + commands }
        for (name, commands) in [("565 lines", Self.lines(565)), ("565 lines + 768 dots", Self.lines(565) + Self.shapes(768, size: 1.5...4)),
                                 ("dashed", Self.lines(565, dashed: true)), ("768 dots", Self.shapes(768, size: 1.5...4)),
                                 ("30 lines", Self.lines(30)), ("60 dots", Self.shapes(60, size: 1.5...4)), ("16 blobs", Self.shapes(24, size: 20...45)),
                                 ("10000 dots", Self.shapes(10000, size: 1...2))] {
            var told = name
            for isAtOnce in [false, true] {
                RasterizedRun.use = isAtOnce ? .whenFaster : .never
                let context = CGContext(data: nil, width: 1720, height: 1590, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.scaleBy(x: 2, y: 2)
                let list = RenderDisplayList(commands: grown(commands))
                var best = Double.infinity
                for _ in 0..<12 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    try NativeMacRenderer().render(list, in: context)
                    best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                }
                told += String(format: "  %@ %.2f ms", isAtOnce ? "at once" : "one by one", best)
            }
            RasterizedRun.use = .whenFaster
            print("TIME", told)
        }
    }
}
#endif
