#if os(Windows)
import AtomicGraphics
import AtomicText
import Foundation

/// Texts set with DirectWrite as `RenderTextLayout` sets them with Core Text on the Mac: the same heights of lines, limits
/// and ellipsis. Only the letters are those of the fonts there are.
final class WindowsTextLayout: @unchecked Sendable {
    /// The metrics of a font: of the system font of the Mac for the one that stands in for it, so that texts are as tall.
    struct Metrics: Equatable {
        var ascender, descender, capHeight, xHeight: Double
        var leading = 0.0
        var isSystem = true
    }

    /// The height of the lines.
    struct LineMetrics: Equatable {
        var ascent, descent, pitch: Double
        var room = 0.0
    }

    struct InlineImage {
        var location: Int
        var run: RenderTextRun
        var image: RenderImage
        var size: RenderPoint
        /// How much of it hangs under the letters.
        var drop: Double
    }

    let text: RenderText
    let native: DWTextLayout
    let metrics: LineMetrics
    let images: [InlineImage]
    /// How many lines are shown.
    private(set) var lineCount: Int
    /// The width of the longest line, with the spaces at its end.
    private(set) var widest: Double
    private(set) var isTruncated = false
    /// Where the text goes in the box it was asked for: a line cut by its start or its middle is set by itself.
    private(set) var height: Double

    private init(_ text: RenderText, width: Double?) {
        self.text = text
        let font = Self.font(for: text)
        native = DWTextLayout(text.string, font: font, width: width.map { max(1, $0) + 0.1 }, alignment: Self.alignment(of: text))
            ?? DWTextLayout("", font: DWTextFont(family: "Segoe UI", size: 13))!
        if let language = text.language, !language.isEmpty {
            native.setLocale(language, from: 0, length: native.length)
        }
        var lines = text
        if let size = text.lineFontSize { lines.fontSize = size }
        var all = Self.lineMetrics(of: lines)
        var images: [InlineImage] = []
        for run in text.runs {
            let start = min(max(0, run.location), native.length), length = min(max(0, run.length), native.length - start)
            guard length > 0 else { continue }
            var part = Self.part(run, of: text)
            native.set(Self.font(for: part), from: start, length: length)
            if let size = run.lineFontSize { part.fontSize = size }
            var own = Self.lineMetrics(of: part)
            if let offset = run.baselineOffset {
                if offset > 0 { own.ascent += offset; own.pitch += offset } else { own.descent -= offset; own.pitch -= offset }
            }
            if let image = Self.inline(run, weight: part.weight ?? (part.isBold ? 700 : 400), color: run.color ?? text.color, at: start) {
                native.setObject(at: start, width: image.size.x, height: image.size.y, baseline: image.size.y - image.drop)
                images.append(image)
                own = LineMetrics(ascent: image.size.y - image.drop, descent: image.drop, pitch: image.size.y + max(0, text.lineSpacing))
            }
            all = all.union(own)
        }
        self.images = images
        metrics = all
        native.setLines(pitch: all.pitch, baseline: all.ascent)
        let size = native.size
        lineCount = max(1, size.lines)
        widest = size.width
        height = Self.height(of: lineCount, all)
    }

    static func height(of lines: Int, _ metrics: LineMetrics) -> Double {
        metrics.ascent + metrics.pitch * Double(max(0, lines - 1)) + metrics.descent
    }
    func baseline(of line: Int) -> Double { metrics.ascent + metrics.pitch * Double(line) }

