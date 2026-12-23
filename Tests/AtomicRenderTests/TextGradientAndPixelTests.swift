#if canImport(AppKit)
import AppKit
import Testing
@testable import AtomicRender

@Suite @MainActor struct TextGradientAndPixelTests {
    private let gradient = RenderTextGradient(.linearGradient(
        stops: [.init(color: .init(red: 1, green: 0, blue: 0), location: 0), .init(color: .init(red: 0, green: 0, blue: 1), location: 1)],
        start: .init(x: 0, y: 0.5), end: .init(x: 1, y: 0.5)))

    private func text(_ string: String, size: Double = 40) -> RenderText {
        var text = RenderText(string, fontSize: size)
        text.weight = 900
        return text
    }

    /// The pixels of a text drawn from the corner of an image.
    private func pixels(_ text: RenderText, width: Int, height: Int) throws -> [UInt8] {
        let list = RenderDisplayList(commands: [.text(text, in: RenderRect(x: 0, y: 0, width: Double(width), height: Double(height)))])
        let image = try NativeMacRenderer().image(list, width: Double(width), height: Double(height))
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return data
    }

    /// The colors of the solid pixels in a column.
    private func column(_ x: Int, _ data: [UInt8], width: Int, height: Int) -> [[UInt8]] {
        (0..<height).compactMap { y in
            let i = (y * width + x) * 4
            return data[i + 3] == 255 ? Array(data[i..<i + 3]) : nil
        }
    }

    @Test func aGradientGoesFromTheFirstLetterToTheLast() throws {
        var shown = text("HHHH")
        shown.gradient = gradient
        let data = try pixels(shown, width: 160, height: 50)
        let left = column(8, data, width: 160, height: 50), right = (100..<140).reversed().lazy
            .map { self.column($0, data, width: 160, height: 50) }.first { !$0.isEmpty } ?? []
        #expect(!left.isEmpty && left.allSatisfy { $0[0] > 220 && $0[2] < 40 })
        #expect(!right.isEmpty && right.allSatisfy { $0[0] < 40 && $0[2] > 210 })
    }

    @Test func partsWithTheSameGradientShareItAndTheOthersKeepTheirColor() throws {
        var shown = text("HHHH")
        shown.color = .init(red: 0, green: 1, blue: 0)
        var first = RenderTextRun(location: 0, length: 1), last = RenderTextRun(location: 3, length: 1)
        (first.gradient, last.gradient) = (gradient, gradient)
        shown.runs = [first, last]
        let data = try pixels(shown, width: 160, height: 50)
        let solid = (0..<160).map { column($0, data, width: 160, height: 50) }
        #expect(solid[8].allSatisfy { $0[0] > 220 && $0[1] < 10 })
        // The letters in between are green, with nothing of the gradient.
        #expect(solid[40..<56].joined().contains([0, 255, 0]))
        // The last letter goes on where the first one left it, not from the start again.
        let end = solid[110..<140].joined()
        #expect(!end.isEmpty && end.allSatisfy { $0[0] < 90 && $0[1] < 10 })
    }

    @Test func aLineUnderAGradientKeepsItsOwnColor() throws {
        var shown = text("HH")
        shown.gradient = gradient
        shown.isUnderlined = true
        shown.underlineStyle = RenderText.LineStyle(pattern: .solid, color: .init(red: 0, green: 1, blue: 0))
        let data = try pixels(shown, width: 80, height: 60)
        #expect((0..<80).contains { column($0, data, width: 80, height: 60).last == [0, 255, 0] })
        shown.underlineStyle = nil
        let plain = try pixels(shown, width: 80, height: 60)
        #expect(!(0..<80).contains { column($0, plain, width: 80, height: 60).contains([0, 255, 0]) })
    }

    @Test func linesStandOnThePixelsOfTheScreen() {
        var shown = RenderText("A\nB\nC", fontSize: 13)
        shown.style = .body
        shown.lineSpacing = 1
        // The lines are 16.31 points apart.
        func last(_ scale: Double) -> Double {
            shown.displayScale = scale
            return RenderTextMeasures.of(shown).measure(width: nil).baselines.last
        }
        #expect(last(1) == 46)
        #expect(last(2) == 46)
        #expect(abs(last(3) - 137.0 / 3) < 1e-9)
    }

    @Test func aStyleIsAsTallAsItsLettersNeed() {
        func height(_ style: RenderText.Style, _ size: Double, _ design: RenderText.Design = .default) -> Double {
            var shown = RenderText("Hg", fontSize: size)
            (shown.style, shown.design) = (style, design)
            return RenderTextMeasures.of(shown).measure(width: nil).size.height
        }
        #expect(height(.body, 13) == 16 && height(.title3, 15) == 19)
        #expect(abs(height(.largeTitle, 26) - 30.62) < 0.01)
        #expect(abs(height(.title2, 17) - 20.02) < 0.01)
        #expect(abs(height(.body, 13, .serif) - 15.51) < 0.01)
    }
}
#endif
