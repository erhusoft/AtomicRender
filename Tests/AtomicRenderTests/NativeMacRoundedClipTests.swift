import Foundation
import Testing
import AtomicRender
#if os(macOS)
import CoreGraphics

/// A rounded clip is only applied to what reaches its edge. The same path with an element more is not taken for a
/// rounded rectangle and is applied to everything, so that both have to look the same.
@MainActor @Suite("Rounded clips") struct NativeMacRoundedClipTests {
    private let card = RenderRect(x: 10, y: 10, width: 120, height: 60)
    private let red = RenderColor(red: 1, green: 0, blue: 0)
    private let blue = RenderColor(red: 0, green: 0, blue: 1, alpha: 0.6)

    private func largestDifference(in rect: RenderRect? = nil, radius: Double = 14, scale: Double = 2,
                                   _ inside: [RenderCommand]) throws -> Int {
        let clip = RenderPath.roundedRect(rect ?? card, radius: radius)
        guard case let .move(start) = clip.elements[0] else { return 255 }
        let applied = RenderPath(elements: [clip.elements[0], .line(start)] + clip.elements.dropFirst())
        let images = try [clip, applied].map { path in
            try NativeMacRenderer().image(
                RenderDisplayList(commands: [.fill(.rect(.init(x: 0, y: 0, width: 140, height: 80)), paint: .color(.white)),
                                             .save, .clip(path)] + inside + [.restore] + marks),
                width: 140, height: 80, scale: scale)
        }
        let bytes = try images.map { try #require($0.dataProvider?.data) as Data }
        #expect(bytes[0].contains { $0 != 255 })
        return zip(bytes[0], bytes[1]).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }

    /// Drawn after the clip, where it would cut them.
    private var marks: [RenderCommand] {
        [.fill(.rect(.init(x: 0, y: 0, width: 16, height: 16)), paint: .color(blue)),
         .text(.init("out", fontSize: 11), in: .init(x: 112, y: 62, width: 28, height: 16))]
    }

    private func text(_ x: Double, _ y: Double, _ string: String = "Wjgf") -> RenderCommand {
        .text(.init(string, fontSize: 13, isItalic: true), in: .init(x: x, y: y, width: 60, height: 18))
    }

    @Test func textLooksTheSameInsideAndAcrossTheEdge() throws {
        #expect(try largestDifference([text(40, 30)]) <= 1)
        for (x, y) in [(8.0, 8.0), (12, 11), (14, 12), (100, 10), (96, 54), (10, 56), (40, 5), (40, 60), (-5, 30)] {
            #expect(try largestDifference([text(x, y)]) <= 1, "text at \(x), \(y)")
        }
    }

    @Test func otherDrawingLooksTheSame() throws {
        #expect(try largestDifference([.fill(.rect(card), paint: .color(red)), text(20, 20)]) <= 1)
        #expect(try largestDifference([.stroke(.roundedRect(card, radius: 14), paint: .color(red), style: .init(width: 3))]) <= 1)
        #expect(try largestDifference([.fill(.ellipse(in: .init(x: 5, y: 5, width: 40, height: 40)), paint: .color(blue))]) <= 1)
        #expect(try largestDifference([.fill(.rect(card), paint: .linearGradient(
            stops: [.init(color: red, location: 0), .init(color: blue, location: 1)],
            start: .init(x: 10, y: 10), end: .init(x: 130, y: 70)))]) <= 1)
        let symbol = RenderImage(source: .systemSymbol("star.fill", pointSize: 16, tint: red))
        #expect(try largestDifference([.image(symbol, in: .init(x: 6, y: 6, width: 20, height: 20))]) <= 1)
    }

    @Test func groupsAndTransformsAreClippedAsAWhole() throws {
        let fill = RenderCommand.fill(.rect(card), paint: .color(red))
        #expect(try largestDifference([.beginLayer(opacity: 0.5), fill, text(12, 12), .endLayer, text(12, 40)]) <= 1)
        #expect(try largestDifference([.beginLayer(shadow: .init(offset: .init(x: 3, y: 3), blur: 6, color: .black)),
                                       .fill(.rect(.init(x: 14, y: 14, width: 30, height: 20)), paint: .color(red)),
                                       .endLayer, fill]) <= 1)
        #expect(try largestDifference([.beginBlur(radius: 3, bounds: card), fill, .endBlur, text(12, 12)]) <= 1)
        #expect(try largestDifference([.save, .transform(.init(a: 0, b: 1, c: -1, d: 0, tx: 90, ty: -30)), fill, .restore,
                                       fill]) <= 1)
        #expect(try largestDifference([.save, .transform(.init(tx: -6, ty: -6)), fill, text(12, 12), .restore]) <= 1)
    }

    @Test func nestedClipsAndUnevenPlacesLookTheSame() throws {
        let inner = RenderCommand.clip(.roundedRect(.init(x: 14, y: 14, width: 50, height: 24), radius: 12))
        let fill = RenderCommand.fill(.rect(card), paint: .color(red))
        #expect(try largestDifference([.save, inner, fill, text(16, 16), .restore, text(60, 40), text(12, 12)]) <= 1)
        let uneven = RenderRect(x: 10.3, y: 9.6, width: 111.7, height: 50.2)
        #expect(try largestDifference(in: uneven, radius: 25.1, [fill, text(14, 12), text(50, 30)]) <= 1)
        #expect(try largestDifference(in: uneven, radius: 9, scale: 1.5, [fill, text(14, 12), text(50, 30)]) <= 1)
    }
}
#endif