    /// The text broken at `width`, with no more lines than its limits and `limit` let.
    static func make(_ text: RenderText, width: Double?, limit: Int? = nil) -> WindowsTextLayout {
        let whole = WindowsTextLayout(text, width: width)
        var kept = max(1, min(whole.lineCount, text.lineLimit ?? .max, limit ?? .max))
        if let height = text.maxHeight { kept = min(kept, whole.count(in: height)) }
        guard kept < whole.lineCount || (kept == 1 && whole.widest > (width ?? .infinity) + 0.5) else { return whole }
        let room = width ?? .infinity
        var shown = whole
        if kept == 1 {
            // It is filled up to its end, not up to the last word that has room.
            var line = text
            let first = text.string.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if first.count > 1 {
                line.string = String(first[0])
                if !first[1].isEmpty { line.string += "\u{2026}" }
            }
            if text.truncation == .tail || text.runs.contains(where: { $0.image != nil }) {
                shown = WindowsTextLayout(line, width: nil)
                if room.isFinite { shown.native.truncate(width: room + 0.1, height: shown.metrics.pitch * 1.3) }
            } else {
                shown = shortened(line, to: room)
                if room.isFinite { shown.native.setWidth(room + 0.1) }
            }
        } else {
            whole.native.truncate(width: room + 0.1, height: whole.metrics.pitch * (Double(kept) + 0.3))
        }
        shown.isTruncated = true
        shown.lineCount = kept
        shown.widest = min(shown.widest, room)
        shown.height = height(of: kept, shown.metrics)
        // After it there is only what its letters take.
        if kept > 1 || text.lineLimit != 1 { shown.height -= shown.metrics.room }
        return shown
    }

    /// How many lines have room in `height`: at least one.
    func count(in height: Double) -> Int {
        max(1, min(lineCount, Int(((height + 0.01 - metrics.ascent - metrics.descent) / max(metrics.pitch, 0.01)).rounded(.down)) + 1))
    }

    /// A line without its start or its middle.
    private static func shortened(_ text: RenderText, to width: Double) -> WindowsTextLayout {
        let characters = Array(text.string)
        func cut(_ kept: Int) -> WindowsTextLayout {
            var short = text
            short.runs = []
            let head = text.truncation == .head ? 0 : (kept + 1) / 2
            short.string = String(characters[..<head]) + "\u{2026}" + String(characters[(characters.count - (kept - head))...])
            return WindowsTextLayout(short, width: nil)
        }
        var fits = 0, passes = characters.count
        while passes - fits > 1 {
            let middle = (fits + passes) / 2
            if cut(middle).widest <= width { fits = middle } else { passes = middle }
        }
        return cut(fits)
    }

    // MARK: - Fonts

    private static func alignment(of text: RenderText) -> DWTextLayout.Alignment {
        switch text.alignment { case .leading: .leading; case .center: .center; case .trailing: .trailing }
    }

