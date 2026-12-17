import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

@MainActor @Suite struct NativeMacBlurTests {
    private func alpha(_ image: CGImage, _ x: Int, _ y: Int) throws -> Int {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return Int(bytes[y * image.bytesPerRow + x * 4 + 3])
    }

    private let square = RenderPath.rect(.init(x: 20, y: 20, width: 20, height: 20))
    private let bounds = RenderRect(x: 20, y: 20, width: 20, height: 20)

    @Test func aBlurSpreadsTheEdgesOfWhatItHolds() throws {
        let renderer = NativeMacRenderer()
        let sharp = try renderer.image(.init(commands: [.fill(square, paint: .color(.white))]), width: 60, height: 60)
        let blurred = try renderer.image(.init(commands: [
            .beginBlur(radius: 4, bounds: bounds), .fill(square, paint: .color(.white)), .endBlur,
        ]), width: 60, height: 60)
        #expect(try alpha(sharp, 17, 30) == 0)
        #expect(try alpha(blurred, 17, 30) > 10)         // Spread outside the square.
        #expect(try alpha(blurred, 21, 30) < 250)        // Softened inside its edge.
        #expect(try alpha(blurred, 30, 30) > 240)        // The middle stays solid.
        #expect(try alpha(blurred, 2, 2) == 0)           // Far away nothing is drawn.
    }

    @Test func aBlurKeepsItsPlaceAtAnyScaleAndUnderATransform() throws {
        let renderer = NativeMacRenderer()
        let scaled = try renderer.image(.init(commands: [
            .beginBlur(radius: 4, bounds: bounds), .fill(square, paint: .color(.white)), .endBlur,
        ]), width: 60, height: 60, scale: 2)
        #expect(try alpha(scaled, 60, 60) > 240)
        #expect(try alpha(scaled, 34, 60) > 10)
        let moved = try renderer.image(.init(commands: [
            .save, .transform(.init(a: 1, d: 1, tx: 10, ty: 0)),
            .beginBlur(radius: 4, bounds: bounds), .fill(square, paint: .color(.white)), .endBlur,
            .restore,
        ]), width: 60, height: 60)
        #expect(try alpha(moved, 40, 30) > 240)
        #expect(try alpha(moved, 22, 30) < 20)
    }

    @Test func aZeroRadiusDrawsAsIsAndUnclosedBlursFail() throws {
        let renderer = NativeMacRenderer()
        let image = try renderer.image(.init(commands: [
            .beginBlur(radius: 0, bounds: bounds), .fill(square, paint: .color(.white)), .endBlur,
        ]), width: 60, height: 60)
        #expect(try alpha(image, 17, 30) == 0)
        #expect(try alpha(image, 21, 30) == 255)
        #expect(throws: RenderError.unbalancedState) {
            try renderer.image(.init(commands: [.beginBlur(radius: 2, bounds: bounds), .save, .endBlur, .restore]),
                               width: 10, height: 10)
        }
        #expect(throws: RenderError.unbalancedState) {
            try renderer.image(.init(commands: [.beginBlur(radius: 2, bounds: bounds)]), width: 10, height: 10)
        }
    }
}
#endif
