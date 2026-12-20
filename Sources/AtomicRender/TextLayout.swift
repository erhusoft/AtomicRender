#if os(macOS)
import AppKit
import CoreText

/// Lays text out with Core Text the same way for measuring and for drawing: the font, the attributes, the lines kept
/// under a line limit and the ellipsis of the last one.
struct RenderTextLayout {
    let text: RenderText
    let font: NSFont
    let setter: CTFramesetter
    private let attributes: [NSAttributedString.Key: Any]

    /// The parts with a background, an underline or a strikethrough, with the colors to draw them in.
    private(set) var decorations: [(run: RenderTextRun, color: CGColor?)] = []

    init(_ text: RenderText, color: CGColor? = nil, resolve: (RenderColor) -> RenderColor = { $0 }) {
        self.text = text
        font = Self.font(for: text)
        var alignment: CTTextAlignment = text.alignment == .center ? .center : text.alignment == .trailing ? .right : .left
        var spacing = CGFloat(max(0, text.lineSpacing))
        let paragraph = withUnsafePointer(to: &alignment) { alignmentPointer in
            withUnsafePointer(to: &spacing) { spacingPointer in
                var settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                            value: alignmentPointer),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size,
                                            value: spacingPointer),
                ]
                return CTParagraphStyleCreate(&settings, settings.count)
            }
        }
        var attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as CTFont,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ]
        if let color { attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = color }
        if text.kerning != 0 { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = text.kerning }
        self.attributes = attributes
        let attributed = NSMutableAttributedString(string: text.string, attributes: attributes)
        let length = (text.string as NSString).length
        for run in text.runs {
            let start = min(max(0, run.location), length)
            let range = NSRange(location: start, length: min(max(0, run.length), length - start))
            guard range.length > 0 else { continue }
            var part = text
            part.runs = []
            if let name = run.fontName { part.fontName = name }
            if let size = run.fontSize { part.fontSize = size }
            if let weight = run.weight { part.weight = weight }
            if let italic = run.isItalic { part.isItalic = italic }
            var changes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): Self.font(for: part) as CTFont,
            ]
            let runColor = run.color.map { resolve($0).cgColor }
            if color != nil, let runColor {
                changes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = runColor
            }
            if let kerning = run.kerning { changes[NSAttributedString.Key(kCTKernAttributeName as String)] = kerning }
            if let offset = run.baselineOffset, offset != 0 {
                changes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] = offset
            }
            attributed.addAttributes(changes, range: range)
            if run.background != nil || run.isUnderlined != nil || run.isStrikethrough != nil {
                decorations.append((run, runColor ?? color))
            }
        }
        setter = CTFramesetterCreateWithAttributedString(attributed)
    }

    /// Thread-safe font cache avoiding repeated NSFontDescriptor/NSFontManager lookups per frame.
    private struct FontKey: Hashable {
        let name: String?
        let size: UInt64
        let weight: UInt64
        let design: RenderText.Design
        let isItalic: Bool
        let monospacedDigit: Bool
    }

    private final class FontCache: @unchecked Sendable {
        static let shared = FontCache()
        private let lock = NSLock()
        private var storage: [FontKey: NSFont] = [:]

        func font(for key: FontKey, build: () -> NSFont) -> NSFont {
            lock.lock()
            if let cached = storage[key] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            let created = build()
            lock.lock()
            if storage.count >= 256 { storage.removeAll(keepingCapacity: true) }
            storage[key] = created
            lock.unlock()
            return created
        }
    }

    /// The font of `text`: the named one, or the system font of its weight and design.
    static func font(for text: RenderText) -> NSFont {
        let weight = text.weight ?? (text.isBold ? 700 : 400)
        let key = FontKey(
            name: text.fontName,
            size: text.fontSize.bitPattern,
            weight: weight.bitPattern,
            design: text.design,
            isItalic: text.isItalic,
            monospacedDigit: text.monospacedDigit
        )
        return FontCache.shared.font(for: key) {
            var font: NSFont
            if let name = text.fontName, let named = NSFont(name: name, size: text.fontSize) {
                font = weight >= 600 ? NSFontManager.shared.convert(named, toHaveTrait: .boldFontMask) : named
            } else {
                font = NSFont.systemFont(ofSize: text.fontSize, weight: nsWeight(weight))
                let design: NSFontDescriptor.SystemDesign? = switch text.design {
                case .default: nil
                case .serif: .serif
                case .rounded: .rounded
                case .monospaced: .monospaced
                }
                if let design, let descriptor = font.fontDescriptor.withDesign(design) {
                    font = NSFont(descriptor: descriptor, size: text.fontSize) ?? font
                }
            }
            if text.monospacedDigit {
                let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: [[
                    NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                ]]])
                font = NSFont(descriptor: descriptor, size: text.fontSize) ?? font
            }
            if text.isItalic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            return font
        }
    }

    private static func nsWeight(_ weight: Double) -> NSFont.Weight {
        let steps: [(Double, NSFont.Weight)] = [(100, .ultraLight), (200, .thin), (300, .light), (400, .regular),
                                                (500, .medium), (600, .semibold), (700, .bold), (800, .heavy),
                                                (900, .black)]
        return steps.min { abs($0.0 - weight) < abs($1.0 - weight) }!.1
    }

    /// The width the whole text takes on one line.
    var naturalWidth: Double {
        Double(CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: 0), nil,
            CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude), nil).width)
    }

    /// The lines of the text broken at `width`, with the last one kept under the line limit truncated when more
    /// follow. Each comes with its origin, from the top of the text, y down to the baseline.
    func lines(width: Double) -> [(line: CTLine, origin: CGPoint)] {
        let height = 1_000_000.0
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let all = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: all.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        let kept = min(all.count, max(1, text.lineLimit ?? all.count))
        var result: [(CTLine, CGPoint)] = []
        for index in 0..<kept {
            var line = all[index]
            var origin = CGPoint(x: origins[index].x, y: height - origins[index].y)
            if index == kept - 1, kept < all.count || (text.lineLimit == 1 && naturalWidth > width + 1) {
                line = truncated(from: CTLineGetStringRange(line).location, width: width)
                let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
                origin.x = switch text.alignment {
                case .leading: 0
                case .center: (width - lineWidth) / 2
                case .trailing: width - lineWidth
                }
            }
            result.append((line, origin))
        }
        return result
    }

    /// The rest of the text from `location`, on one line ending with an ellipsis where it passes `width`.
    private func truncated(from location: Int, width: Double) -> CTLine {
        let string = text.string as NSString
        let rest = string.substring(from: string.length > location ? location : string.length)
            .replacingOccurrences(of: "\n", with: " ")
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: rest, attributes: attributes))
        let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
        let type: CTLineTruncationType = switch text.truncation {
        case .head: .start
        case .middle: .middle
        case .tail: .end
        }
        return CTLineCreateTruncatedLine(line, width, type, token) ?? line
    }

    /// The size of the text broken at `width`, or on one line when `width` is nil.
    func size(width: Double?) -> CGSize {
        let breakWidth = width.map { max(1, $0) } ?? Double(CGFloat.greatestFiniteMagnitude / 4)
        let lines = lines(width: breakWidth)
        guard let last = lines.last else { return CGSize(width: 0, height: ceil(font.ascender - font.descender)) }
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(last.line, nil, &descent, nil)
        // Spaces at the end count, as a caret placed after them shows.
        let widest = lines.map { CTLineGetTypographicBounds($0.line, nil, nil, nil) }.max() ?? 0
        let height = last.origin.y + max(descent, -font.descender) + font.leading
        return CGSize(width: ceil(min(widest, width ?? widest)), height: ceil(height))
    }

    /// Draws the lines, with their underline and strikethrough, in a context whose origin is the top-left corner of
    /// the text and whose y axis goes up.
    func draw(width: Double, in context: CGContext, color: CGColor) {
        for (line, origin) in lines(width: width) {
            let thickness = max(1, font.underlineThickness)
            // The parts of this line that have a decoration of their own, from where to where along it.
            let lineRange = CTLineGetStringRange(line)
            let parts = decorations.compactMap { decoration -> (RenderTextRun, CGColor, CGFloat, CGFloat)? in
                let start = max(decoration.run.location, lineRange.location)
                let end = min(decoration.run.location + decoration.run.length, lineRange.location + lineRange.length)
                guard end > start else { return nil }
                let from = CTLineGetOffsetForStringIndex(line, start, nil)
                let to = CTLineGetOffsetForStringIndex(line, end, nil)
                return (decoration.run, decoration.color ?? color, origin.x + from, to - from)
            }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            for (run, _, x, width) in parts {
                guard let background = run.background else { continue }
                context.setFillColor(background.cgColor)
                context.fill(CGRect(x: x, y: -origin.y - descent, width: width, height: ascent + descent))
            }
            context.textPosition = CGPoint(x: origin.x, y: -origin.y)
            CTLineDraw(line, context)
            for (run, partColor, x, width) in parts {
                context.setFillColor(partColor)
                if run.isUnderlined == true {
                    context.fill(CGRect(x: x, y: -origin.y + font.underlinePosition - thickness / 2, width: width,
                                        height: thickness))
                }
                if run.isStrikethrough == true {
                    context.fill(CGRect(x: x, y: -origin.y + font.xHeight / 2 - thickness / 2, width: width,
                                        height: thickness))
                }
            }
            guard text.isUnderlined || text.isStrikethrough else { continue }
            let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            context.setFillColor(color)
            if text.isUnderlined {
                let y = -origin.y + font.underlinePosition - thickness / 2
                context.fill(CGRect(x: origin.x, y: y, width: lineWidth, height: thickness))
            }
            if text.isStrikethrough {
                let y = -origin.y + font.xHeight / 2 - thickness / 2
                context.fill(CGRect(x: origin.x, y: y, width: lineWidth, height: thickness))
            }
        }
    }
}

