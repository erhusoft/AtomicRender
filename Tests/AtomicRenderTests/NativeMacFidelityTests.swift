import Testing
import AtomicRender
#if os(macOS)
import AppKit

/// Cases that showed up in a real window.
@MainActor @Suite struct NativeMacFidelityTests {
    private struct Canvas {
        let context: CGContext

        init(width: Int, height: Int, scale: Double = 1) {
            context = CGContext(data: nil, width: Int(Double(width) * scale), height: Int(Double(height) * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.translateBy(x: 0, y: Double(context.height))
            context.scaleBy(x: scale, y: -scale)
        }

        /// The pixels whose alpha passes `test`, as columns and rows from the top.
        func pixels(where test: (UInt8) -> Bool) -> [(x: Int, y: Int)] {
            let data = context.data!.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
            var found: [(Int, Int)] = []
            for y in 0..<context.height {
                for x in 0..<context.width where test(data[y * context.bytesPerRow + x * 4 + 3]) {
                    found.append((x, y))
                }
            }
            return found
        }

        var painted: Int { pixels { $0 > 0 }.count }
        var softEdge: Int { pixels { $0 > 20 && $0 < 235 }.count }
    }

    /// The size text layout gives a single line, which is measured with AppKit.
    private func measured(_ string: String, size: Double, bold: Bool) -> RenderRect {
        let bounds = (string as NSString).boundingRect(
            with: NSSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: size, weight: bold ? .bold : .regular)])
        return RenderRect(x: 4, y: 4, width: bounds.width.rounded(.up), height: bounds.height.rounded(.up))
    }

    @Test(arguments: [11.0, 13.0, 16.0, 24.0, 40.0], [false, true])
    func aLineIsDrawnInTheSystemFontInsideTheRectAppKitMeasures(size: Double, bold: Bool) throws {
        let string = "WWWW gjpqy WWWW"
        let rect = measured(string, size: size, bold: bold)
        let canvas = Canvas(width: 500, height: 100)
        try NativeMacRenderer().render(
            .init(commands: [.text(.init(string, fontSize: size, isBold: bold), in: rect)]), in: canvas.context)
        let ink = canvas.pixels { $0 > 0 }
        // A single line, as wide as the system font makes it.
        let right = try #require(ink.map(\.x).max())
        #expect(abs(Double(right) - (rect.x + rect.width)) <= 3)
        #expect(Double(ink.map(\.y).max() ?? 0) <= rect.y + rect.height + 2)
    }

    @Test func textTallerThanOneLineWraps() throws {
        let canvas = Canvas(width: 200, height: 100)
        try NativeMacRenderer().render(
            .init(commands: [.text(.init("one two three four five", fontSize: 16), in: .init(x: 0, y: 0, width: 90, height: 57))]),
            in: canvas.context)
        let ink = canvas.pixels { $0 > 0 }
        #expect((ink.map(\.x).max() ?? 200) <= 92)
        #expect((ink.map(\.y).max() ?? 0) > 40)
    }

    @Test func aMissingImageDoesNotStopTheRestOfTheFrame() {
        let canvas = Canvas(width: 40, height: 20)
        #expect(throws: RenderError.imageUnavailable) {
            try NativeMacRenderer().render(.init(commands: [
                .beginLayer(),
                .image(.init(source: .named("no-such-image", bundlePath: nil)), in: .init(x: 0, y: 0, width: 10, height: 10)),
                .fill(.rect(.init(x: 20, y: 0, width: 10, height: 10)), paint: .color(.black)),
                .endLayer,
            ]), in: canvas.context)
        }
        #expect(canvas.painted == 100)
    }

    @Test func symbolsAreAsSharpAsTheScaleOfTheContext() throws {
        // What AppKit itself draws into a context of twice the resolution.
        let reference = Canvas(width: 60, height: 50, scale: 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: reference.context, flipped: true)
        let symbol = try #require(NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 30, weight: .regular)))
        symbol.draw(in: NSRect(x: 10, y: 10, width: 36, height: 34), from: .zero, operation: .sourceOver,
                    fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()

        let canvas = Canvas(width: 60, height: 50, scale: 2)
        try NativeMacRenderer().render(.init(commands: [
            .image(.init(source: .systemSymbol("star.fill", pointSize: 30, tint: .black)), in: .init(x: 10, y: 10, width: 36, height: 34)),
        ]), in: canvas.context)
        #expect(Double(canvas.softEdge) < Double(reference.softEdge) * 1.5)
    }

    @Test func namedImagesAreAsSharpAsTheScaleOfTheContext() throws {
        let circle = NSImage(size: NSSize(width: 30, height: 30), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        #expect(circle.setName("atomic-render-circle"))
        defer { circle.setName(nil) }
        let canvas = Canvas(width: 40, height: 40, scale: 2)
        try NativeMacRenderer().render(.init(commands: [
            .image(.init(source: .named("atomic-render-circle", bundlePath: nil)), in: .init(x: 5, y: 5, width: 30, height: 30)),
        ]), in: canvas.context)
        // One pixel of anti-aliasing around the circle, not the two or three of a stretched bitmap.
        #expect(canvas.softEdge < 250)
    }
}
#endif
