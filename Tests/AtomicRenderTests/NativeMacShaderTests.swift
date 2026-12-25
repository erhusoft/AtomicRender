import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

/// The functions of the app and the other filters, down to the pixels.
@MainActor @Suite struct NativeMacShaderTests {
    private static let library = RenderShader.Library.file(
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/shaders.metallib"))
    private let red = RenderColor(red: 1, green: 0, blue: 0), green = RenderColor(red: 0, green: 1, blue: 0)
    private let blue = RenderColor(red: 0, green: 0, blue: 1)
    private let bounds = RenderRect(x: 10, y: 10, width: 20, height: 20)

    private func shader(_ name: String, _ arguments: RenderShader.Argument...) -> RenderShader {
        RenderShader(library: Self.library, name: name, arguments: arguments).over(bounds)
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return (0..<4).map { Int(bytes[y * image.bytesPerRow + x * 4 + $0]) }
    }

    private func isNear(_ a: [Int], _ b: [Int]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= 3 } }

    /// A square, or its left half alone, through a filter.
    private func draw(_ filter: RenderFilter, _ color: RenderColor? = nil, width: Double = 20, scale: Double = 1) throws -> CGImage {
        try NativeMacRenderer().image(.init(commands: [
            .beginFilter(filter, bounds: bounds),
            .fill(.rect(.init(x: 10, y: 10, width: width, height: 20)), paint: .color(color ?? red)), .endFilter,
        ]), width: 40, height: 40, scale: scale)
    }

    @Test func aFunctionSaysTheColorOfEachPixel() throws {
        for scale in [1, 2] {
            // The colors go around, the red one to the blue.
            let image = try draw(.color(shader("swapped")), scale: Double(scale))
            #expect(isNear(try pixel(image, 20 * scale, 20 * scale), [0, 0, 255, 255]))
            #expect(try pixel(image, 5 * scale, 5 * scale)[3] == 0)
        }
        #expect(isNear(try pixel(draw(.color(shader("fade", .floats([0.5])))), 20, 20), [128, 0, 0, 128]))
        // It is asked where nothing is drawn too, but not out of the area.
        let filled = try draw(.color(shader("fill", .color(green))), width: 10)
        #expect(isNear(try pixel(filled, 25, 20), [0, 255, 0, 255]))
        #expect(try pixel(filled, 32, 20)[3] == 0)
    }

    @Test func positionsAndTheRectangleAreThoseOfTheArea() throws {
        let image = try draw(.color(shader("ramp", .boundingRect)))
        #expect(isNear(try pixel(image, 10, 29), [6, 249, 0, 255]))
        #expect(isNear(try pixel(image, 29, 10), [249, 6, 0, 255]))
        let picked = try draw(.color(shader("pick", .colorArray([green, blue]))))
        #expect(isNear(try pixel(picked, 15, 20), [0, 255, 0, 255]))
        #expect(isNear(try pixel(picked, 25, 20), [0, 0, 255, 255]))
    }

    @Test func pixelsAreTakenFromOtherPlaces() throws {
        let moved = try draw(.distortion(shader("shifted", .floats([-5, 0])), reach: .init(x: 5, y: 0)))
        #expect(try pixel(moved, 12, 20)[3] == 0)
        #expect(isNear(try pixel(moved, 32, 20), [255, 0, 0, 255]))
        #expect(try pixel(moved, 37, 20)[3] == 0)
        // As far as it was said.
        let near = try draw(.distortion(shader("shifted", .floats([-5, 0])), reach: .init(x: 0, y: 0)))
        #expect(try pixel(near, 32, 20)[3] == 0)
        let soft = try draw(.layer(shader("soften", .floats([4])), reach: .init(x: 4, y: 0)))
        #expect(isNear(try pixel(soft, 8, 20), [85, 0, 0, 85]))
        #expect(isNear(try pixel(soft, 20, 20), [255, 0, 0, 255]))
    }

    @Test func aFunctionPaintsShapes() throws {
        let checks = shader("checks", .floats([5]), .color(green), .color(blue))
        let image = try NativeMacRenderer().image(.init(commands: [
            .fill(.ellipse(in: bounds), paint: .shader(checks)),
        ]), width: 40, height: 40)
        #expect(isNear(try pixel(image, 21, 21), [0, 255, 0, 255]))
        #expect(isNear(try pixel(image, 17, 21), [0, 0, 255, 255]))
        #expect(try pixel(image, 11, 11)[3] == 0)
    }

    @Test func aDrawingIsAnArgument() throws {
        let half = RenderDisplayList(commands: [.fill(.rect(.init(x: 0, y: 0, width: 5, height: 10)), paint: .color(blue))])
        let image = try draw(.color(shader("photo", .image(half, width: 10, height: 10, scale: 2))))
        // The function spreads it over 40 points.
        #expect(isNear(try pixel(image, 15, 20), [0, 0, 255, 255]))
        #expect(try pixel(image, 29, 20)[3] < 255)
    }

