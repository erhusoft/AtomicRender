import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

/// The color of the pixel at `x`, `y`, from 0 to 255, with its alpha.
private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> (r: Int, g: Int, b: Int, a: Int) {
    let data = try #require(image.dataProvider?.data)
    let bytes = try #require(CFDataGetBytePtr(data))
    let at = y * image.bytesPerRow + x * 4
    return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]), Int(bytes[at + 3]))
}

/// The columns of `image` with a pixel more red than anything else.
private func redColumns(_ image: CGImage) throws -> [Int] {
    try (0..<image.width).filter { x in
        try (0..<image.height).contains { y in
            let p = try pixel(image, x, y)
            return p.a > 100 && p.r > 150 && p.g < 80 && p.b < 80
        }
    }
}

@MainActor @Suite struct NativeMacTextRunTests {
    private let renderer = NativeMacRenderer()

    private func image(_ text: RenderText, width: Double = 200, height: Double = 40) throws -> CGImage {
        try renderer.image(.init(commands: [.text(text, in: RenderRect(x: 0, y: 0, width: width, height: height))]),
                           width: width, height: height)
    }

    @Test func aRunSetsItsOwnFontAndIsMeasured() {
        let plain = NativeMacRenderer.size(of: RenderText("hola mundo", fontSize: 14), width: nil)
        var heavy = RenderText("hola mundo", fontSize: 14)
        var run = RenderTextRun(location: 0, length: 4)
        run.weight = 900
        heavy.runs = [run]
        var big = RenderText("hola mundo", fontSize: 14)
        var large = RenderTextRun(location: 5, length: 5)
        large.fontSize = 28
        big.runs = [large]
        let heavySize = NativeMacRenderer.size(of: heavy, width: nil)
        let bigSize = NativeMacRenderer.size(of: big, width: nil)
        #expect(heavySize.width > plain.width)
        #expect(bigSize.width > heavySize.width && bigSize.height > plain.height)
    }

    @Test func aRunPaintsItsLettersAndBackgroundInItsOwnColors() throws {
        var text = RenderText("aaaa bbbb", fontSize: 20)
        var run = RenderTextRun(location: 5, length: 4)
        run.color = RenderColor(red: 1, green: 0, blue: 0, alpha: 1)
        text.runs = [run]
        let red = try redColumns(image(text))
        let split = NativeMacRenderer.size(of: RenderText("aaaa ", fontSize: 20), width: nil).width
        #expect(!red.isEmpty)
        #expect(red.allSatisfy { Double($0) >= split - 1 })

        var marked = RenderText("aaaa bbbb", fontSize: 20)
        var highlight = RenderTextRun(location: 0, length: 4)
        highlight.background = RenderColor(red: 1, green: 0, blue: 0, alpha: 1)
        marked.runs = [highlight]
        let image = try image(marked)
        // Between the letters, near the top of the line, the background shows.
        let filled = try redColumns(image)
        #expect(filled.first ?? 99 <= 1)
        #expect(filled.allSatisfy { Double($0) < split })
    }

    @Test func aRunCanBeUnderlinedOnItsOwn() throws {
        var text = RenderText("aaaa bbbb", fontSize: 20)
        var run = RenderTextRun(location: 5, length: 4)
        run.isUnderlined = true
        run.color = RenderColor(red: 1, green: 0, blue: 0, alpha: 1)
        text.runs = [run]
        let image = try image(text)
        let split = Int(NativeMacRenderer.size(of: RenderText("aaaa ", fontSize: 20), width: nil).width)
        // Under the second word a red line runs from its start to its end, with no gaps.
        let underlineRow = try (0..<image.height).reversed().first { y in
            try (split + 1..<split + 30).allSatisfy { x in try pixel(image, x, y).r > 150 }
        }
        #expect(underlineRow != nil)
    }
}
#endif