    /// A part of `text` as a text of its own.
    static func part(_ run: RenderTextRun, of text: RenderText) -> RenderText {
        var part = text
        part.runs = []
        if let name = run.fontName { part.fontName = name }
        if let size = run.fontSize { (part.fontSize, part.style) = (size, run.style) }
        if let design = run.design { part.design = design }
        if let digits = run.monospacedDigit { part.monospacedDigit = digits }
        if let weight = run.weight { part.weight = weight }
        if let italic = run.isItalic { part.isItalic = italic }
        if let width = run.width { part.width = width }
        if let kerning = run.kerning { part.kerning = kerning }
        if let underlined = run.isUnderlined { part.isUnderlined = underlined }
        if let struck = run.isStrikethrough { part.isStrikethrough = struck }
        return part
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var installed: [String: Bool] = [:]
    static func isInstalled(_ family: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let known = installed[family] { return known }
        let found = DWTextFont.isInstalled(family)
        installed[family] = found
        return found
    }

    private static let systemTextFamily: String = isInstalled("Segoe UI Variable Text") ? "Segoe UI Variable Text" : "Segoe UI"
    private static let systemDisplayFamily: String = isInstalled("Segoe UI Variable Display") ? "Segoe UI Variable Display" : "Segoe UI"
    private static let systemMonoFamily: String = isInstalled("Cascadia Mono") ? "Cascadia Mono" : (isInstalled("Consolas") ? "Consolas" : "Segoe UI")
    private static let systemSerifFamily: String = isInstalled("Georgia") ? "Georgia" : (isInstalled("Times New Roman") ? "Times New Roman" : "Segoe UI")

    /// The family of `text`, and whether it stands in for a font of the system.
    static func family(of text: RenderText) -> (name: String, isSystem: Bool) {
        if let name = text.fontName, !["Segoe UI Variable", "Menlo", "Times New Roman"].contains(name), isInstalled(name) { return (name, false) }
        switch text.design {
        case .monospaced: return (systemMonoFamily, true)
        case .serif: return (systemSerifFamily, true)
        case .default, .rounded:
            return (text.fontSize < 20 ? systemTextFamily : systemDisplayFamily, true)
        }
    }

    static func font(for text: RenderText) -> DWTextFont {
        var font = DWTextFont(family: family(of: text).name, size: text.fontSize, weight: text.weight ?? (text.isBold ? 700 : 400))
        font.isItalic = text.isItalic
        font.stretch = max(1, min(9, 5 + Int((text.width * 10).rounded())))
        font.kerning = text.kerning
        font.hasEvenDigits = text.monospacedDigit
        font.hasLowercaseSmallCaps = text.lowercaseSmallCaps
        font.hasUppercaseSmallCaps = text.uppercaseSmallCaps
        font.isUnderlined = text.isUnderlined
        font.isStruck = text.isStrikethrough
        return font
    }

    static func metrics(of text: RenderText) -> Metrics {
        let family = family(of: text), size = text.fontSize
        if family.isSystem {
            return Metrics(ascender: 0.96677 * size, descender: 0.24121 * size, capHeight: 0.70459 * size, xHeight: 0.52539 * size)
        }
        let found = font(for: text).metrics
        return Metrics(ascender: found.ascent, descender: found.descent, capHeight: found.capHeight, xHeight: found.xHeight,
                       leading: found.lineGap, isSystem: false)
    }

    /// The heights the Mac gives to the lines of a text (see `RenderLineMetrics`).
    static func lineMetrics(of text: RenderText) -> LineMetrics {
        let font = metrics(of: text), up = font.ascender, down = font.descender
        var result = LineMetrics(ascent: up.rounded(), descent: font.isSystem && text.fontSize <= 21 ? down.rounded(.up) : down.rounded(), pitch: 0)
        result.pitch = result.ascent + result.descent + max(0, text.lineSpacing)
        if font.isSystem, let style = text.style, set(style).size == text.fontSize {
            var leading = leading(of: text, font: font)
            if text.lineSpacing > leading { leading = text.lineSpacing } else if text.lineSpacing < 0 { leading = max(0, leading + text.lineSpacing) }
            result.pitch = up + down + leading
            result.descent = text.fontSize > 21 ? up + down - result.ascent : max(result.descent, up + down - result.ascent)
            result.room = result.descent - (up + down - result.ascent)
        }
        return result
    }

    static func leading(of text: RenderText, font: Metrics) -> Double {
        guard let style = text.style, set(style).size == text.fontSize else { return 0 }
        let leading = set(style).height - font.ascender - font.descender
        return switch text.leading {
        case .standard: leading
        case .tight: leading - 2
        case .loose: style == .subheadline || style == .footnote ? leading : leading + 2
        }
    }

    private static func set(_ style: RenderText.Style) -> (size: Double, height: Double) {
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

    private static func inline(_ run: RenderTextRun, weight: Double, color: RenderColor, at location: Int) -> InlineImage? {
        guard let given = run.image else { return nil }
        if case let .systemSymbol(name, pointSize, _, mode) = given.source {
            guard let metrics = WindowsSymbols.metrics(named: name, pointSize: pointSize) else { return nil }
            let image = RenderImage(source: .systemSymbol(name, pointSize: pointSize, tint: color, mode: mode), symbolWeight: weight)
            return InlineImage(location: location, run: run, image: image, size: RenderPoint(x: metrics.width, y: metrics.height),
                               drop: metrics.height - metrics.baseline)
        }
        // One of an asset catalog has the size of its smallest scale, in points.
        let natural: (width: Double, height: Double)
        if case let .named(name, bundle) = given.source, let size = AssetCatalogs.imageSize(named: name, bundle: bundle) {
            natural = size
        } else {
            guard let found = WindowsImages.image(for: given.source) else { return nil }
            natural = (Double(found.width), Double(found.height))
        }
        return InlineImage(location: location, run: run, image: RenderImage(source: given.source),
                           size: RenderPoint(x: given.width ?? natural.width, y: given.height ?? natural.height), drop: 0)
    }

    // MARK: - Fitting

    private func overflows(_ text: RenderText, width: Double?, height: Double?) -> Bool {
        if let limit = text.lineLimit, lineCount > max(1, limit) { return true }
        // A word alone does not break.
        if let width, widest > width + 0.5, text.lineLimit == 1 { return true }
        guard let height else { return false }
        return self.height > height + 0.01
    }

    /// `text` with closer or smaller letters, for it to have room.
    static func fitted(_ text: RenderText, width: Double?, height: Double? = nil) -> RenderText {
        guard text.minimumScaleFactor < 1 || text.allowsTightening else { return text }
        let height = height ?? text.maxHeight
        func fits(_ trial: RenderText) -> Bool { !WindowsTextLayout(trial, width: width).overflows(trial, width: width, height: height) }
        if fits(text) { return text }
        var trial = text
        if text.allowsTightening, width != nil {
            for step in 1...10 {
                trial.kerning = text.kerning - text.fontSize * 0.005 * Double(step)
                if fits(trial) { return trial }
            }
        }
        func scaled(_ scale: Double) -> RenderText {
            var result = trial
            result.fontSize = text.fontSize * scale
            result.lineFontSize = text.lineFontSize.map { $0 * scale }
            result.style = nil
            for index in result.runs.indices {
                result.runs[index].fontSize = result.runs[index].fontSize.map { $0 * scale }
                result.runs[index].style = nil
            }
            return result
        }
        let least = max(0.01, min(1, text.minimumScaleFactor))
        guard least < 1, fits(scaled(least)) else { return least < 1 ? scaled(least) : trial }
        var (low, high) = (least, 1.0)
        while high - low > 0.01 {
            let middle = (low + high) / 2
            if fits(scaled(middle)) { low = middle } else { high = middle }
        }
        return scaled(low)
    }

    // MARK: - Drawing

    private struct Key: Hashable {
        let text: RenderText
        let width, height: Int
    }
    nonisolated(unsafe) private static var cache = BoundedTextLayoutCache<Key, WindowsTextLayout>(limit: 4096)

    /// `text` as it is drawn in a rectangle of that size (see `RenderTextLayout.placed`).
    static func placed(_ text: RenderText, width: Double, height: Double) -> WindowsTextLayout {
        let key = Key(text: text, width: Int((min(width, 1e6) * 8).rounded()), height: Int((min(height, 1e6) * 4).rounded()))
        lock.lock()
        let known = cache.value(for: key)
        lock.unlock()
        if let known { return known }
        let made: WindowsTextLayout
        if text.minimumScaleFactor < 1 || text.allowsTightening {
            made = make(fitted(text, width: width), width: width)
        } else if height < text.fontSize * 1.5, text.lineLimit != 1, text.maxHeight == nil {
            let natural = make(text, width: nil)
            natural.native.setWidth(max(width, natural.widest) + 0.1)
            made = natural
        } else {
            made = make(text, width: width)
        }
        lock.lock()
        cache.insert(made, for: key)
        lock.unlock()
        return made
    }

    /// Where `text` draws when it is set in `rect`.
    static func extent(of text: RenderText, in rect: RenderRect) -> RenderRect {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return rect }
        let layout = placed(text, width: rect.width, height: rect.height), more = 2 + text.fontSize * 0.25
        return RenderRect(x: rect.x - more, y: rect.y - more, width: max(rect.width, layout.widest) + 2 * more, height: max(rect.height, layout.height) + 2 * more)
    }
}

private extension WindowsTextLayout.LineMetrics {
    func union(_ other: Self) -> Self {
        var all = self
        all.ascent = max(ascent, other.ascent)
        all.descent = max(descent, other.descent)
        all.pitch = all.ascent + max(pitch - ascent, other.pitch - other.ascent)
        return all
    }
}

/// What a text measures, kept while it is on screen: the same API as on the Mac, measured as `WindowsRenderer` draws.
public final class RenderTextMeasures: @unchecked Sendable {
    public struct Measure: Sendable {
        public var width, height: Double
        /// The room the text takes.
        public var size: AtomicGraphics.CGSize { AtomicGraphics.CGSize(width: width, height: height) }
        /// How far below the top the first and the last lines of letters stand.
        public var baselines: (first: Double, last: Double)
        var widest: Double
        var lines: Int
        var line: WindowsTextLayout.LineMetrics
    }
    private struct Limit: Hashable { var width: Double?; var lines: Int?; var height: Double? }

