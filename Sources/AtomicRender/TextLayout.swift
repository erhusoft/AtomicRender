#if os(macOS)
import AppKit
import CoreText

/// Lays text out with Core Text the same way for measuring and for drawing: the font, the attributes, the lines kept
/// under a line limit and the ellipsis of the last one.
struct RenderTextLayout {
    let text: RenderText
    let font: NSFont
    let setter: CTFramesetter
    private let metrics: RenderLineMetrics
    /// The metrics of the parts with a font or an offset of their own.
    private var partMetrics: [(range: Range<Int>, metrics: RenderLineMetrics)] = []
    private let attributes: [NSAttributedString.Key: Any]

    /// The parts with a background, an underline or a strikethrough, with the colors to draw them in.
    private(set) var decorations: [(run: RenderTextRun, color: CGColor?)] = []

    /// The images among the letters, where their characters are.
    private var images: [(location: Int, image: InlineImage)] = []

    /// An image in a line, with its size and how much of it hangs under the baseline.
    private final class InlineImage {
        let image: NSImage
        let size: CGSize
        let drop: CGFloat
        /// How much of a symbol's color shows. A symbol set to a color with opacity would apply it twice.
        var opacity: CGFloat = 1

        init?(_ given: RenderTextRun.Image, weight: Double, color: NSColor) {
            var drop: CGFloat = 0
            var opacity: CGFloat = 1
            let found: NSImage?
            switch given.source {
            case let .systemSymbol(name, pointSize, _, mode):
                opacity = mode == .multicolor ? 1 : color.alphaComponent
                let color = color.withAlphaComponent(1)
                var configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: RenderTextLayout.nsWeight(weight))
                configuration = configuration.applying(mode == .hierarchical ? .init(hierarchicalColor: color)
                    : mode == .multicolor ? .preferringMulticolor() : .init(paletteColors: [color]))
                found = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
                drop = found?.alignmentRect.origin.y ?? 0
            case let .named(name, bundlePath):
                found = bundlePath.flatMap(Bundle.init(path:))?.image(forResource: name) ?? NSImage(named: name)
            case .encoded(let data): found = NSImage(data: data)
            case .file(let url): found = NSImage(contentsOf: url)
            case .bitmap(let bitmap):
                found = CFGetTypeID(bitmap.native) == CGImage.typeID
                    ? NSImage(cgImage: unsafeDowncast(bitmap.native, to: CGImage.self), size: .zero) : nil
            }
            guard let found else { return nil }
            image = found
            size = CGSize(width: given.width ?? found.size.width, height: given.height ?? found.size.height)
            self.drop = drop
            self.opacity = opacity
        }