    @Test func whatCannotBeCalledChangesNoColorAndDrawsNothingElse() throws {
        for wrong in [shader("missing"), shader("swapped", .floats([1])), shader("fade"), shader("fade", .floats([1, 2])),
                      RenderShader(library: .data(Data([1, 2])), name: "swapped").over(bounds)] {
            #expect(isNear(try pixel(draw(.color(wrong)), 20, 20), [255, 0, 0, 255]))
            #expect(try pixel(draw(.layer(wrong, reach: .init(x: 0, y: 0))), 20, 20)[3] == 0)
            #expect(try pixel(draw(.distortion(wrong, reach: .init(x: 0, y: 0))), 20, 20)[3] == 0)
        }
    }

    @Test func aThresholdLeavesAColor() throws {
        func color(_ opacity: Double, _ low: Double, _ high: Double) throws -> [Int] {
            try pixel(draw(.alphaThreshold(min: low, max: high, color: green), .init(red: 1, green: 0, blue: 0, alpha: opacity)), 20, 20)
        }
        #expect(isNear(try color(0.6, 0.5, 1), [0, 255, 0, 255]))
        #expect(isNear(try color(1, 0.5, 1), [0, 255, 0, 255]))
        #expect(try color(0.4, 0.5, 1)[3] == 0)
        #expect(try color(0.8, 0.5, 0.7)[3] == 0)
    }

    @Test func shadowsAreAboveOrAloneOrOfWhatIsEmpty() throws {
        func shadow(_ options: RenderFilter.ShadowOptions) throws -> CGImage {
            try draw(.shadow(RenderShadow(offset: .init(x: 5, y: 0), blur: 0, color: blue), options: options))
        }
        let under = try shadow([])
        #expect(try isNear(try pixel(under, 20, 20), [255, 0, 0, 255]) && isNear(try pixel(under, 33, 20), [0, 0, 255, 255]))
        let above = try shadow(.above)
        #expect(try isNear(try pixel(above, 12, 20), [255, 0, 0, 255]) && isNear(try pixel(above, 20, 20), [0, 0, 255, 255]))
        let only = try shadow(.only)
        #expect(try pixel(only, 12, 20)[3] == 0)
        #expect(isNear(try pixel(only, 20, 20), [0, 0, 255, 255]))
        let inverted = try shadow([.only, .inverted])
        #expect(try isNear(try pixel(inverted, 12, 20), [0, 0, 255, 255]) && isNear(try pixel(inverted, 38, 38), [0, 0, 255, 255]))
        #expect(try pixel(inverted, 20, 20)[3] == 0)
    }

    @Test func aFilterThatIsNotClosedIsAnError() {
        #expect(throws: RenderError.unbalancedState) {
            try NativeMacRenderer().image(.init(commands: [.beginFilter(.color(shader("swapped")), bounds: bounds)]), width: 10, height: 10)
        }
    }

    @Test func whatAFunctionPaintsIsDrawnWhole() throws {
        func list(_ color: RenderColor) -> RenderDisplayList {
            .init(commands: [.beginFilter(.layer(shader("soften", .floats([4])), reach: .init(x: 4, y: 0)), bounds: bounds),
                             .fill(.rect(.init(x: 15, y: 15, width: 2, height: 2)), paint: .color(color)), .endFilter])
        }
        let area = try #require(list(red).changes(from: list(blue), in: .init(x: 0, y: 0, width: 40, height: 40)).first)
        #expect(area.x <= 11 && area.x + area.width >= 21)
    }

    @Test func aPageOfCoreGraphicsHasItsPixelsWhereTheyWereDrawn() throws {
        let page = try #require(RenderPage(width: 40, height: 30, scale: 2, transform: .init(tx: 5, ty: 0)))
        #expect(page.context.boundingBoxOfClipPath.width == 40)
        page.context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        page.context.fill(CGRect(x: 5, y: 4, width: 10, height: 6))
        page.context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        page.context.fill(CGRect(x: 5, y: 4, width: 10, height: 1))
        let (bitmap, area) = try #require(page.finish())
        #expect(area == RenderRect(x: 10, y: 4, width: 10, height: 6))
        let image = try NativeMacRenderer().image(.init(commands: [.image(.init(source: .bitmap(bitmap)), in: area)]), width: 40, height: 30)
        #expect(try isNear(try pixel(image, 12, 4), [0, 0, 255, 255]) && isNear(try pixel(image, 12, 8), [255, 0, 0, 255]))
        #expect(RenderPage(width: 0, height: 30, scale: 2, transform: .init()) == nil)
        #expect(try #require(RenderPage(width: 4, height: 3, scale: 2, transform: .init())).finish() == nil)
    }
}
#endif
