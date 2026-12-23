import Foundation

/// The lines of a text as they are set, to be drawn apart: line by line, part by part or letter by letter.
public final class RenderTextLines: @unchecked Sendable {
    public struct Glyph: Equatable, Sendable {
        /// Where it starts, from the left of the text.
        public var x: Double
        public var width: Double
        /// The character it shows, in UTF-16 code units of the text's string.
        public var index: Int
        public init(x: Double, width: Double, index: Int) { self.x = x; self.width = width; self.index = index }
    }

    /// Letters of a line that look the same, from left to right.
    public struct Run: Sendable {
        public var x = 0.0
        public var width = 0.0
        /// How far the letters of the font go above and below the line.
        public var ascent = 0.0
        public var descent = 0.0
        public var leading = 0.0
        public var isRightToLeft = false
        public var glyphs: [Glyph] = []
        /// The part of the text it belongs to, when it has a look of its own.
        public var part: RenderTextRun?
        public init() {}
    }

    public struct Line: Sendable {
        public var x = 0.0
        /// How far its letters stand below the top of the text.
        public var baseline = 0.0
        public var width = 0.0
        public var ascent = 0.0
        public var descent = 0.0
        public var runs: [Run] = []
        public init() {}
    }

    public let text: RenderText
    public let lines: [Line]
    public let isTruncated: Bool
    /// What the platform draws the runs of each line with, or `nil` when nothing can.
    let native: (any Sendable)?

    init(text: RenderText, lines: [Line], isTruncated: Bool, native: (any Sendable)?) {
        self.text = text
        self.lines = lines
        self.isTruncated = isTruncated
        self.native = native
    }

    /// Lines with no more than where their letters go, as a measurer without fonts gives.
    public convenience init(text: RenderText, lines: [Line], isTruncated: Bool = false) {
        self.init(text: text, lines: lines, isTruncated: isTruncated, native: nil)
    }
}

/// Some of the letters of a text already set.
public struct RenderGlyphs: Equatable, Sendable {
    public var lines: RenderTextLines
    public var line: Int
    /// The run of the line, or `nil` for all of it.
    public var run: Int?
    /// The letters of the run, or `nil` for all of them.
    public var range: Range<Int>?
    public var opacity = 1.0
    /// The color of all the letters, in place of their own.
    public var color: RenderColor?
    /// Whether the letters may stand between two pixels, as they do unless what moves them needs it otherwise.
    public var quantizesPositions = true

    public init(lines: RenderTextLines, line: Int, run: Int? = nil, range: Range<Int>? = nil) {
        self.lines = lines; self.line = line; self.run = run; self.range = range
    }

    public static func == (a: RenderGlyphs, b: RenderGlyphs) -> Bool {
        a.lines === b.lines && a.line == b.line && a.run == b.run && a.range == b.range && a.opacity == b.opacity
            && a.color == b.color && a.quantizesPositions == b.quantizesPositions
    }
}

#if os(macOS)
import AppKit
import CoreText

/// The runs of the lines of a text in Core Text, and the images among their letters.
private struct NativeTextRuns: @unchecked Sendable {
    let layout: RenderTextLayout
    let lines: [CTLine]
    let runs: [[CTRun]]
    let images: [Int: RenderTextLayout.InlineImage]
}

extension RenderTextLines {
    /// `text` set in `size`, as the renderer draws it in a rectangle that large.
    public static func of(_ text: RenderText, width: Double, height: Double) -> RenderTextLines {
        let (layout, breakWidth) = RenderTextLayout.placed(text, width: width, height: height, usesContextColor: true)
        let set = layout.lines(width: breakWidth)
        var native: [[CTRun]] = []
        let total = (layout.text.string as NSString).length
        var isTruncated = false
        let lines = set.enumerated().map { index, shown -> Line in
            var line = Line()
            line.x = shown.origin.x
            line.baseline = shown.origin.y
            let range = CTLineGetStringRange(shown.line)
            let shift = shown.start - range.location
            line.width = CTLineGetTypographicBounds(shown.line, nil, nil, nil)
            let metrics = layout.metrics(in: CFRange(location: shown.start, length: range.length))
            line.ascent = metrics.ascent
            line.descent = metrics.descent
            let runs = CTLineGetGlyphRuns(shown.line) as! [CTRun]
            native.append(runs)
            line.runs = runs.map { Run($0, at: line.x, shift: shift) }
            if index == set.count - 1 {
                let end = shown.start + range.length
                isTruncated = shown.isTruncated || end < total && !layout.text.string.hasSuffix("\n")
            }
            return line
        }
        return RenderTextLines(text: layout.text, lines: lines, isTruncated: isTruncated, native: NativeTextRuns(
            layout: layout, lines: set.map(\.line), runs: native,
            images: Dictionary(layout.images.map { ($0.location, $0.image) }, uniquingKeysWith: { first, _ in first })))
    }
}