/// How a text is set to fit a width: the size of its letters, the space taken away between them, and whether it still
/// had to be truncated.
public struct RenderTextFit: Equatable, Sendable {
    public var fontSize: Double
    public var kerning: Double
    public var isTruncated: Bool
}

extension RenderTextLayout {
    /// Whether the text broken at `width` passes it: more lines than its limit, or a line wider than the width.
    func overflows(width: Double) -> Bool {
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 1_000_000), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let all = CTFrameGetLines(frame) as! [CTLine]
        if let limit = text.lineLimit, all.count > max(1, limit) { return true }
        return all.contains { CTLineGetTypographicBounds($0, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth($0) > width + 0.5 }
    }

    /// The layout of `text` set to fit `width`: closer characters first, when tightening is allowed, then smaller ones,
    /// down to the minimum scale factor. With no width the text is set as it is.
    static func fitted(_ text: RenderText, width: Double?, color: CGColor? = nil) -> (RenderTextLayout, RenderTextFit) {
        let plain = RenderTextLayout(text, color: color)
        guard let width, text.minimumScaleFactor < 1 || text.allowsTightening, plain.overflows(width: width) else {
            let truncated = width.map { plain.overflows(width: $0) } ?? false
            return (plain, RenderTextFit(fontSize: text.fontSize, kerning: text.kerning, isTruncated: truncated))
        }
        var trial = text
        if text.allowsTightening {
            // Up to about a twentieth of the letter size, in small steps.
            let most = text.fontSize * 0.05
            var taken = 0.0
            while taken < most {
                taken = min(most, taken + text.fontSize * 0.005)
                trial.kerning = text.kerning - taken
                let layout = RenderTextLayout(trial, color: color)
                if !layout.overflows(width: width) {
                    return (layout, RenderTextFit(fontSize: trial.fontSize, kerning: trial.kerning, isTruncated: false))
                }
            }
        }
        let smallest = text.fontSize * max(0.01, min(1, text.minimumScaleFactor))
        var size = text.fontSize
        var layout = RenderTextLayout(trial, color: color)
        while size > smallest {
            size = max(smallest, size - 0.5)
            trial.fontSize = size
            layout = RenderTextLayout(trial, color: color)
            if !layout.overflows(width: width) {
                return (layout, RenderTextFit(fontSize: size, kerning: trial.kerning, isTruncated: false))
            }
        }
        return (layout, RenderTextFit(fontSize: trial.fontSize, kerning: trial.kerning, isTruncated: true))
    }
}

