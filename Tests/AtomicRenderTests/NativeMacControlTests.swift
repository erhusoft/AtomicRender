import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> (r: Int, g: Int, b: Int, a: Int) {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let at = y * image.bytesPerRow + x * 4
    return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]), Int(bytes[at + 3]))
}

/// The rows and columns where something was drawn.
private func inked(_ image: CGImage) throws -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
    var xs: [Int] = [], ys: [Int] = []
    for y in 0..<image.height {
        for x in 0..<image.width where try pixel(image, x, y).a > 40 {
            xs.append(x)
            ys.append(y)
        }
    }
    guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return nil }
    return (x0...x1, y0...y1)
}

@MainActor @Suite struct NativeMacControlTests {
    private let renderer = NativeMacRenderer()
    private let rect = RenderRect(x: 10, y: 10, width: 65, height: 20)

    private func image(_ control: RenderControl) throws -> CGImage {
        try renderer.image(.init(commands: [.control(control, in: rect)]), width: 85, height: 40)
    }

    @Test func aPushButtonBezelFillsItsRectangle() throws {
        let image = try image(RenderControl(.pushButton))
        let ink = try #require(try inked(image))
        // The bezel covers the rectangle, give or take its edge, with a shadow of a point or so below.
        #expect(abs(ink.columns.lowerBound - 10) <= 1 && abs(ink.columns.upperBound - 74) <= 1)
        #expect(abs(ink.rows.lowerBound - 10) <= 1 && (30...32).contains(ink.rows.upperBound))
        let middle = try pixel(image, 40, 20)
        #expect(middle.r > 240 && middle.g > 240 && middle.b > 240 && middle.a > 240)
    }

    @Test func theStateOfAPushButtonChangesItsLook() throws {
        let plain = try pixel(image(RenderControl(.pushButton)), 40, 20)
        let pressed = try pixel(image(RenderControl(.pushButton, isPressed: true)), 40, 20)
        let prominent = try pixel(image(RenderControl(.pushButton, isProminent: true)), 40, 20)
        let dark = try pixel(image(RenderControl(.pushButton, isDark: true)), 40, 20)
        #expect(pressed.r < plain.r)
        #expect(prominent.b > prominent.r + 60)
        #expect(dark.r < 150)
    }
}
#endif
