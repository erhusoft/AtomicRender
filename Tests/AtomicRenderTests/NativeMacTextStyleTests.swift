import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

/// The rows of `image` that hold any ink, top first.
private func inkedRows(_ image: CGImage) throws -> [Int] {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    return (0..<image.height).filter { y in
        (0..<image.width).contains { x in bytes[y * image.bytesPerRow + x * 4 + 3] > 40 }
    }
}

@MainActor @Suite struct NativeMacTextStyleTests {
    private let renderer = NativeMacRenderer()

    private func image(_ text: RenderText, width: Double = 200, height: Double = 80) throws -> CGImage {
        try renderer.image(.init(commands: [.text(text, in: RenderRect(x: 0, y: 0, width: width, height: height))]),
                           width: width, height: height)
    }

    @Test func aTextThatFitsKeepsItsSize() {
        var text = RenderText("corto", fontSize: 20); text.lineLimit = 1; text.minimumScaleFactor = 0.5
        let fit = NativeMacRenderer.fit(of: text, width: 300)
        #expect(fit.fontSize == 20 && fit.kerning == 0 && !fit.isTruncated)
    }

    @Test func aMinimumScaleFactorShrinksTheTextUntilItFits() {
        let string = "un texto bastante largo para el espacio"
        var text = RenderText(string, fontSize: 20); text.lineLimit = 1
        let full = NativeMacRenderer.size(of: text, width: nil).width
        let width = (full * 0.7).rounded()
        #expect(NativeMacRenderer.fit(of: text, width: width).isTruncated)
        text.minimumScaleFactor = 0.5
        let fit = NativeMacRenderer.fit(of: text, width: width)
        #expect(!fit.isTruncated)
        #expect(fit.fontSize < 20 && fit.fontSize >= 10)
        #expect(NativeMacRenderer.size(of: text, width: width).width <= width)
    }

    @Test func theTextShrinksNoFurtherThanTheFactorAndThenTruncates() {
        var text = RenderText(String(repeating: "palabra ", count: 20), fontSize: 20)
        text.lineLimit = 1; text.minimumScaleFactor = 0.8
        let fit = NativeMacRenderer.fit(of: text, width: 100)
        #expect(fit.fontSize == 16 && fit.isTruncated)
    }

    @Test func tighteningMakesASlightlyWideTextFitWithoutShrinking() {
        var text = RenderText("ajustado al borde", fontSize: 16); text.lineLimit = 1
        let full = NativeMacRenderer.size(of: text, width: nil).width
        let width = (full * 0.98).rounded(.down)
        #expect(NativeMacRenderer.fit(of: text, width: width).isTruncated)
        text.allowsTightening = true
        let fit = NativeMacRenderer.fit(of: text, width: width)
        #expect(!fit.isTruncated && fit.fontSize == 16 && fit.kerning < 0)
    }

    @Test func kerningWidensAndWeightThickensTheMeasuredText() {
        let plain = NativeMacRenderer.size(of: RenderText("hola mundo", fontSize: 14), width: nil)
        var kerned = RenderText("hola mundo", fontSize: 14); kerned.kerning = 2
        #expect(NativeMacRenderer.size(of: kerned, width: nil).width >= plain.width + 18)
        var heavy = RenderText("hola mundo", fontSize: 14); heavy.weight = 900
        #expect(NativeMacRenderer.size(of: heavy, width: nil).width > plain.width)
    }

    @Test func aLineLimitAndLineSpacingSetTheMeasuredHeight() {
        let long = "una frase bastante larga que ocupa varias lineas"
        let free = NativeMacRenderer.size(of: RenderText(long, fontSize: 14), width: 80)
        var capped = RenderText(long, fontSize: 14); capped.lineLimit = 1
        var spaced = RenderText(long, fontSize: 14); spaced.lineSpacing = 10
        let oneLine = NativeMacRenderer.size(of: capped, width: 80)
        #expect(free.height > oneLine.height * 2)
        #expect(oneLine.width <= 80)
        #expect(NativeMacRenderer.size(of: spaced, width: 80).height > free.height + 10)
    }

    /// The sizes SwiftUI gives the same text cut at one, two and three lines, and whole.
    @Test(arguments: [(16.0, 120.0, [19.0, 38, 57, 152]), (16, 200, [19, 38, 57, 95]), (13, 200, [16, 32, 48, 64]), (13, 333, [16, 32, 48, 48])])
    func aCutTextIsAsHighAsItsLines(size: Double, width: Double, heights: [Double]) {
        let string = "Una frase bastante larga para que ocupe varias líneas y se corte donde diga el límite, sin más que decir en ella"
        for (limit, height) in zip([1, 2, 3, nil] as [Int?], heights) {
            var text = RenderText(string, fontSize: size); text.lineLimit = limit
            #expect(Double(NativeMacRenderer.size(of: text, width: width).height) == height, "límite \(limit ?? 0)")
        }
    }

    @Test func anUnderlineDrawsBelowTheLettersAndALimitDropsTheLinesAfterIt() throws {
        let plain = try inkedRows(image(RenderText("aaaa", fontSize: 20)))
        var underlined = RenderText("aaaa", fontSize: 20); underlined.isUnderlined = true
        let lined = try inkedRows(image(underlined))
        #expect(try #require(lined.last) > (try #require(plain.last)))
        var capped = RenderText("uno dos tres cuatro cinco seis", fontSize: 20); capped.lineLimit = 1
        let rows = try inkedRows(image(capped, width: 60, height: 120))
        #expect(try #require(rows.last) < 30)
    }
}
#endif
