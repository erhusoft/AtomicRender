import AtomicRender
import Testing
#if os(macOS)
import CoreGraphics

/// Layers, masks and blend modes, in the bitmaps they are drawn on.
@MainActor @Suite struct NativeMacLayerTests {
    private func color(_ commands: [RenderCommand], _ x: Int, _ y: Int, in space: CGColorSpace? = nil) throws -> [Int] {
        let image = try NativeMacRenderer(effectColorSpace: space).image(.init(commands: commands), width: 40, height: 40)
        let bytes = try #require(CFDataGetBytePtr(try #require(image.dataProvider?.data)))
        return (0..<4).map { Int(bytes[y * image.bytesPerRow + x * 4 + $0]) }
    }

    private let all = RenderRect(x: 0, y: 0, width: 40, height: 40)
    private let square = RenderRect(x: 10, y: 10, width: 20, height: 20)
    private let red = RenderColor(red: 1, green: 0, blue: 0, alpha: 1), blue = RenderColor(red: 0, green: 0, blue: 1, alpha: 1)

    private func fill(_ rect: RenderRect, _ color: RenderColor) -> RenderCommand { .fill(.rect(rect), paint: .color(color)) }

    @Test func aMaskFadesOnce() throws {
        let faded = try color([.beginMask(.init(commands: [fill(square, .black)]), bounds: all), .opacity(0.5), fill(all, red), .endMask], 20, 20)
        #expect(abs(faded[3] - 128) < 3)
    }

    @Test func aStencilLetsWhatIsBehindBeBlended() throws {
        let commands: [RenderCommand] = [
            fill(all, red), .save, .clipToMask(.init(commands: [fill(square, .black)]), bounds: all), .blend(.multiply), fill(all, blue), .restore,
        ]
        #expect(try color(commands, 20, 20) == [0, 0, 0, 255])
        #expect(try color(commands, 2, 2) == [255, 0, 0, 255])
        // In parts where it is not opaque.
        let half = RenderCommand.clipToMask(.init(commands: [fill(square, .init(red: 0, green: 0, blue: 0, alpha: 0.5))]), bounds: all)
        #expect(abs(try color([fill(all, red), .save, half, fill(all, blue), .restore], 20, 20)[2] - 128) < 3)
    }

    @Test func aStencilKeepsItsPlaceWhenTheContextIsTurned() throws {
        let corner = RenderRect(x: 0, y: 0, width: 10, height: 10)
        let commands: [RenderCommand] = [
            .save, .transform(.init(a: -1, d: 1, tx: 40, ty: 0)), .clipToMask(.init(commands: [fill(corner, .black)]), bounds: all),
            fill(all, blue), .restore,
        ]
        #expect(try color(commands, 35, 5)[2] == 255)
        #expect(try color(commands, 5, 5)[3] == 0)
        #expect(try color(commands, 35, 35)[3] == 0)
    }

    @Test func aShadowTurnsWithWhatCastsIt() throws {
        let shadow = RenderShadow(offset: .init(x: 6, y: 0), blur: 0, color: .black)
        let upright: [RenderCommand] = [.beginLayer(shadow: shadow), fill(square, red), .endLayer]
        #expect(try color(upright, 33, 20)[3] == 255)
        // A quarter of a turn: what went right goes down.
        let turned: [RenderCommand] = [.save, .transform(.init(a: 0, b: 1, c: -1, d: 0, tx: 40, ty: 0))] + upright + [.restore]
        #expect(try color(turned, 20, 33)[3] == 255)
        #expect(try color(turned, 33, 20)[3] == 0)
        #expect(try color(turned, 20, 7)[3] == 0)
    }

    @Test func aShadowInsideAColorEffectGoesTheSameWay() throws {
        let shadow = RenderShadow(offset: .init(x: 0, y: 6), blur: 0, color: .black)
        let same = RenderColorMatrix(r: [1, 0, 0, 0, 0], g: [0, 1, 0, 0, 0], b: [0, 0, 1, 0, 0], a: [0, 0, 0, 1, 0])
        let commands: [RenderCommand] = [
            .beginColorMatrix(same, bounds: all), .beginLayer(shadow: shadow), fill(square, red), .endLayer, .endColorMatrix,
        ]
        #expect(try color(commands, 20, 33)[3] == 255)
        #expect(try color(commands, 20, 7)[3] == 0)
    }

    @Test func colorEffectsWorkOnTheColorsOfTheScreen() throws {
        let invert = RenderColorMatrix(r: [-1, 0, 0, 0, 1], g: [0, -1, 0, 0, 1], b: [0, 0, -1, 0, 1], a: [0, 0, 0, 1, 0])
        let commands: [RenderCommand] = [
            .beginColorMatrix(invert, bounds: all), fill(all, .init(red: 0.2, green: 0.8, blue: 0.3, alpha: 1)), .endColorMatrix,
        ]
        let plain = try color(commands, 20, 20), wide = try color(commands, 20, 20, in: CGColorSpace(name: CGColorSpace.displayP3))
        #expect(abs(plain[0] - 204) < 3 && abs(plain[1] - 51) < 3 && abs(plain[2] - 178) < 3)
        #expect(plain != wide)
    }
}
#endif