    private let text: RenderText
    private let natural: Measure
    private let isWhole: Bool
    private var known: [Limit: Measure] = [:]
    private let lock = NSLock()

    private init(_ text: RenderText) {
        self.text = text
        natural = Self.measure(text, Limit())
        isWhole = text.lineLimit == nil || !text.string.contains(where: \.isNewline)
    }

    private static func measure(_ text: RenderText, _ limit: Limit) -> Measure {
        guard !text.string.isEmpty else {
            // A text of nothing is as tall whatever its font.
            return Measure(width: 0, height: 14, baselines: (11, 11), widest: 0, lines: 1, line: .init(ascent: 11, descent: 3, pitch: 14))
        }
        let layout = WindowsTextLayout.make(WindowsTextLayout.fitted(text, width: limit.width, height: limit.height), width: limit.width, limit: limit.lines)
        return Measure(width: min(layout.widest, limit.width ?? .infinity), height: layout.height,
                       baselines: (layout.baseline(of: 0), layout.baseline(of: layout.lineCount - 1)), widest: layout.widest,
                       lines: layout.lineCount, line: layout.metrics)
    }

    /// The text broken at `width`, or on one line without it, with the lines that `height` has room for: at least one.
    public func measure(width: Double?, height: Double? = nil) -> Measure {
        let whole = width.map { isWhole && natural.widest <= $0 ? natural : find(Limit(width: $0)) } ?? natural
        guard let height, height < whole.height - 0.01 else { return whole }
        if text.minimumScaleFactor < 1 || text.allowsTightening { return find(Limit(width: width, height: height)) }
        guard whole.lines > 1 else { return whole }
        let shown = Int(((height + 0.01 - whole.line.ascent - whole.line.descent) / max(whole.line.pitch, 0.01)).rounded(.down)) + 1
        return shown >= whole.lines ? whole : find(Limit(width: width, lines: max(1, shown)))
    }

