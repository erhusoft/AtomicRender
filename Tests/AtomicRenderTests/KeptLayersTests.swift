import Foundation
import Testing
@testable import AtomicRender
#if os(macOS)
import CoreGraphics

/// Groups with a shadow are drawn from an image from the second time on. They have to look the same.
@MainActor @Suite("Kept layers", .serialized) struct KeptLayersTests {
    private func panel(_ line: String = "Panel", x: Double = 20.25, opacity: Double = 0.9, offset: RenderPoint = .init(x: 3, y: 6)) -> [RenderCommand] {
        [.beginLayer(opacity: opacity, shadow: .init(offset: offset, blur: 8, color: .init(red: 0, green: 0, blue: 0, alpha: 0.5))),
         .fill(.roundedRect(.init(x: x, y: 20, width: 90, height: 50), radius: 8), paint: .color(.init(red: 0.9, green: 0.95, blue: 1))),
         .text(.init(line, fontSize: 13), in: .init(x: x + 10, y: 30, width: 70, height: 18)), .endLayer]
    }

    private func pixels(_ commands: [RenderCommand], scale: Double = 2, image: CGImage? = nil) throws -> [UInt8] {
        let width = Int(150 * scale), height = Int(100 * scale)
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: Double(height))
        context.scaleBy(x: scale, y: -scale)
        let ground = RenderCommand.fill(.rect(.init(x: 0, y: 0, width: 150, height: 100)), paint: .color(.init(red: 0.3, green: 0.6, blue: 0.4)))
        try NativeMacRenderer(imageResolver: image.map { image in { _ in image } }).render(RenderDisplayList(commands: [ground] + commands), in: context)
        return Array(UnsafeRawBufferPointer(start: context.data, count: width * height * 4))
    }

    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Int { zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) } }

    @Test(arguments: [1.0, 2.0]) func itLooksTheSame(scale: Double) throws {
        KeptLayers.forget()
        let made = KeptLayers.made
        let first = try pixels(panel(), scale: scale)
        #expect(KeptLayers.made == made)
        for _ in 0..<2 { #expect(difference(first, try pixels(panel(), scale: scale)) <= 2) }
        #expect(KeptLayers.made == made + 1)
    }

    @Test func oneThatChangesIsDrawnAgain() throws {
        KeptLayers.forget()
        for _ in 0..<2 { _ = try pixels(panel()) }
        for other in [panel("Other"), panel(x: 21), panel(opacity: 0.5), panel(offset: .init(x: -3, y: 6))] {
            KeptLayers.isEnabled = false
            let alone = try pixels(other)
            KeptLayers.isEnabled = true
            for _ in 0..<3 { #expect(difference(alone, try pixels(other)) <= 2) }
        }
    }

    @Test func anotherImageOfTheSameNameIsDrawn() throws {
        func image(_ gray: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            return try #require(context.makeImage())
        }
        KeptLayers.forget()
        var commands = panel()
        commands.insert(.image(.init(source: .named("Picture", bundlePath: nil)), in: .init(x: 40, y: 30, width: 30, height: 30)), at: 2)
        let dark = try image(0.1), light = try image(0.9)
        for _ in 0..<2 { _ = try pixels(commands, image: dark) }
        #expect(difference(try pixels(commands, image: dark), try pixels(commands, image: light)) > 100)
    }

    @Test func whatIsAroundAppliesToTheWhole() throws {
        for around in [([RenderCommand.save, .transform(.init(tx: 7.5, ty: 3))], [RenderCommand.restore]),
                       ([.save, .clip(.rect(.init(x: 0, y: 0, width: 60, height: 60)))], [.restore]),
                       ([.save, .clip(.roundedRect(.init(x: 15, y: 15, width: 80, height: 45), radius: 9))], [.restore]),
                       ([.beginLayer(opacity: 0.4)], [.endLayer]), ([.save, .blend(.multiply)], [.restore])] {
            KeptLayers.isEnabled = false
            let alone = try pixels(around.0 + panel() + around.1)
            KeptLayers.isEnabled = true
            for _ in 0..<3 { #expect(difference(alone, try pixels(around.0 + panel() + around.1)) <= 2) }
        }
    }
}
#endif