private struct TextSizeKey: Hashable {
    let text: RenderText
    let widthBits: UInt64?
}

private final class TextSizeCache: @unchecked Sendable {
    static let shared = TextSizeCache()
    private let lock = NSLock()
    private var storage: [TextSizeKey: CGSize] = [:]

    func size(for key: TextSizeKey, compute: () -> CGSize) -> CGSize {
        lock.lock()
        if let cached = storage[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let measured = compute()
        lock.lock()
        if storage.count >= 2048 { storage.removeAll(keepingCapacity: true) }
        storage[key] = measured
        lock.unlock()
        return measured
    }
}

extension NativeMacRenderer {
    /// The size `text` takes when broken at `width`, or on one line when `width` is nil, as it is drawn.
    nonisolated public static func size(of text: RenderText, width: Double?) -> CGSize {
        let key = TextSizeKey(text: text, widthBits: width?.bitPattern)
        return TextSizeCache.shared.size(for: key) {
            RenderTextLayout.fitted(text, width: width).0.size(width: width)
        }
    }

    /// How `text` is set to fit `width`, with its minimum scale factor and tightening.
    nonisolated public static func fit(of text: RenderText, width: Double) -> RenderTextFit {
        RenderTextLayout.fitted(text, width: width).1
    }
}
#endif