private extension RenderTextLines.Run {
    init(_ run: CTRun, at origin: Double, shift: Int) {
        self.init()
        let count = CTRunGetGlyphCount(run), all = CFRange(location: 0, length: 0)
        var positions = [CGPoint](repeating: .zero, count: count), advances = [CGSize](repeating: .zero, count: count)
        var indices = [CFIndex](repeating: 0, count: count)
        CTRunGetPositions(run, all, &positions)
        CTRunGetAdvances(run, all, &advances)
        CTRunGetStringIndices(run, all, &indices)
        glyphs = (0..<count).map {
            .init(x: origin + positions[$0].x, width: advances[$0].width, index: indices[$0] + shift)
        }
        x = glyphs.map(\.x).min() ?? origin
        var up: CGFloat = 0, down: CGFloat = 0, between: CGFloat = 0
        width = CTRunGetTypographicBounds(run, all, &up, &down, &between)
        // An image above the baseline is as far from it as one below.
        (ascent, descent, leading) = (up, abs(down), between)
        isRightToLeft = CTRunGetStatus(run).contains(.rightToLeft)
        let attributes = CTRunGetAttributes(run) as NSDictionary
        part = (attributes[RenderTextLayout.partKey] as? RenderTextLayout.Part)?.run
    }
}

extension NativeMacRenderer {
    /// Draws `glyphs` of a text whose top left corner is at `place`.
    func draw(_ glyphs: RenderGlyphs, at place: CGPoint, in context: CGContext) {
        let text = glyphs.lines.text
        guard let native = glyphs.lines.native as? NativeTextRuns, glyphs.lines.lines.indices.contains(glyphs.line) else { return }
        let line = glyphs.lines.lines[glyphs.line]
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: place.x, y: place.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        if !glyphs.quantizesPositions { context.setShouldSubpixelQuantizeFonts(false) }
        for index in glyphs.run.map({ $0..<$0 + 1 }) ?? line.runs.indices where line.runs.indices.contains(index) {
            let run = line.runs[index]
            let range = (glyphs.range ?? run.glyphs.indices).clamped(to: run.glyphs.indices)
            guard !range.isEmpty else { continue }
            let shown = run.glyphs[range]
            let x = shown.lazy.map(\.x).min() ?? 0
            let width = shown.lazy.map { $0.x + $0.width }.max()! - x
            let y = -line.baseline
            var color = glyphs.color ?? textColorResolver(run.part?.color ?? text.color)
            color.alpha *= glyphs.opacity
            if var background = run.part?.background {
                background.alpha *= glyphs.opacity
                context.setFillColor(background.cgColor)
                context.fill(CGRect(x: x, y: y - run.descent, width: width, height: run.ascent + run.descent))
            }
            if let place = run.part?.location, run.part?.image != nil, native.images[place] != nil,
               let drawn = RenderTextLayout.InlineImage(run.part!.image!, weight: run.part?.weight ?? text.weight ?? 400,
                                                        color: NSColor(cgColor: color.cgColor) ?? .black) {
                drawn.draw(x: x, baseline: y, opacity: glyphs.opacity, in: context)
            } else {
                context.setFillColor(color.cgColor)
                func letters() {
                    context.textPosition = CGPoint(x: line.x, y: y)
                    CTRunDraw(native.runs[glyphs.line][index], context, CFRange(location: range.lowerBound, length: range.count))
                }
                if run.part?.isUnderlined ?? text.isUnderlined {
                    // Only a line is drawn with what is under it: the strip where that goes comes from the line.
                    let strip = native.layout.underlineStrip(x: x, width: width, baseline: y, in: context)
                    context.saveGState()
                    context.clip(to: strip)
                    context.textPosition = CGPoint(x: line.x, y: y)
                    CTLineDraw(native.lines[glyphs.line], context)
                    context.restoreGState()
                    context.saveGState()
                    context.addRect(context.boundingBoxOfClipPath)
                    context.addRect(strip)
                    context.clip(using: .evenOdd)
                    letters()
                    context.restoreGState()
                } else { letters() }
            }
            if run.part?.isStrikethrough ?? text.isStrikethrough {
                native.layout.strike(run.part?.isStrikethrough == true ? run.part?.strikethroughStyle : text.strikethroughStyle,
                                     color.cgColor, font: native.layout.font(at: run.part?.location ?? 0), x: x, width: width, baseline: y, in: context)
            }
        }
    }
}
#endif
