import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

@MainActor @Suite struct NativeMacColorMatrixTests {
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        let i = y * image.bytesPerRow + x * 4
        return (0..<4).map { Int(bytes[i + $0]) }
    }

    private let square = RenderPath.rect(.init(x: 10, y: 10, width: 20, height: 20))
    private let bounds = RenderRect(x: 10, y: 10, width: 20, height: 20)

    private func draw(_ matrix: RenderColorMatrix, _ color: RenderColor, scale: Double = 1) throws -> CGImage {
        try NativeMacRenderer().image(.init(commands: [
            .beginColorMatrix(matrix, bounds: bounds), .fill(square, paint: .color(color)), .endColorMatrix,
        ]), width: 40, height: 40, scale: scale)
    }

    @Test func theIdentityMatrixDrawsAsIs() throws {
        #expect(try pixel(draw(.identity, RenderColor(red: 1, green: 0, blue: 0)), 20, 20) == [255, 0, 0, 255])
    }

    @Test func aMatrixRecolorsWhatItHolds() throws {
        let invert = RenderColorMatrix(
            r: [-1, 0, 0, 0, 1], g: [0, -1, 0, 0, 1], b: [0, 0, -1, 0, 1], a: [0, 0, 0, 1, 0])
        #expect(try pixel(draw(invert, RenderColor(red: 1, green: 1, blue: 1)), 20, 20) == [0, 0, 0, 255])
        let toGray = RenderColorMatrix(
            r: [0.25, 0.5, 0.25, 0, 0], g: [0.25, 0.5, 0.25, 0, 0], b: [0.25, 0.5, 0.25, 0, 0], a: [0, 0, 0, 1, 0])
        let gray = try pixel(draw(toGray, RenderColor(red: 1, green: 0, blue: 0)), 20, 20)
        #expect(gray[0] == gray[1] && gray[1] == gray[2])
        #expect(abs(gray[0] - 64) <= 2)
    }

    @Test func aMatrixKeepsTransparencyAndItsPlaceAtAnyScale() throws {
        let invert = RenderColorMatrix(
            r: [-1, 0, 0, 0, 1], g: [0, -1, 0, 0, 1], b: [0, 0, -1, 0, 1], a: [0, 0, 0, 1, 0])
        let image = try draw(invert, RenderColor(red: 1, green: 1, blue: 1), scale: 2)
        #expect(try pixel(image, 40, 40) == [0, 0, 0, 255])
        #expect(try pixel(image, 4, 4)[3] == 0)
        #expect(throws: RenderError.unbalancedState) {
            try NativeMacRenderer().image(.init(commands: [.beginColorMatrix(.identity, bounds: bounds)]),
                                          width: 10, height: 10)
        }
    }
}
#endif
