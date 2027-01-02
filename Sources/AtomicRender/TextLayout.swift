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
    private let source: NSAttributedString

    /// The parts with a background, an underline or a strikethrough, with the colors to draw them in.
    private(set) var decorations: [(run: RenderTextRun, color: CGColor?)] = []

    /// The images among the letters, where their characters are.
    private(set) var images: [(location: Int, image: InlineImage)] = []
    /// The gradients of the letters that have one, which is told by its place here.
    private var gradients: [RenderTextGradient] = []
    /// The attribute with that place.
    private static let gradientKey = NSAttributedString.Key("AtomicRender.Gradient")

    /// An image in a line, with its size and how much of it hangs under the baseline.
    final class InlineImage {
        /// What is drawn; a symbol is drawn from its outline instead.
        let image: NSImage?
        let symbol: RenderImage?
        /// The `RenderImage` for Skia to draw directly.
        let renderImage: RenderImage
        let size: CGSize
        let drop: CGFloat
        /// Whether it takes the color of the text.
        let isTinted: Bool

        init?(_ given: RenderTextRun.Image, weight: Double, color: NSColor) {
            if case let .systemSymbol(name, pointSize, _, mode) = given.source {
                guard let metrics = NativeMacRenderer.symbolMetrics(named: name, pointSize: pointSize, weight: weight, scale: given.scale)
                else { return nil }
                let color = color.usingColorSpace(.sRGB) ?? .black
                let tint = RenderColor(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent, alpha: color.alphaComponent)
                var symbol = RenderImage(source: .systemSymbol(name, pointSize: pointSize, tint: tint, mode: mode), symbolWeight: weight)
                symbol.symbolInk = RenderRect(x: metrics.ink.minX / metrics.size.width, y: metrics.ink.minY / metrics.size.height,
                                              width: metrics.ink.width / metrics.size.width, height: metrics.ink.height / metrics.size.height)
                symbol.isDark = given.isDark
                self.symbol = symbol
                self.renderImage = symbol
                image = nil
                size = metrics.size
                drop = metrics.size.height - metrics.baseline
                isTinted = mode != .multicolor
                return
            }
            let found: NSImage? = switch given.source {
            case let .named(name, bundlePath):
                bundlePath.flatMap(Bundle.init(path:))?.image(forResource: name) ?? NSImage(named: name)
            case .encoded(let data): NSImage(data: data)
            case .file(let url): NSImage(contentsOf: url)
            case .bitmap(let bitmap):
                CFGetTypeID(bitmap.native) == CGImage.typeID
                    ? NSImage(cgImage: unsafeDowncast(bitmap.native, to: CGImage.self), size: .zero) : nil
            case .systemSymbol: nil
            }
            guard let found else { return nil }
            image = found
            symbol = nil
            renderImage = RenderImage(source: given.source)
            size = CGSize(width: given.width ?? found.size.width, height: given.height ?? found.size.height)
            drop = 0
            isTinted = false
        }

        /// Draws the image standing on `baseline`, in a context whose y axis goes up.
        func draw(x: CGFloat, baseline: CGFloat, opacity: CGFloat = 1, in context: CGContext) {
            if let symbol {
                context.saveGState()
                context.scaleBy(x: 1, y: -1)
                if !isTinted { context.setAlpha(opacity) }
                NativeMacRenderer.draw(symbol, in: CGRect(x: x, y: -baseline - size.height + drop, width: size.width, height: size.height),
                                       in: context)
                context.restoreGState()
            } else if let image {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                image.draw(in: CGRect(x: x, y: baseline - drop, width: size.width, height: size.height), from: .zero,
                           operation: .sourceOver, fraction: opacity)
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        /// Where it paints when it is drawn there.
        func painted(x: CGFloat, baseline: CGFloat) -> CGRect {
            let ink = symbol?.symbolInk ?? RenderRect(x: 0, y: 0, width: 1, height: 1)
            return CGRect(x: x + ink.x * size.width, y: baseline - drop + (1 - ink.y - ink.height) * size.height,
                          width: ink.width * size.width, height: ink.height * size.height)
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

    /// The attribute that keeps apart the letters of a part of the text with a look of its own.
    static let partKey = NSAttributedString.Key("AtomicRender.Part")

    /// A part of the text as an attribute: two that look the same are the same.
    final class Part: NSObject {
        let run: RenderTextRun
        private let look: RenderTextRun
        init(_ run: RenderTextRun) {
            self.run = run
            var look = run
            // Each image is its own.
            if run.image == nil { (look.location, look.length) = (0, 0) }
            self.look = look
        }
        override var hash: Int { look.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Part)?.look == look }
    }

    /// `text` as it is drawn in a rectangle of that size, and the width its lines are broken at.
    static func placed(_ text: RenderText, width: Double, height: Double, color: CGColor? = nil, usesContextColor: Bool = false,
                       resolve: (RenderColor) -> RenderColor = { $0 }) -> (RenderTextLayout, Double) {
        if text.minimumScaleFactor < 1 || text.allowsTightening {
            let layout = fitted(text, width: width, color: color).0
            return (usesContextColor ? RenderTextLayout(layout.text, usesContextColor: true) : layout, width)
        }
        let layout = RenderTextLayout(text, color: color, usesContextColor: usesContextColor, resolve: resolve)
        let holdsOneLine = height < text.fontSize * 1.5 && text.lineLimit != 1 && text.maxHeight == nil
        return (layout, holdsOneLine ? max(width, ceil(layout.naturalWidth)) : width)
    }

    /// With `usesContextColor` the letters take the color of the context they are drawn in, part by part.
    init(_ text: RenderText, color: CGColor? = nil, usesContextColor: Bool = false, resolve: (RenderColor) -> RenderColor = { $0 }) {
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
        if usesContextColor { attributes[NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)] = true }
        if text.isUnderlined { Self.underline(&attributes, text.underlineStyle) }
        if text.kerning != 0 { attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = text.kerning }
        if let language = text.language, !language.isEmpty {
            attributes[NSAttributedString.Key(kCTLanguageAttributeName as String)] = language
        }
        // With a gradient the parts are drawn one by one, in the color of the context.
        let fromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let hasGradients = !usesContextColor && (text.gradient != nil || text.runs.contains { $0.gradient != nil })
        if hasGradients {
            attributes[fromContext] = true
            if let gradient = text.gradient {
                gradients.append(gradient)
                attributes[Self.gradientKey] = 0
            }
        }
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
            if usesContextColor { changes[Self.partKey] = Part(run) }
            var lines = part
            if let size = run.lineFontSize { lines.fontSize = size }
            partMetrics.append((start..<start + range.length, RenderLineMetrics(
                lines, font: run.lineFontSize == nil ? partFont : Self.font(for: lines), offset: run.baselineOffset ?? 0)))
            if let isUnderlined = run.isUnderlined {
                if isUnderlined { Self.underline(&changes, run.underlineStyle) } else {
                    changes[NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)] = 0
                }
            }
            let runColor = run.color.map { resolve($0).cgColor }
            if color != nil, let runColor {
                changes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = runColor
            }
            var isGraded = hasGradients && text.gradient != nil
            if hasGradients {
                if let gradient = run.gradient {
                    if !gradients.contains(gradient) { gradients.append(gradient) }
                    changes[Self.gradientKey] = gradients.firstIndex(of: gradient)!
                    isGraded = true
                } else if run.color != nil {
                    changes[Self.gradientKey] = -1
                    isGraded = false
                }
            }
            if let kerning = run.kerning { changes[NSAttributedString.Key(kCTKernAttributeName as String)] = kerning }
            if let offset = run.baselineOffset, offset != 0 {
                changes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] = offset
            }
            if let given = run.image,
               let image = InlineImage(given, weight: part.weight ?? (part.isBold ? 700 : 400),
                                       color: isGraded ? .black : (runColor ?? color).flatMap(NSColor.init(cgColor:)) ?? .black) {
                changes[NSAttributedString.Key(kCTRunDelegateAttributeName as String)] = image.delegate
                images.append((start, image))
            }
            attributed.addAttributes(changes, range: range)
            if run.background != nil || run.isStrikethrough != nil {
                decorations.append((run, runColor ?? color))
            }
        }
        source = attributed
        setter = CTFramesetterCreateWithAttributedString(attributed)
    }

    /// Adds the line under the letters, which goes around the parts of them it would cross.
    private static func underline(_ attributes: inout [NSAttributedString.Key: Any], _ style: RenderText.LineStyle?) {
        let pattern: CTUnderlineStyleModifiers = switch style?.pattern ?? .solid {
        case .solid: .patternSolid
        case .dot: .patternDot
        case .dash: .patternDash
        case .dashDot: .patternDashDot
        case .dashDotDot: .patternDashDotDot
        }
        attributes[NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)] = CTUnderlineStyle.single.rawValue | pattern.rawValue
        if let color = style?.color { attributes[NSAttributedString.Key(kCTUnderlineColorAttributeName as String)] = color.cgColor }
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

    /// A line, from the top left corner of the text, y down to its baseline.
    struct Line {
        var line: CTLine
        var origin: CGPoint
        /// Where its characters start in the text.
        var start: Int
        /// How tall the text is up to this line.
        var bottom: Double
        /// Whether there is an ellipsis in place of the rest of the text.
        var isTruncated = false
        /// The layout width used to truncate this line, when `isTruncated` is true.
        var truncationWidth: Double?
        /// The width it is cut at, when not even an ellipsis has room.
        var cut: Double?
    }
    typealias Lines = [Line]

    /// A run of letters of one font and one color, with the places of its glyphs from the top left corner of the text, y
    /// down.
    struct GlyphRun {
        let font: CTFont
        let glyphs: [CGGlyph]
        let positions: [CGPoint]
        /// Its color in sRGB, red, green, blue and alpha, not premultiplied.
        let rgba: (Float, Float, Float, Float)
        /// The line it is in.
        var line = 0
        /// The gradient that colors it, drawn over all the letters of the text it colors; -1 is none.
        var gradient = -1
    }

    /// The gradients over the letters of `lines`: each over the runs it colors, and what it covers, from the top left corner
    /// of the text, y down.
    func gradientFills(of lines: Lines) -> [(index: Int, paint: RenderPaint, area: CGRect)] {
        gradients.indices.compactMap { index in
            var bounds = CGRect.null
            for shown in lines {
                let lineRange = CTLineGetStringRange(shown.line)
                for run in CTLineGetGlyphRuns(shown.line) as! [CTRun] {
                    let look = Look(run)
                    guard look.gradient == index else { continue }
                    // Where its letters or inline images paint, in whole points and one more around them, the y axis up.
                    var ink = CGRect.null
                    if !images.isEmpty {
                        let range = CTRunGetStringRange(run), start = range.location + shown.start - lineRange.location
                        for (location, image) in images where location >= start && location < start + range.length {
                            var place = CGPoint.zero
                            CTRunGetPositions(run, CFRange(location: 0, length: 1), &place)
                            ink = ink.union(image.painted(x: shown.origin.x + place.x, baseline: -shown.origin.y))
                        }
                    }
                    if ink.isNull {
                        let glyphs = CTRunGetImageBounds(run, nil, CFRange(location: 0, length: 0))
                        if !glyphs.isEmpty, !glyphs.isInfinite {
                            ink = glyphs.offsetBy(dx: shown.origin.x, dy: -shown.origin.y)
                        }
                    }
                    if !ink.isNull, !ink.isEmpty, !ink.isInfinite {
                        bounds = bounds.union(ink.integral.insetBy(dx: -1, dy: -1))
                    }
                    guard look.isUnderlined || isStruck(at: CTRunGetStringRange(run).location) else { continue }
                    var place = CGPoint.zero
                    CTRunGetPositions(run, CFRange(location: 0, length: 1), &place)
                    let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
                    let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as? NSFont ?? font
                    let height = look.isUnderlined ? runFont.underlineThickness - runFont.underlinePosition : 0
                    bounds = bounds.union(CGRect(x: shown.origin.x + place.x, y: -shown.origin.y - height, width: width, height: height).integral)
                }
            }
            guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
            let covered = gradients[index].bounds ?? RenderRect(x: bounds.minX, y: -bounds.maxY, width: bounds.width, height: bounds.height)
            // Letters go a little out of the room they take.
            let area = CGRect(x: bounds.minX, y: -bounds.maxY, width: bounds.width, height: bounds.height)
                .insetBy(dx: -bounds.height - 8, dy: -bounds.height - 8)
            return (index, gradients[index].paint(in: covered), area)
        }
    }

    /// A rectangle of one color that goes with the letters of a line: a background under them, or a line through them
    /// over them. From the top left corner of the text, y down.
    struct Strip {
        let line: Int
        let isUnder: Bool
        let rect: CGRect
        /// In extended sRGB, not premultiplied.
        let rgba: (Float, Float, Float, Float)
        /// The gradient that colors this strip; -1 for its own color.
        var gradient: Int = -1
    }

    /// `color` as red, green, blue and alpha of extended sRGB.
    private static func rgba(_ color: CGColor) -> (Float, Float, Float, Float) {
        let inRGB = color.converted(to: sRGB, intent: .defaultIntent, options: nil)?.components ?? []
        return inRGB.count == 4 ? (Float(inRGB[0]), Float(inRGB[1]), Float(inRGB[2]), Float(inRGB[3])) : (0, 0, 0, 1)
    }

    /// The backgrounds and the lines through the letters of `lines`, for letters of `color` drawn at `scale`.
    func strips(of lines: Lines, color: CGColor, scale: Double) -> [Strip] {
        guard !decorations.isEmpty || text.isStrikethrough else { return [] }
        var strips: [Strip] = []
        for (number, shown) in lines.enumerated() {
            let origin = shown.origin
            let parts = decorated(shown, color)
            if parts.contains(where: { $0.run.background != nil }) {
                var ascent: CGFloat = 0, descent: CGFloat = 0
                _ = CTLineGetTypographicBounds(shown.line, &ascent, &descent, nil)
                for part in parts {
                    guard let background = part.run.background else { continue }
                    strips.append(Strip(line: number, isUnder: true,
                                        rect: CGRect(x: part.x, y: origin.y - ascent, width: part.width, height: ascent + descent),
                                        rgba: (Float(background.red), Float(background.green), Float(background.blue),
                                               Float(background.alpha))))
                }
            }
            func strike(_ style: RenderText.LineStyle?, _ color: CGColor, ownGradient: Int, font: NSFont, x: Double, width: Double) {
                let gradient = style?.color == nil ? ownGradient : -1
                let fill = gradient < 0 ? Self.rgba(style?.color?.cgColor ?? color) : (Float(0), Float(0), Float(0), Float(1))
                // The y axis goes up there.
                for rect in strikeRects(style, font: font, x: x, width: width, baseline: -origin.y, scale: scale) {
                    strips.append(Strip(line: number, isUnder: false,
                                        rect: CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height),
                                        rgba: fill, gradient: gradient))
                }
            }
            for part in parts where part.run.isStrikethrough == true {
                strike(part.run.strikethroughStyle, part.color, ownGradient: part.gradient,
                       font: font(at: part.run.location), x: part.x, width: part.width)
            }
            if text.isStrikethrough {
                let lineWidth = CTLineGetTypographicBounds(shown.line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(shown.line)
                let own = text.gradient == nil || gradients.isEmpty ? -1 : 0
                strike(text.strikethroughStyle, color, ownGradient: own, font: font, x: origin.x, width: lineWidth)
            }
        }
        return strips
    }

    /// The gradient passes (`-1` for plain / own-colored, `0...` for gradient-colored) that have underlines in `line`.
    func underlineGradients(in line: CTLine) -> [Int] {
        var found = Set<Int>()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let look = Look(run)
            guard look.isUnderlined else { continue }
            found.insert(look.underlineColor != nil ? -1 : look.gradient)
        }
        return found.sorted()
    }

    /// Line `number` of `lines` with letters of no color, for the lines under them alone of `gradient` (`-1` for plain or
    /// own-colored underlines, `0...` for those colored by that gradient in opaque black). Nil when it has none, or when it
    /// cannot be made again alike.
    func underlines(of lines: Lines, line number: Int, color: CGColor, gradient: Int = -1) -> CTLine? {
        let shown = lines[number]
        let runs = CTLineGetGlyphRuns(shown.line) as! [CTRun]
        func matches(_ look: Look) -> Bool {
            guard look.isUnderlined else { return false }
            return gradient < 0 ? (look.gradient < 0 || look.underlineColor != nil) : (look.gradient == gradient && look.underlineColor == nil)
        }
        guard runs.contains(where: { matches(Look($0)) }) else { return nil }
        let clear = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        let made: CTLine
        if shown.isTruncated {
            guard let width = shown.truncationWidth else { return nil }
            let (rest, ellipsis) = truncatedParts(from: shown.start)
            func prepare(_ target: NSMutableAttributedString) {
                let all = NSRange(location: 0, length: target.length)
                guard all.length > 0 else { return }
                var updates: [(NSRange, CGColor?)] = []
                target.enumerateAttributes(in: all, options: []) { attrs, subrange, _ in
                    let look = Look(attrs as NSDictionary)
                    guard look.isUnderlined else { return }
                    if matches(look) {
                        let lineColor = gradient < 0 ? (look.underlineColor ?? look.color ?? color) : black
                        updates.append((subrange, lineColor))
                    } else {
                        updates.append((subrange, nil))
                    }
                }
                target.removeAttribute(NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String), range: all)
                target.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), value: clear, range: all)
                for (subrange, lineColor) in updates {
                    if let lineColor {
                        target.addAttribute(NSAttributedString.Key(kCTUnderlineColorAttributeName as String), value: lineColor, range: subrange)
                    } else {
                        target.removeAttribute(NSAttributedString.Key(kCTUnderlineStyleAttributeName as String), range: subrange)
                        target.removeAttribute(NSAttributedString.Key(kCTUnderlineColorAttributeName as String), range: subrange)
                    }
                }
            }
            prepare(rest)
            prepare(ellipsis)
            let full = CTLineCreateWithAttributedString(rest)
            made = CTLineCreateTruncatedLine(full, width, truncationType, CTLineCreateWithAttributedString(ellipsis)) ?? full
        } else {
            let range = CTLineGetStringRange(shown.line)
            guard shown.start >= 0, shown.start + range.length <= source.length else { return nil }
            let copy = NSMutableAttributedString(attributedString: source.attributedSubstring(from: NSRange(location: shown.start, length: range.length)))
            let all = NSRange(location: 0, length: copy.length)
            copy.removeAttribute(NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String), range: all)
            copy.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String), value: clear, range: all)
            for run in runs {
                let look = Look(run), part = CTRunGetStringRange(run)
                guard look.isUnderlined else { continue }
                let local = NSRange(location: part.location - range.location, length: part.length)
                if matches(look) {
                    let lineColor = gradient < 0 ? (look.underlineColor ?? look.color ?? color) : black
                    copy.addAttribute(NSAttributedString.Key(kCTUnderlineColorAttributeName as String), value: lineColor, range: local)
                } else {
                    copy.removeAttribute(NSAttributedString.Key(kCTUnderlineStyleAttributeName as String), range: local)
                    copy.removeAttribute(NSAttributedString.Key(kCTUnderlineColorAttributeName as String), range: local)
                }
            }
            made = CTLineCreateWithAttributedString(copy)
        }
        // The same letters in the same places, or nothing.
        guard CTLineGetGlyphCount(made) == CTLineGetGlyphCount(shown.line),
              abs(CTLineGetTypographicBounds(made, nil, nil, nil) - CTLineGetTypographicBounds(shown.line, nil, nil, nil)) < 0.01
        else { return nil }
        return made
    }

    /// An inline image placed in a line, from the top left corner of the text, y down.
    struct InlinePicture {
        let line: Int
        let gradient: Int
        let image: RenderImage
        let rect: RenderRect
    }

    /// The inline images of `lines`, in line order, with their rectangles from the top left corner of the text, y down.
    func inlinePictures(of lines: Lines) -> [InlinePicture] {
        guard !images.isEmpty else { return [] }
        var result: [InlinePicture] = []
        for (number, shown) in lines.enumerated() {
            let lineRange = CTLineGetStringRange(shown.line), shift = shown.start - lineRange.location
            for (location, inline) in images where location >= shown.start && location < shown.start + lineRange.length {
                let x = shown.origin.x + CTLineGetOffsetForStringIndex(shown.line, location - shift, nil)
                let rect = RenderRect(x: x, y: shown.origin.y - inline.size.height + inline.drop,
                                      width: inline.size.width, height: inline.size.height)
                result.append(InlinePicture(line: number, gradient: gradient(at: location), image: inline.renderImage, rect: rect))
            }
        }
        return result
    }

    /// The letters of `lines` as runs of glyphs, and the width the text is cut at; nil when the lines have letters set
    /// slanted or turned.
    /// Extended, so that the colors of wider gamuts are kept.
    private static let sRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)!

    func glyphRuns(of lines: Lines, color: CGColor) -> (runs: [GlyphRun], cut: Double?)? {
        var runs: [GlyphRun] = []
        for (number, shown) in lines.enumerated() {
            for run in CTLineGetGlyphRuns(shown.line) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { continue }
                let look = Look(run)
                let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as CFTypeRef?
                guard CTRunGetTextMatrix(run).isIdentity, let font, CFGetTypeID(font) == CTFontGetTypeID()
                else { return nil }
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var places = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &places)
                // The runs are drawn up from the baseline.
                let positions = places.map { CGPoint(x: shown.origin.x + $0.x, y: shown.origin.y - $0.y) }
                runs.append(GlyphRun(font: unsafeDowncast(font, to: CTFont.self), glyphs: glyphs, positions: positions,
                                     rgba: look.gradient < 0 ? Self.rgba(look.color ?? color) : (0, 0, 0, 1), line: number,
                                     gradient: look.gradient))
            }
        }
        return (runs, lines.last?.cut)
    }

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

    /// All the lines of the text broken at `width`, whatever its limits.
    private func broken(width: Double) -> Lines {
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 1_000_000), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        let all = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: all.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var result: Lines = []
        result.reserveCapacity(all.count + 1)
        var baseline = 0.0
        var previous: RenderLineMetrics?
        let scale = text.displayScale
        func add(_ line: CTLine, x: Double, _ range: CFRange) {
            let current = metrics(in: range)
            if let previous {
                baseline += previous == current ? current.pitch : previous.pitch - previous.ascent + current.ascent
            } else {
                baseline = current.ascent
            }
            previous = current
            // A line stands on a whole pixel, and leaves the next one where it would be without that.
            let y = (baseline * scale - 1e-6).rounded(.up) / scale
            result.append(Line(line: line, origin: CGPoint(x: x, y: y), start: range.location, bottom: baseline + current.descent))
        }
        for (line, x) in withoutLoneWords(zip(all, origins).map { ($0, $1.x) }, width: width) { add(line, x: x, CTLineGetStringRange(line)) }
        // A line starts after a break even when nothing follows.
        if text.string.hasSuffix("\n") {
            let x: Double = switch text.alignment { case .leading: 0; case .center: width / 2; case .trailing: width }
            add(CTLineCreateWithAttributedString(NSAttributedString()), x: x, CFRange(location: source.length, length: 0))
        }
        return result
    }

    /// Where the words of `string` within `range` start.
    private static func words(in string: NSString, _ range: CFRange) -> [Int] {
        var starts: [Int] = []
        string.enumerateSubstrings(in: NSRange(location: range.location, length: range.length),
                                   options: [.byWords, .substringNotRequired]) { _, word, _, _ in starts.append(word.location) }
        return starts
    }

    /// The last place before `end` where `range` of `string` can be broken into lines.
    private static func lineBreak(before end: Int, in string: NSString, _ range: CFRange) -> Int? {
        guard let tokenizer = CFStringTokenizerCreate(nil, string, range, kCFStringTokenizerUnitLineBreak, nil) else { return nil }
        var last: Int?
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let start = CFStringTokenizerGetCurrentTokenRange(tokenizer).location
            if start >= end { break }
            last = start
        }
        return last
    }

    /// The lines, with a word from the first line of a paragraph of two moved to the second one when that had only one
    /// word, as the text system of the Mac does. It does so for a word of up to ten characters, if the first line stays
    /// long enough.
    private func withoutLoneWords(_ lines: [(CTLine, CGFloat)], width: Double) -> [(CTLine, CGFloat)] {
        guard lines.count > 1 else { return lines }
        let string = source.string as NSString
        func endsParagraph(_ range: CFRange) -> Bool {
            let end = range.location + range.length
            return end >= string.length || (range.length > 0 && CharacterSet.newlines.contains(UnicodeScalar(string.character(at: end - 1)) ?? " "))
        }
        var lines = lines
        var first = 0
        while first < lines.count {
            var last = first
            while last < lines.count - 1, !endsParagraph(CTLineGetStringRange(lines[last].0)) { last += 1 }
            defer { first = last + 1 }
            guard last == first + 1 else { continue }
            let (top, bottom) = (CTLineGetStringRange(lines[first].0), CTLineGetStringRange(lines[last].0))
            let whole = CFRange(location: top.location, length: top.length + bottom.length)
            let endsInBreak = CharacterSet.newlines.contains(UnicodeScalar(string.character(at: whole.location + whole.length - 1)) ?? " ")
            guard bottom.length - (endsInBreak ? 1 : 0) <= 10,
                  Self.words(in: string, bottom) == [bottom.location],
                  let new = Self.lineBreak(before: bottom.location, in: string, whole),
                  new > top.location else { continue }
            func made(_ start: Int, _ end: Int) -> (line: CTLine, whole: Double, visible: Double) {
                let line = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter), CFRange(location: start, length: end - start))
                let length = CTLineGetTypographicBounds(line, nil, nil, nil)
                return (line, length, length - CTLineGetTrailingWhitespaceWidth(line))
            }
            let end = whole.location + whole.length
            let (upper, lower) = (made(top.location, new), made(new, end))
            let word = CTLineGetTypographicBounds(lines[last].0, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(lines[last].0)
            guard lower.visible <= width, upper.whole >= 0.6 * lower.visible, upper.whole >= word else { continue }
            func start(_ length: Double) -> CGFloat {
                switch text.alignment { case .leading: 0; case .center: (width - length) / 2; case .trailing: width - length }
            }
            lines[first] = (upper.line, start(upper.visible))
            lines[last] = (lower.line, start(lower.visible))
        }
        return lines
    }

    /// The lines of the text broken at `width`, with the last one kept under the line limit, and in the height of the
    /// text when it has one, truncated when more follow. There is always one.
    func lines(width: Double, limit: Int? = nil) -> Lines {
        var lines = broken(width: width)
        guard !lines.isEmpty else { return lines }
        var kept = max(1, min(lines.count, text.lineLimit ?? lines.count, limit ?? lines.count))
        if let height = text.maxHeight { kept = max(1, min(kept, Self.count(of: lines, in: height))) }
        guard kept < lines.count || (text.lineLimit == 1 && naturalWidth > width + 1) else { return lines }
        lines.removeLast(lines.count - kept)
        let (line, isCut) = truncated(from: lines[kept - 1].start, width: width)
        let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        lines[kept - 1].line = line
        lines[kept - 1].isTruncated = true
        lines[kept - 1].truncationWidth = width
        // After it there is only what its letters take.
        if kept > 1 || text.lineLimit != 1 { lines[kept - 1].bottom -= metrics(in: CFRange(location: lines[kept - 1].start, length: 1)).room }
        if isCut {
            (lines[kept - 1].cut, lines[kept - 1].origin.x) = (width, 0)
            return lines
        }
        lines[kept - 1].origin.x = switch text.alignment {
        case .leading: 0
        case .center: (width - lineWidth) / 2
        case .trailing: width - lineWidth
        }
        return lines
    }

    /// How many of `lines` a height holds.
    static func count(of lines: Lines, in height: Double) -> Int {
        lines.firstIndex { $0.bottom > height + 0.01 } ?? lines.count
    }

    /// The metrics of the line with those characters: the tallest of its fonts.
    func metrics(in range: CFRange) -> RenderLineMetrics {
        guard !images.isEmpty else { return lettersMetrics(in: range) }
        // An image taller than the letters makes room for itself.
        var all = lettersMetrics(in: range)
        for (location, image) in images where location >= range.location && location < range.location + range.length {
            all = all.union(RenderLineMetrics(ascent: image.size.height - image.drop, descent: image.drop, spacing: max(0, text.lineSpacing)))
        }
        return all
    }

    private func lettersMetrics(in range: CFRange) -> RenderLineMetrics {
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

    private var truncationType: CTLineTruncationType {
        switch text.truncation {
        case .head: .start
        case .middle: .middle
        case .tail: .end
        }
    }

    private func truncatedParts(from location: Int) -> (rest: NSMutableAttributedString, ellipsis: NSMutableAttributedString) {
        let start = min(max(0, location), source.length)
        let rest = NSMutableAttributedString(attributedString: source.attributedSubstring(
            from: NSRange(location: start, length: source.length - start)))
        var attributes = rest.length > 0 ? rest.attributes(at: 0, effectiveRange: nil)
            : source.length > 0 ? source.attributes(at: 0, effectiveRange: nil) : [:]
        attributes[NSAttributedString.Key(kCTRunDelegateAttributeName as String)] = nil
        let ellipsis = NSMutableAttributedString(string: "\u{2026}", attributes: attributes)
        let lineBreak = (rest.string as NSString).range(of: "\n")
        if lineBreak.location != NSNotFound {
            if text.truncation == .tail {
                rest.deleteCharacters(in: NSRange(location: lineBreak.location, length: rest.length - lineBreak.location))
                // An empty last line is not missed.
                if start + lineBreak.location + 1 < source.length { rest.append(ellipsis) }
            } else {
                rest.mutableString.replaceOccurrences(of: "\n", with: " ", range: NSRange(location: 0, length: rest.length))
            }
        }
        return (rest, ellipsis)
    }

    /// The rest of the text from `location`, on one line ending with an ellipsis where it passes `width`, or where the
    /// line ends with more of them after it.
    private func truncated(from location: Int, width: Double) -> (line: CTLine, isCut: Bool) {
        let (rest, ellipsis) = truncatedParts(from: location)
        let line = CTLineCreateWithAttributedString(rest)
        guard let short = CTLineCreateTruncatedLine(line, width, truncationType, CTLineCreateWithAttributedString(ellipsis)) else {
            return (line, true)
        }
        return (short, false)
    }

    /// The size of the text broken at `width`, or on one line when `width` is nil, and how far below its top its first
    /// and last baselines are.
    fileprivate func measure(width: Double?, limit: Int? = nil) -> RenderTextMeasures.Measure {
        let breakWidth = width.map { max(1, $0) } ?? Double(CGFloat.greatestFiniteMagnitude / 4)
        let lines = lines(width: breakWidth, limit: limit)
        guard let first = lines.first, let last = lines.last else {
            // A text of nothing is as tall whatever its font.
            return .init(size: CGSize(width: 0, height: 14), baselines: (11, 11), widest: 0, bottoms: [])
        }
        // Spaces at the end count, as a caret placed after them shows.
        let widest = lines.map { CTLineGetTypographicBounds($0.line, nil, nil, nil) }.max() ?? 0
        return .init(size: CGSize(width: min(widest, width ?? widest), height: last.bottom),
                     baselines: (first.origin.y, last.origin.y), widest: widest,
                     bottoms: lines.count > 1 ? lines.map(\.bottom) : [])
    }

    /// Draws `lines`, those of this text, with their underline and strikethrough, in a context whose origin is the
    /// top-left corner of the text and whose y axis goes up. The letters of a gradient let `paint` through.
    func draw(_ lines: Lines, in context: CGContext, color: CGColor, paint: (RenderPaint, CGContext) -> Void) {
        if let cut = lines.last?.cut {
            var whole = lines
            whole[whole.count - 1].cut = nil
            context.saveGState()
            defer { context.restoreGState() }
            context.clip(to: CGRect(x: 0, y: -1_000_000, width: cut, height: 2_000_000))
            return draw(whole, in: context, color: color, paint: paint)
        }
        for shown in lines {
            let (line, origin) = (shown.line, shown.origin)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let parts = decorated(shown, color)
            if parts.contains(where: { $0.run.background != nil }) { _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil) }
            for part in parts {
                guard let background = part.run.background else { continue }
                context.setFillColor(background.cgColor)
                context.fill(CGRect(x: part.x, y: -origin.y - descent, width: part.width, height: ascent + descent))
            }
            if gradients.isEmpty {
                context.textPosition = CGPoint(x: origin.x, y: -origin.y)
                CTLineDraw(line, context)
            } else {
                // The letters of a gradient come later, but not a line of another color under them.
                for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                    let look = Look(run)
                    if look.gradient < 0 {
                        draw(run, of: shown, look, look.color ?? color, in: context)
                    } else if let color = look.underlineColor {
                        underline(run, of: shown, color, in: context)
                    }
                }
            }
            drawExtras(of: shown, parts, gradient: -1, color: color, in: context)
        }
        for index in gradients.indices { draw(lines, gradient: index, in: context, paint: paint) }
    }

    /// A part of a line that has a decoration of its own, from where to where along it.
    private typealias DecoratedPart = (run: RenderTextRun, color: CGColor, gradient: Int, x: CGFloat, width: CGFloat)

    private func decorated(_ shown: Line, _ color: CGColor) -> [DecoratedPart] {
        guard !decorations.isEmpty else { return [] }
        // A truncated line has its characters counted from its start.
        let lineRange = CTLineGetStringRange(shown.line), shift = shown.start - lineRange.location
        return decorations.compactMap { decoration in
            let start = max(decoration.run.location, shown.start)
            let end = min(decoration.run.location + decoration.run.length, shown.start + lineRange.length)
            guard end > start else { return nil }
            let from = CTLineGetOffsetForStringIndex(shown.line, start - shift, nil)
            let to = CTLineGetOffsetForStringIndex(shown.line, end - shift, nil)
            return (decoration.run, decoration.color ?? color, gradient(at: start), shown.origin.x + from, to - from)
        }
    }

    /// Which gradient the letter at `location` has; -1 is none.
    private func gradient(at location: Int) -> Int {
        guard !gradients.isEmpty, location < source.length else { return -1 }
        return source.attribute(Self.gradientKey, at: location, effectiveRange: nil) as? Int ?? -1
    }

    /// Draws the images of a line and the lines through its letters: those colored by `gradient`, -1 for the ones that
    /// none colors.
    private func drawExtras(of shown: Line, _ parts: [DecoratedPart], gradient: Int, color: CGColor, in context: CGContext) {
        let (line, origin) = (shown.line, shown.origin)
        if !images.isEmpty {
            let lineRange = CTLineGetStringRange(line), shift = shown.start - lineRange.location
            for (location, image) in images
            where location >= shown.start && location < shown.start + lineRange.length && self.gradient(at: location) == gradient {
                image.draw(x: origin.x + CTLineGetOffsetForStringIndex(line, location - shift, nil), baseline: -origin.y, in: context)
            }
        }
        /// A line of a color of its own is not colored by the gradient.
        func isDrawn(_ style: RenderText.LineStyle?, _ own: Int) -> Bool { (style?.color == nil ? own : -1) == gradient }
        for part in parts where part.run.isStrikethrough == true && isDrawn(part.run.strikethroughStyle, part.gradient) {
            strike(part.run.strikethroughStyle, gradient < 0 ? part.color : color, font: font(at: part.run.location), x: part.x,
                   width: part.width, baseline: -origin.y, in: context)
        }
        guard text.isStrikethrough, isDrawn(text.strikethroughStyle, text.gradient == nil || gradients.isEmpty ? -1 : 0) else { return }
        let lineWidth = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
        strike(text.strikethroughStyle, color, font: font, x: origin.x, width: lineWidth, baseline: -origin.y, in: context)
    }

    func font(at location: Int) -> NSFont {
        guard location < source.length else { return font }
        return source.attribute(NSAttributedString.Key(kCTFontAttributeName as String), at: location, effectiveRange: nil) as? NSFont ?? font
    }

    /// Where the letters or the images of `run` paint, in whole points and one more around them.
    private func painted(_ run: CTRun, of shown: Line, in context: CGContext) -> CGRect {
        let origin = CGPoint(x: shown.origin.x, y: -shown.origin.y)
        let range = CTRunGetStringRange(run), start = range.location + shown.start - CTLineGetStringRange(shown.line).location
        var ink = CGRect.null
        for (location, image) in images where location >= start && location < start + range.length {
            var place = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &place)
            ink = ink.union(image.painted(x: origin.x + place.x, baseline: origin.y))
        }
        if ink.isNull {
            context.textPosition = .zero
            ink = CTRunGetImageBounds(run, context, CFRange(location: 0, length: 0)).offsetBy(dx: origin.x, dy: origin.y)
        }
        guard !ink.isEmpty, !ink.isInfinite else { return .null }
        return ink.integral.insetBy(dx: -1, dy: -1)
    }

    /// What the attributes of a run say of how to draw it.
    private struct Look {
        let gradient: Int
        let color: CGColor?
        let isUnderlined: Bool
        let underlineColor: CGColor?

        init(_ run: CTRun) {
            self.init(CTRunGetAttributes(run) as NSDictionary)
        }

        init(_ attributes: NSDictionary) {
            gradient = attributes[RenderTextLayout.gradientKey] as? Int ?? -1
            isUnderlined = (attributes[kCTUnderlineStyleAttributeName as String] as? Int32 ?? 0) != 0
            func color(_ key: CFString) -> CGColor? {
                let color = attributes[key as String] as CFTypeRef?
                return color.flatMap { CFGetTypeID($0) == CGColor.typeID ? unsafeDowncast($0, to: CGColor.self) : nil }
            }
            self.color = color(kCTForegroundColorAttributeName)
            underlineColor = color(kCTUnderlineColorAttributeName)
        }
    }

    /// Draws a run by itself with the line under it.
    private func draw(_ run: CTRun, of shown: Line, _ look: Look, _ color: CGColor, in context: CGContext) {
        context.setFillColor(color)
        context.textPosition = CGPoint(x: shown.origin.x, y: -shown.origin.y)
        CTRunDraw(run, context, CFRange(location: 0, length: 0))
        if look.isUnderlined { underline(run, of: shown, look.underlineColor ?? color, in: context) }
    }

    /// Draws the line under a run, which only comes with its whole line: the letters are drawn without color.
    private func underline(_ run: CTRun, of shown: Line, _ color: CGColor, in context: CGContext) {
        var place = CGPoint.zero
        CTRunGetPositions(run, CFRange(location: 0, length: 1), &place)
        let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
        let (from, to) = wholePixels(shown.origin.x + place.x, width)
        context.saveGState()
        context.clip(to: CGRect(x: from, y: -shown.origin.y - 1000, width: to - from, height: 1000))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))
        context.setStrokeColor(color)
        context.textPosition = CGPoint(x: shown.origin.x, y: -shown.origin.y)
        CTLineDraw(shown.line, context)
        context.restoreGState()
    }

    /// The whole pixels something `width` wide from `x` touches.
    private func wholePixels(_ x: Double, _ width: Double) -> (from: Double, to: Double) {
        let scale = text.displayScale
        return ((x * scale + 1e-6).rounded(.down) / scale, ((x + width) * scale - 1e-6).rounded(.up) / scale)
    }

    /// Draws the letters that the gradient at `index` colors, all those of the text under the same one.
    private func draw(_ lines: Lines, gradient index: Int, in context: CGContext, paint: (RenderPaint, CGContext) -> Void) {
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
        var found: [(line: Int, run: CTRun, look: Look)] = []
        var bounds = CGRect.null
        for (number, shown) in lines.enumerated() {
            for run in CTLineGetGlyphRuns(shown.line) as! [CTRun] {
                let look = Look(run)
                guard look.gradient == index else { continue }
                found.append((number, run, look))
                bounds = bounds.union(painted(run, of: shown, in: context))
                guard look.isUnderlined || isStruck(at: CTRunGetStringRange(run).location) else { continue }
                // The lines of the letters are as long as these.
                var place = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &place)
                let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
                let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as? NSFont ?? font
                let height = look.isUnderlined ? font.underlineThickness - font.underlinePosition : 0
                bounds = bounds.union(CGRect(x: shown.origin.x + place.x, y: -shown.origin.y - height, width: width, height: height).integral)
            }
        }
        guard !found.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let covered = gradients[index].bounds ?? RenderRect(x: bounds.minX, y: -bounds.maxY, width: bounds.width, height: bounds.height)
        context.saveGState()
        defer { context.restoreGState() }
        // Letters go a little out of the room they take.
        context.clip(to: bounds.insetBy(dx: -bounds.height - 8, dy: -bounds.height - 8))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        for (number, run, look) in found {
            context.setFillColor(black)
            context.textPosition = CGPoint(x: lines[number].origin.x, y: -lines[number].origin.y)
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
            if look.isUnderlined, look.underlineColor == nil { underline(run, of: lines[number], black, in: context) }
        }
        for shown in lines { drawExtras(of: shown, decorated(shown, black), gradient: index, color: black, in: context) }
        context.setBlendMode(.sourceIn)
        context.scaleBy(x: 1, y: -1)
        paint(gradients[index].paint(in: covered), context)
        context.endTransparencyLayer()
    }

    /// Whether a line of its color goes through the letter at `location`.
    private func isStruck(at location: Int) -> Bool {
        let part = decorations.last { NSLocationInRange(location, NSRange(location: $0.run.location, length: $0.run.length)) }?.run
        guard let part, let isStruck = part.isStrikethrough else { return text.isStrikethrough && text.strikethroughStyle?.color == nil }
        return isStruck && part.strikethroughStyle?.color == nil
    }

    /// Draws the line through letters that stand on `baseline`, on whole pixels.
    func strike(_ style: RenderText.LineStyle?, _ color: CGColor, font: NSFont, x: Double, width: Double, baseline: Double, in context: CGContext) {
        let matrix = context.ctm, scale = hypot(matrix.a, matrix.b)
        context.setFillColor(style?.color?.cgColor ?? color)
        for rect in strikeRects(style, font: font, x: x, width: width, baseline: baseline, scale: scale) { context.fill(rect) }
    }

    /// The rectangles of the line through letters that stand on `baseline`, on whole pixels at `scale`; the y axis goes up.
    func strikeRects(_ style: RenderText.LineStyle?, font: NSFont, x: Double, width: Double, baseline: Double, scale: Double) -> [CGRect] {
        let scale = max(scale, 0.01)
        let thickness = Double(font.underlineThickness), top = Double(font.xHeight) / 2 + thickness / 2
        let upper = (top * scale).rounded(.up) / scale, height = (thickness * scale).rounded(.up) / scale
        let (from, to) = wholePixels(x, width)
        return strokeRects(style, CGRect(x: from, y: baseline + upper - height, width: to - from, height: height))
    }

    /// Where the line under letters that stand on `baseline` is, on whole pixels.
    func underlineStrip(x: Double, width: Double, baseline: Double, in context: CGContext) -> CGRect {
        let matrix = context.ctm, scale = max(hypot(matrix.a, matrix.b), 0.01)
        let thickness = Double(font.underlineThickness), top = -Double(font.underlinePosition) - thickness / 2
        let upper = (top * scale).rounded(.down) / scale, height = (thickness * scale).rounded(.up) / scale
        return CGRect(x: x, y: baseline - upper - height, width: width, height: height)
    }

    /// The pieces of the line that fills `rect`: all of it, or its dots and dashes.
    private func strokeRects(_ style: RenderText.LineStyle?, _ rect: CGRect) -> [CGRect] {
        let unit = rect.height
        let pattern: [CGFloat] = switch style?.pattern ?? .solid {
        case .solid: []
        case .dot: [3, 3]
        case .dash: [10, 5]
        case .dashDot: [10, 3, 3, 3]
        case .dashDotDot: [10, 3, 3, 3, 3, 3]
        }
        guard !pattern.isEmpty else { return [rect] }
        var x = rect.minX, index = 0, pieces: [CGRect] = []
        while x < rect.maxX {
            let length = pattern[index % pattern.count] * unit
            if index.isMultiple(of: 2) {
                pieces.append(CGRect(x: x, y: rect.minY, width: min(length, rect.maxX - x), height: unit))
            }
            x += length
            index += 1
        }
        return pieces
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
    /// How much of the descent is more than what the letters take.
    var room = 0.0

    init(ascent: Double, descent: Double, spacing: Double) {
        self.ascent = ascent
        self.descent = descent
        pitch = ascent + descent + spacing
    }

    init(_ text: RenderText, font: NSFont, offset: Double = 0) {
        let up = font.ascender, down = -font.descender
        let isSystem = text.fontName.map { font.familyName != $0 && font.fontName != $0 } ?? true
        ascent = up.rounded()
        descent = isSystem && text.fontSize <= 21 ? down.rounded(.up) : down.rounded()
        pitch = ascent + descent + max(0, text.lineSpacing)
        if isSystem, let style = text.style, Self.set(style)?.size == text.fontSize {
            // A text style has a space between its lines, unless the text sets a larger one.
            var leading = Self.leading(of: text, font: font)
            if text.lineSpacing > leading {
                leading = text.lineSpacing
            } else if text.lineSpacing < 0 {
                leading = max(0, leading + text.lineSpacing)
            }
            pitch = up + down + leading
            // Its last line has room for all of its letters, and for no more when they are large.
            if text.design == .serif { descent = (down - 0.2).rounded(.up) }
            descent = text.fontSize > 21 ? up + down - ascent : max(descent, up + down - ascent)
            room = descent - (up + down - ascent)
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
    /// Whether the text broken at `width` takes more lines than its limit or more height than there is.
    func overflows(width: Double, height: Double?) -> Bool {
        let all = broken(width: width)
        if let limit = text.lineLimit, all.count > max(1, limit) { return true }
        guard let height, let last = all.last else { return false }
        return last.bottom > height + 0.01
    }

    /// The layout of `text` set to fit `width` and `height`: closer characters first, when tightening is allowed, then
    /// smaller ones, down to the minimum scale factor. With nothing to fit in the text is set as it is.
    static func fitted(_ text: RenderText, width: Double?, height: Double? = nil,
                       color: CGColor? = nil) -> (RenderTextLayout, RenderTextFit) {
        let plain = RenderTextLayout(text, color: color)
        let canTighten = text.allowsTightening && width != nil
        let width = width.map { max(1, $0) } ?? Double(CGFloat.greatestFiniteMagnitude / 4)
        let height = height ?? text.maxHeight
        let isTooLong = plain.overflows(width: width, height: height)
        guard isTooLong, text.minimumScaleFactor < 1 || canTighten else {
            return (plain, RenderTextFit(fontSize: text.fontSize, kerning: text.kerning, isTruncated: isTooLong))
        }
        func fit(_ trial: RenderText) -> RenderTextLayout? {
            let layout = RenderTextLayout(trial, color: color)
            return layout.overflows(width: width, height: height) ? nil : layout
        }
        var trial = text
        if canTighten {
            // Up to about a twentieth of the letter size, in small steps.
            let most = text.fontSize * 0.05
            var taken = 0.0
            while taken < most {
                taken = min(most, taken + text.fontSize * 0.005)
                trial.kerning = text.kerning - taken
                if let layout = fit(trial) {
                    return (layout, RenderTextFit(fontSize: trial.fontSize, kerning: trial.kerning, isTruncated: false))
                }
            }
        }
        /// The text with its letters, and those of its parts, `scale` times as large.
        func scaled(_ scale: Double) -> RenderText {
            var result = trial
            result.fontSize = text.fontSize * scale
            result.lineFontSize = text.lineFontSize.map { $0 * scale }
            result.style = nil
            for index in result.runs.indices {
                result.runs[index].fontSize = result.runs[index].fontSize.map { $0 * scale }
                result.runs[index].style = nil
                if case let .systemSymbol(name, pointSize, tint, mode)? = result.runs[index].image?.source {
                    result.runs[index].image?.source = .systemSymbol(name, pointSize: pointSize * scale, tint: tint, mode: mode)
                }
            }
            return result
        }
        let least = max(0.01, min(1, text.minimumScaleFactor))
        let smallest = scaled(least)
        guard least < 1, var best = fit(smallest) else {
            let last = least < 1 ? smallest : trial
            return (RenderTextLayout(last, color: color),
                    RenderTextFit(fontSize: last.fontSize, kerning: last.kerning, isTruncated: true))
        }
        // The largest letters that fit, to a hundredth of their size.
        var (fits, passes) = (least, 1.0)
        while passes - fits > 0.01 {
            let middle = (fits + passes) / 2
            if let layout = fit(scaled(middle)) { (fits, best) = (middle, layout) } else { passes = middle }
        }
        return (best, RenderTextFit(fontSize: best.text.fontSize, kerning: best.text.kerning, isTruncated: false))
    }
}

/// What a text measures, kept while it is on screen: views are measured again with each change of what is around them.
public final class RenderTextMeasures: @unchecked Sendable {
    private let text: RenderText
    /// The text as it is set when it is not fitted to a width.
    private let layout: RenderTextLayout
    /// The size and the baselines of the text with nothing to break its lines but what it says.
    private let natural: Measure
    /// Whether all its lines are shown when they have room.
    private let isWhole: Bool
    private var broken: [UInt64: Measure] = [:]
    private var limited: [Limit: Measure] = [:]

    /// What cuts a text: a width, and a number of lines or, for a text that shrinks, a height.
    private struct Limit: Hashable {
        var width: UInt64?
        var lines: Int?
        var height: UInt64?
    }
    private var space: (above: Double, below: Double, leading: Double)?
    // Core Text lays out in one thread at a time.
    private let lock = NSLock()

    public struct Measure {
        /// The size of the text; its width is not rounded.
        public var size: CGSize
        /// How far below the top of the text its first and last baselines are.
        public var baselines: (first: Double, last: Double)
        /// The width of the longest line, before it is rounded.
        var widest: Double
        /// How tall the text is up to each of its lines, when there are several.
        var bottoms: [Double]
    }

    private init(_ text: RenderText) {
        self.text = text
        layout = RenderTextLayout(text)
        natural = layout.measure(width: nil)
        isWhole = text.lineLimit == nil || text.string.rangeOfCharacter(from: .newlines) == nil
    }

    private var isFitted: Bool { text.minimumScaleFactor < 1 || text.allowsTightening }

    /// The text broken at `width`, or on one line when `width` is nil, with the lines that `height` has room for: at
    /// least one.
    public func measure(width: Double?, height: Double? = nil) -> Measure {
        let whole = measure(width: width)
        guard let height, height < whole.size.height - 0.01 else { return whole }
        var limit = Limit(width: width?.bitPattern)
        if isFitted {
            limit.height = height.bitPattern
        } else {
            guard !whole.bottoms.isEmpty else { return whole }
            limit.lines = max(1, whole.bottoms.firstIndex { $0 > height + 0.01 } ?? whole.bottoms.count)
        }
        lock.lock()
        defer { lock.unlock() }
        if let known = limited[limit] { return known }
        let result: Measure
        if isFitted {
            let layout = RenderTextLayout.fitted(text, width: width, height: height).0
            let lines = layout.measure(width: width).bottoms
            result = layout.measure(width: width, limit: max(1, lines.firstIndex { $0 > height + 0.01 } ?? max(1, lines.count)))
        } else {
            result = layout.measure(width: width, limit: limit.lines)
        }
        if limited.count >= 16 { limited.removeAll(keepingCapacity: true) }
        limited[limit] = result
        return result
    }

    private func measure(width: Double?) -> Measure {
        // With room for its longest line, a text is as it is with no width.
        guard let width, !isWhole || natural.widest > width else { return natural }
        lock.lock()
        defer { lock.unlock() }
        if let known = broken[width.bitPattern] { return known }
        let result = (isFitted ? RenderTextLayout.fitted(text, width: width).0 : layout).measure(width: width)
        if broken.count >= 16 { broken.removeAll(keepingCapacity: true) }
        broken[width.bitPattern] = result
        return result
    }

    /// The space the text wants to what is above and below it (see `NativeMacRenderer.spacing(of:)`).
    public var spacing: (above: Double, below: Double, leading: Double) {
        lock.lock()
        defer { lock.unlock() }
        if let space { return space }
        let font = layout.font
        let above = -font.descender + (text.fontSize / 8).rounded(.up)
        let result = (above, above + Double(font.ascender - font.capHeight),
                      RenderLineMetrics.leading(of: text, font: font).rounded(.up))
        space = result
        return result
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [RenderText: RenderTextMeasures] = [:]

    /// The height of the capital letters of the font of `text`.
    nonisolated public static func capHeight(of text: RenderText) -> Double { NativeMacRenderer.capHeight(of: text) }

    /// The height of the line of a text field (see `NativeMacRenderer.fieldLineHeight(of:isIdeal:)`).
    nonisolated public static func fieldLineHeight(of text: RenderText, isIdeal: Bool = false) -> Double {
        NativeMacRenderer.fieldLineHeight(of: text, isIdeal: isIdeal)
    }

    public static func of(_ text: RenderText) -> RenderTextMeasures {
        var key = text
        key.color = .black
        cacheLock.lock()
        if let known = cache[key] {
            cacheLock.unlock()
            return known
        }
        cacheLock.unlock()
        let made = RenderTextMeasures(key)
        cacheLock.lock()
        if cache.count >= 8192 { cache.removeAll(keepingCapacity: true) }
        cache[key] = made
        cacheLock.unlock()
        return made
    }
}

extension NativeMacRenderer {
    /// The size `text` takes when broken at `width`, or on one line when `width` is nil, with the lines `height` has
    /// room for, as it is drawn.
    nonisolated public static func size(of text: RenderText, width: Double?, height: Double? = nil) -> CGSize {
        let size = RenderTextMeasures.of(text).measure(width: width, height: height).size
        return CGSize(width: ceil(size.width), height: size.height)
    }

    /// The space `text` wants to what is above and below it, by the metrics of its font: to other views, and to a
    /// text above it.
    nonisolated public static func spacing(of text: RenderText) -> (above: Double, below: Double, leading: Double) {
        RenderTextMeasures.of(text).spacing
    }

    /// The height of the capital letters of the font of `text`.
    nonisolated public static func capHeight(of text: RenderText) -> Double {
        RenderTextLayout.font(for: text).capHeight
    }

    /// The height AppKit gives to the line of a text field: that of `NSLayoutManager`, which rounds each part of the font.
    ///
    /// - Parameter isIdeal: Whether it is for a field that takes the size it likes, which is that of its letters.
    nonisolated public static func fieldLineHeight(of text: RenderText, isIdeal: Bool = false) -> Double {
        if isIdeal {
            var letters = text
            letters.string = "Ag"
            // The space that a text style has below its letters counts only in the large ones.
            if letters.fontSize <= 21 { letters.style = nil }
            return size(of: letters, width: nil).height.rounded()
        }
        let font = RenderTextLayout.font(for: text)
        // The parts of a text style add up to a whole height.
        let leading = RenderLineMetrics.leading(of: text, font: font)
        if leading != 0 { return (font.ascender - font.descender + leading).rounded() }
        return Double(font.ascender.rounded() + (-font.descender).rounded() + font.leading.rounded())
    }

    /// How far below its top the first and the last baselines of `text` are, broken at `width`.
    nonisolated public static func baselines(of text: RenderText, width: Double?) -> (first: Double, last: Double) {
        RenderTextMeasures.of(text).measure(width: width).baselines
    }

    /// How `text` is set to fit `width` and `height`, with its minimum scale factor and tightening.
    nonisolated public static func fit(of text: RenderText, width: Double, height: Double? = nil) -> RenderTextFit {
        RenderTextLayout.fitted(text, width: width, height: height).1
    }
}
#endif