    private func find(_ limit: Limit) -> Measure {
        lock.lock()
        defer { lock.unlock() }
        if let found = known[limit] { return found }
        let made = Self.measure(text, limit)
        if known.count >= 32 { known.removeAll(keepingCapacity: true) }
        known[limit] = made
        return made
    }

    /// The space the text wants to what is above and below it.
    public var spacing: (above: Double, below: Double, leading: Double) {
        let font = WindowsTextLayout.metrics(of: text)
        let above = font.descender + (text.fontSize / 8).rounded(.up)
        return (above, above + font.ascender - font.capHeight, WindowsTextLayout.leading(of: text, font: font).rounded(.up))
    }

    public static func capHeight(of text: RenderText) -> Double { WindowsTextLayout.metrics(of: text).capHeight }

    /// The height of the line of a text field (see `NativeMacRenderer.fieldLineHeight(of:isIdeal:)`).
    public static func fieldLineHeight(of text: RenderText, isIdeal: Bool = false) -> Double {
        if isIdeal {
            var letters = text
            letters.string = "Ag"
            if letters.fontSize <= 21 { letters.style = nil }
            return of(letters).measure(width: nil).height.rounded()
        }
        let font = WindowsTextLayout.metrics(of: text), leading = WindowsTextLayout.leading(of: text, font: font)
        if leading != 0 { return (font.ascender + font.descender + leading).rounded() }
        return font.ascender.rounded() + font.descender.rounded() + font.leading.rounded()
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [RenderText: RenderTextMeasures] = [:]

    public static func of(_ text: RenderText) -> RenderTextMeasures {
        // The color says nothing of the size.
        var text = text
        text.color = .black
        cacheLock.lock()
        let known = cache[text]
        cacheLock.unlock()
        if let known { return known }
        let made = RenderTextMeasures(text)
        cacheLock.lock()
        if cache.count >= 16384 { cache.removeAll(keepingCapacity: true) }
        cache[text] = made
        cacheLock.unlock()
        return made
    }
}

extension RenderTextLines {
    /// `text` set in `size`, as the renderer draws it in a rectangle that large.
    public static func of(_ text: RenderText, width: Double, height: Double) -> RenderTextLines {
        let layout = WindowsTextLayout.placed(text, width: width, height: height), units = Array(layout.text.string.utf16)
        // Each character, as people count them, is a letter.
        var starts: [(start: Int, length: Int)] = []
        var place = 0
        for character in layout.text.string {
            let length = character.utf16.count
            starts.append((place, length))
            place += length
        }
        var next = 0
        let lines = layout.native.lines.prefix(layout.lineCount).enumerated().map { number, shown -> Line in
            var line = Line()
            line.baseline = layout.baseline(of: number)
            (line.ascent, line.descent) = (layout.metrics.ascent, layout.metrics.descent)
            var last: RenderTextRun??
            while next < starts.count, starts[next].start < shown.location + shown.length {
                let (start, length) = starts[next]
                next += 1
                if units[start] == 10 || units[start] == 13 { continue }
                guard let area = layout.native.areas(from: start, length: length).first else { continue }
                let part = layout.text.runs.first { start >= $0.location && start < $0.location + $0.length }
                if last == nil || last! != part {
                    var run = Run()
                    (run.ascent, run.descent, run.part, run.isRightToLeft, run.x) = (line.ascent, line.descent, part, area.isRightToLeft, area.x)
                    line.runs.append(run)
                    last = .some(part)
                }
                line.runs[line.runs.count - 1].glyphs.append(Glyph(x: area.x, width: area.width, index: start))
            }
            for index in line.runs.indices {
                let glyphs = line.runs[index].glyphs
                line.runs[index].x = glyphs.map(\.x).min() ?? 0
                line.runs[index].width = (glyphs.map { $0.x + $0.width }.max() ?? 0) - line.runs[index].x
            }
            line.x = line.runs.map(\.x).min() ?? 0
            line.width = (line.runs.map { $0.x + $0.width }.max() ?? 0) - line.x
            return line
        }
        return RenderTextLines(text: layout.text, lines: Array(lines), isTruncated: layout.isTruncated, native: nil)
    }
}
#endif

/// A bounded cache that evicts the least-recently-used half of its entries when full,
/// avoiding full-cache flush latency spikes while keeping hot layouts warm.
struct BoundedTextLayoutCache<Key: Hashable, Value> {
    private var entries: [Key: (value: Value, stamp: UInt64)] = [:]
    private var clock: UInt64 = 0
    let limit: Int

    init(limit: Int = 4096) {
        self.limit = max(2, limit)
    }

    var count: Int { entries.count }

    mutating func value(for key: Key) -> Value? {
        guard let existing = entries[key] else { return nil }
        clock &+= 1
        entries[key] = (existing.value, clock)
        return existing.value
    }

    mutating func insert(_ value: Value, for key: Key) {
        clock &+= 1
        if entries[key] == nil, entries.count >= limit {
            let evictCount = max(1, entries.count / 2)
            let stamps = entries.values.map(\.stamp).sorted()
            let cutoff = stamps[evictCount - 1]
            entries = entries.filter { $0.value.stamp > cutoff }
        }
        entries[key] = (value, clock)
    }

    mutating func removeAll(keepingCapacity: Bool = true) {
        entries.removeAll(keepingCapacity: keepingCapacity)
    }
}
