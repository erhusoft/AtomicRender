import Testing
import AtomicRender
#if os(macOS)
import AppKit

/// Conic gradients, and the caps and joins of strokes.
@MainActor @Suite struct NativeMacConicAndStrokeTests {
    /// The RGBA bytes of `commands` drawn at 1x in a 100 by 100 canvas, top row first.
    private func pixels(_ commands: [RenderCommand]) throws -> (Int, Int) -> (UInt8, UInt8, UInt8, UInt8) {
        let context = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: 100)
        context.scaleBy(x: 1, y: -1)
        try NativeMacRenderer().render(.init(commands: commands), in: context)
        let data = try #require(context.data).bindMemory(to: UInt8.self, capacity: 40_000)
        let bytes = Array(UnsafeBufferPointer(start: data, count: 40_000))
        return { x, y in let i = (y * 100 + x) * 4; return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]) }
    }

    private let red = RenderColor(red: 1, green: 0, blue: 0, alpha: 1)
    private let blue = RenderColor(red: 0, green: 0, blue: 1, alpha: 1)

    @Test func aConicGradientTurnsAroundItsCenterFromItsAngle() throws {
        let paint = RenderPaint.conicGradient(
            stops: [.init(color: red, location: 0), .init(color: blue, location: 1)],
            center: .init(x: 50, y: 50), angle: 0)
        let pixel = try pixels([.fill(.rect(.init(x: 0, y: 0, width: 100, height: 100)), paint: paint)])
        // Just past the start, to the right of the center: red. Three quarters of the way, clockwise on screen: blue.
        let start = pixel(95, 52)
        let late = pixel(52, 5)
        #expect(start.0 > 200 && start.2 < 60)
        #expect(late.2 > 120 && late.0 < 130)
    }

    @Test func roundCapsReachPastTheEndsOfALine() throws {
        let line = RenderPath(elements: [.move(.init(x: 20, y: 50)), .line(.init(x: 80, y: 50))])
        let butt = try pixels([.stroke(line, paint: .color(red), style: .init(width: 20))])
        let round = try pixels([.stroke(line, paint: .color(red), style: .init(width: 20, lineCap: .round))])
        #expect(butt(14, 50).3 == 0)
        #expect(round(14, 50).3 > 200)
    }

    @Test func bevelJoinsCutTheCornerThatMiterJoinsKeep() throws {
        let corner = RenderPath(elements: [.move(.init(x: 20, y: 80)), .line(.init(x: 50, y: 20)), .line(.init(x: 80, y: 80))])
        let miter = try pixels([.stroke(corner, paint: .color(red), style: .init(width: 16))])
        let bevel = try pixels([.stroke(corner, paint: .color(red), style: .init(width: 16, lineJoin: .bevel))])
        #expect(miter(50, 6).3 > 200)
        #expect(bevel(50, 6).3 == 0)
    }
}
#endif