        /// What keeps its room in the line.
        var delegate: CTRunDelegate? {
            var callbacks = CTRunDelegateCallbacks(
                version: kCTRunDelegateCurrentVersion,
                dealloc: { Unmanaged<InlineImage>.fromOpaque($0).release() },
                getAscent: { let image = Unmanaged<InlineImage>.fromOpaque($0).takeUnretainedValue()
                    return image.size.height - image.drop },
                getDescent: { Unmanaged<InlineImage>.fromOpaque($0).takeUnretainedValue().drop },
                getWidth: { Unmanaged<InlineImage>.fromOpaque($0).takeUnretainedValue().size.width })
            return CTRunDelegateCreate(&callbacks, Unmanaged.passRetained(self).toOpaque())
        }
    }

    init(_ text: RenderText, color: CGColor? = nil, resolve: (RenderColor) -> RenderColor = { $0 }) {
        self.text = text
        font = Self.font(for: text)
        if let size = text.lineFontSize {
            var whole = text
            whole.fontSize = size
            metrics = RenderLineMetrics(whole, font: Self.font(for: whole))
        } else {
            metrics = RenderLineMetrics(text, font: font)
        }
        var alignment: CTTextAlignment = text.alignment == .center ? .center : text.alignment == .trailing ? .right : .left
        let paragraph = withUnsafePointer(to: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                                  value: pointer)
            return CTParagraphStyleCreate(&setting, 1)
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
            if let size = run.fontSize {
                part.fontSize = size
                part.style = run.style
            }
            if let design = run.design { part.design = design }
            if let digits = run.monospacedDigit { part.monospacedDigit = digits }
            if let weight = run.weight { part.weight = weight }
            if let italic = run.isItalic { part.isItalic = italic }
            if let width = run.width { part.width = width }
            let partFont = Self.font(for: part)
            var changes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): partFont as CTFont,
            ]
            partMetrics.append((start..<start + range.length,
                                RenderLineMetrics(part, font: partFont, offset: run.baselineOffset ?? 0)))
            let runColor = run.color.map { resolve($0).cgColor }
            if color != nil, let runColor {
                changes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = runColor
            }
            if let kerning = run.kerning { changes[NSAttributedString.Key(kCTKernAttributeName as String)] = kerning }
            if let offset = run.baselineOffset, offset != 0 {
                changes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] = offset
            }
            if let given = run.image,
               let image = InlineImage(given, weight: part.weight ?? (part.isBold ? 700 : 400),
                                       color: (runColor ?? color).flatMap(NSColor.init(cgColor:)) ?? .black) {
                changes[NSAttributedString.Key(kCTRunDelegateAttributeName as String)] = image.delegate
                images.append((start, image))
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
        let width: UInt64
        let isItalic: Bool
        let monospacedDigit: Bool
        let lowercaseSmallCaps: Bool
        let uppercaseSmallCaps: Bool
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
            width: text.width.bitPattern,
            isItalic: text.isItalic,
            monospacedDigit: text.monospacedDigit,
            lowercaseSmallCaps: text.lowercaseSmallCaps,
            uppercaseSmallCaps: text.uppercaseSmallCaps
        )
        return FontCache.shared.font(for: key) {
            var font: NSFont
            if let name = text.fontName, !isStandIn(name, for: text.design), let named = NSFont(name: name, size: text.fontSize) {
                font = weight >= 600 ? NSFontManager.shared.convert(named, toHaveTrait: .boldFontMask) : named
            } else {
                font = text.width == 0 ? NSFont.systemFont(ofSize: text.fontSize, weight: nsWeight(weight))
                    : NSFont.systemFont(ofSize: text.fontSize, weight: nsWeight(weight), width: .init(text.width))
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
            var features: [(Int, Int)] = []
            if text.lowercaseSmallCaps { features.append((kLowerCaseType, kLowerCaseSmallCapsSelector)) }
            if text.uppercaseSmallCaps { features.append((kUpperCaseType, kUpperCaseSmallCapsSelector)) }
            if !features.isEmpty {
                let descriptor = font.fontDescriptor.addingAttributes([.featureSettings: features.map {
                    [NSFontDescriptor.FeatureKey.typeIdentifier: $0.0, NSFontDescriptor.FeatureKey.selectorIdentifier: $0.1]
                }])
                font = NSFont(descriptor: descriptor, size: text.fontSize) ?? font
            }
            if text.isItalic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            return font
        }
    }

    /// Whether `name` is what other systems use for a design of the system font, which the Mac has fonts for.
    private static func isStandIn(_ name: String, for design: RenderText.Design) -> Bool {
        switch design {
        case .monospaced: name == "Menlo"
        case .serif: name == "Times New Roman"
        case .default, .rounded: false
        }
    }

    static func nsWeight(_ weight: Double) -> NSFont.Weight {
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

    /// Lines, each with its origin, from the top of the text, y down to the baseline.
    typealias Lines = [(line: CTLine, origin: CGPoint)]

    /// Where `lines` are drawn, from the top left corner of the text, y down.
    func ink(of lines: Lines) -> CGRect {
        lines.reduce(CGRect.null) { all, line in
            // The letters may go past the box of their line, and the background and the underline take up the box.
            let glyphs = CTLineGetBoundsWithOptions(line.line, .useGlyphPathBounds)
            let box = CTLineGetBoundsWithOptions(line.line, []).union(glyphs.isNull ? .zero : glyphs)
            return all.union(CGRect(x: line.origin.x + box.minX, y: line.origin.y - box.maxY,
                                    width: box.width, height: box.height))
        }
    }

    /// The lines of the text broken at `width`, with the last one kept under the line limit truncated when more
    /// follow.
    func lines(width: Double) -> Lines {
        let height = 1_000_000.0
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let all = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: all.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        let kept = min(all.count, max(1, text.lineLimit ?? all.count))
        var result: [(CTLine, CGPoint)] = []
        var baseline = 0.0
        var previous: RenderLineMetrics?
        for index in 0..<kept {
            var line = all[index]
            let current = metrics(in: CTLineGetStringRange(line))
            if let previous {
                baseline += previous == current ? current.pitch : previous.pitch - previous.ascent + current.ascent
            } else {
                baseline = current.ascent
            }
            previous = current
            var origin = CGPoint(x: origins[index].x, y: baseline.rounded(.up))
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

    /// The metrics of the line with those characters: the tallest of its fonts.
    private func metrics(in range: CFRange) -> RenderLineMetrics {
        guard !partMetrics.isEmpty else { return metrics }
        let line = range.location..<range.location + range.length
        var covered = 0
        var found: RenderLineMetrics?
        for part in partMetrics where part.range.overlaps(line) {
            covered += part.range.clamped(to: line).count
            found = found?.union(part.metrics) ?? part.metrics
        }
        guard let found else { return metrics }
        return covered < line.count ? found.union(metrics) : found
    }

    /// How far below its top the first and the last baselines of the text are, broken at `width`.
    func baselines(width: Double?) -> (first: Double, last: Double) {
        let lines = lines(width: width.map { max(1, $0) } ?? Double(CGFloat.greatestFiniteMagnitude / 4))
        guard let first = lines.first, let last = lines.last else { return (metrics.ascent, metrics.ascent) }
        return (first.origin.y, last.origin.y)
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
        guard let last = lines.last else { return CGSize(width: 0, height: metrics.ascent + metrics.descent) }
        // Spaces at the end count, as a caret placed after them shows.
        let widest = lines.map { CTLineGetTypographicBounds($0.line, nil, nil, nil) }.max() ?? 0
        let height = last.origin.y + metrics(in: CTLineGetStringRange(last.line)).descent
        return CGSize(width: ceil(min(widest, width ?? widest)), height: ceil(height))
    }

    /// Draws `lines`, those of this text, with their underline and strikethrough, in a context whose origin is the
    /// top-left corner of the text and whose y axis goes up.
    func draw(_ lines: Lines, in context: CGContext, color: CGColor) {
        for (line, origin) in lines {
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
            for (location, image) in images
            where location >= lineRange.location && location < lineRange.location + lineRange.length {
                let x = origin.x + CTLineGetOffsetForStringIndex(line, location, nil)
                let place = CGRect(x: x, y: -origin.y - image.drop, width: image.size.width, height: image.size.height)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                image.image.draw(in: place, from: .zero, operation: .sourceOver, fraction: image.opacity)
                NSGraphicsContext.restoreGraphicsState()
            }
            for (run, partColor, x, width) in parts {
                if run.isUnderlined == true {
                    stroke(run.underlineStyle, partColor, CGRect(
                        x: x, y: -origin.y + font.underlinePosition - thickness / 2, width: width, height: thickness), in: context)
                }
                if run.isStrikethrough == true {
                    stroke(run.strikethroughStyle, partColor, CGRect(
                        x: x, y: -origin.y + font.xHeight / 2 - thickness / 2, width: width, height: thickness), in: context)
                }
            }
            guard text.isUnderlined || text.isStrikethrough else { continue }
            let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            if text.isUnderlined {
                let y = -origin.y + font.underlinePosition - thickness / 2
                stroke(text.underlineStyle, color, CGRect(x: origin.x, y: y, width: lineWidth, height: thickness), in: context)
            }
            if text.isStrikethrough {
                let y = -origin.y + font.xHeight / 2 - thickness / 2
                stroke(text.strikethroughStyle, color, CGRect(x: origin.x, y: y, width: lineWidth, height: thickness), in: context)
            }
        }
    }

    /// Draws the line that fills `rect`, under or through a text of `color`.
    private func stroke(_ style: RenderText.LineStyle?, _ color: CGColor, _ rect: CGRect, in context: CGContext) {
        context.setFillColor(style?.color?.cgColor ?? color)
        let unit = rect.height
        let pattern: [CGFloat] = switch style?.pattern ?? .solid {
        case .solid: []
        case .dot: [3, 3]
        case .dash: [10, 5]
        case .dashDot: [10, 3, 3, 3]
        case .dashDotDot: [10, 3, 3, 3, 3, 3]
        }
        guard !pattern.isEmpty else { return context.fill(rect) }
        var x = rect.minX, index = 0
        while x < rect.maxX {
            let length = pattern[index % pattern.count] * unit
            if index.isMultiple(of: 2) {
                context.fill(CGRect(x: x, y: rect.minY, width: min(length, rect.maxX - x), height: unit))
            }
            x += length
            index += 1
        }
    }
}

/// The height of the lines of a font, in whole points as the system sets them, with the spacing between them.
struct RenderLineMetrics: Equatable {
    /// From the top of a line to its baseline.
    var ascent: Double
    /// From the baseline of the last line to the bottom of the text.
    var descent: Double
    /// From a baseline to the next one.
    var pitch: Double

    init(_ text: RenderText, font: NSFont, offset: Double = 0) {
        let up = font.ascender, down = -font.descender
        let isSystem = text.fontName.map { font.familyName != $0 && font.fontName != $0 } ?? true
        ascent = up.rounded()
        descent = isSystem && text.fontSize <= 21 ? down.rounded(.up) : down.rounded()
        pitch = ascent + descent + max(0, text.lineSpacing)
        if isSystem, let style = text.style, Self.set(style)?.size == text.fontSize {
            // A text style has a space between its lines, unless the text sets a larger one.
            var leading = Self.leading(of: text, font: font)
            let isSerif = text.design == .serif
            var isOwn = true
            if text.lineSpacing > leading {
                leading = text.lineSpacing
                isOwn = text.lineSpacing <= 0
            } else if text.lineSpacing < 0 {
                leading = max(0, leading + text.lineSpacing)
                isOwn = leading > 0
            }
            pitch = up + down + leading
            let isTaller = switch style {
            case .largeTitle: true
            case .title2: !isSerif
            case .title, .callout, .subheadline: isSerif
            default: false
            }
            if isOwn, isTaller { descent += 1 }
        }
        if offset > 0 { ascent += offset; pitch += offset } else { descent -= offset; pitch -= offset }
    }

    /// The size of the letters of a style and the height of its lines.
    /// The space between two lines of a text of its style, without a spacing of their own.
    static func leading(of text: RenderText, font: NSFont) -> Double {
        guard let style = text.style, let set = set(style), set.size == text.fontSize else { return 0 }
        let leading = set.height - font.ascender + font.descender
        return switch text.leading {
        case .standard: leading
        case .tight: leading - 2
        case .loose: style == .subheadline || style == .footnote ? leading : leading + 2
        }
    }

    private static func set(_ style: RenderText.Style) -> (size: Double, height: Double)? {
        switch style {
        case .largeTitle: (26, 32)
        case .title: (22, 26)
        case .title2: (17, 22)
        case .title3: (15, 20)
        case .headline, .body: (13, 16)
        case .callout: (12, 15)
        case .subheadline: (11, 14)
        case .footnote, .caption, .caption2: (10, 13)
        }
    }

    func union(_ other: RenderLineMetrics) -> RenderLineMetrics {
        var all = self
        all.ascent = max(ascent, other.ascent)
        all.descent = max(descent, other.descent)
        all.pitch = all.ascent + max(pitch - ascent, other.pitch - other.ascent)
        return all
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
            trial.style = nil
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

    /// The space `text` wants to what is above and below it, by the metrics of its font: to other views, and to a
    /// text above it.
    nonisolated public static func spacing(of text: RenderText) -> (above: Double, below: Double, leading: Double) {
        let font = RenderTextLayout.font(for: text)
        let above = -font.descender + (text.fontSize / 8).rounded(.up)
        return (above, above + font.ascender - font.capHeight,
                RenderLineMetrics.leading(of: text, font: font).rounded(.up))
    }

    /// The height of the capital letters of the font of `text`.
    nonisolated public static func capHeight(of text: RenderText) -> Double {
        RenderTextLayout.font(for: text).capHeight
    }

    /// How far below its top the first and the last baselines of `text` are, broken at `width`.
    nonisolated public static func baselines(of text: RenderText, width: Double?) -> (first: Double, last: Double) {
        RenderTextLayout.fitted(text, width: width).0.baselines(width: width)
    }

    /// How `text` is set to fit `width`, with its minimum scale factor and tightening.
    nonisolated public static func fit(of text: RenderText, width: Double) -> RenderTextFit {
        RenderTextLayout.fitted(text, width: width).1
    }
}
#endif
