#if os(macOS)
import AppKit

/// How large a system symbol is, and where in it something is drawn.
public struct RenderSymbolMetrics: Sendable {
    /// The size of its image, with the space it keeps around.
    public let size: CGSize
    /// How far below the top of the image the line that letters next to it stand on is.
    public let baseline: Double
    /// Where the outline is in the image.
    public let ink: CGRect
    /// The room the outline takes by itself, in whole pixels, and how far below its top the baseline is.
    public let box: CGSize
    public let boxBaseline: Double
}

extension RenderSymbolScale {
    var native: NSImage.SymbolScale {
        switch self {
        case .small: .small
        case .medium: .medium
        case .large: .large
        }
    }
}

/// The coverage of a symbol drawn large, from which it is drawn at any size and at any fraction of a pixel.
final class SymbolModel {
    struct Key: Hashable {
        let name: String
        let weight: Double
        var scale = RenderSymbolScale.medium
        let variableValue: Double?
        /// The colors of a symbol that has its own; a symbol of one color is kept as a mask.
        let colors: RenderSymbolMode
        /// The color of the layers that have none.
        let tint: RenderColor?
        let isDark: Bool
    }

    private struct Level {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    /// The model at its size, at half of it and so on.
    private let levels: [Level]
    private let channels: Int
    /// The outline in the pixels of the first level.
    private let outline: CGRect
    /// The size of the outline of a symbol of one point.
    let size: CGSize

    private nonisolated static let lock = NSLock()
    /// The models there are, and the symbols without one.
    private nonisolated static let models = DrawingCache<Key, SymbolModel?>(limit: 16 << 20)

    nonisolated static func model(for key: Key) -> SymbolModel? {
        lock.lock()
        defer { lock.unlock() }
        if let known = models[key] { return known }
        // What an app draws before it runs would otherwise keep its images for as long as it is open.
        let model = autoreleasepool {
            symbolBox(key, pointSize: 400, extra: spare).flatMap { box in
                // The box is in whole pixels: the outline ends somewhere in the last one.
                SymbolModel(key, pointSize: 200, size: CGSize(width: (box.width - 0.5) / 400, height: (box.height - 0.5) / 400), halvings: 2)
            }
        }
        models.keep(model, for: key, cost: model.map { $0.levels.reduce(0) { $0 + $1.pixels.count } } ?? 0)
        return model
    }

    /// How many pixels taller than it is a large symbol is drawn, all of which its outline takes.
    ///
    /// The system keeps for good the image of a symbol that is drawn at its very size, up to a megabyte for these.
    private nonisolated static let spare = 1

    /// A model for an outline of `pixels`, larger than the ones that are kept.
    func enlarged(_ key: Key, for pixels: CGSize) -> SymbolModel? {
        let pointSize = (4 * max(pixels.width / size.width, pixels.height / size.height)).rounded()
        guard pointSize <= 3000 else { return nil }
        return autoreleasepool { SymbolModel(key, pointSize: pointSize, size: size, halvings: 0) }
    }

    private nonisolated init?(_ key: Key, pointSize: Double, size: CGSize, halvings: Int) {
        guard let image = Self.image(key, pointSize: pointSize),
              let box = Self.symbolBox(key, pointSize: pointSize, extra: Self.spare) else { return nil }
        let width = Int(image.size.width.rounded(.up)), height = Int(image.size.height.rounded(.up)) + Self.spare
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { Self.draw(image, in: $0, width: width, height: height, isColored: true, isDark: key.isDark) }
        // A symbol without colors of its own, which comes in solid black, takes the one given.
        let isMask = key.colors == .monochrome || key.colors == .multicolor && Self.isSolidBlack(pixels)
        channels = isMask ? 1 : 4
        if isMask {
            pixels = (0..<width * height).map { pixels[$0 * 4 + 3] }
        } else if key.colors == .multicolor, let tint = key.tint {
            Self.tint(&pixels, tint)
        }
        self.size = size
        let spare = Double(Self.spare), tall = size.height * pointSize * (box.height + spare) / box.height
        outline = CGRect(x: box.minX, y: box.maxY + spare - tall, width: size.width * pointSize, height: tall)
        var levels = [Level(width: width, height: height, pixels: pixels)]
        for _ in 0..<halvings { levels.append(Self.half(levels[levels.count - 1], channels: channels)) }
        self.levels = levels
    }

    private nonisolated static func isSolidBlack(_ pixels: [UInt8]) -> Bool {
        var most: UInt8 = 0
        for place in stride(from: 0, to: pixels.count, by: 4) where pixels[place + 3] > 0 {
            guard pixels[place] == 0, pixels[place + 1] == 0, pixels[place + 2] == 0 else { return false }
            most = max(most, pixels[place + 3])
        }
        return most == 255
    }

    /// Gives `color` to what is black, which are the layers without a color of their own.
    private nonisolated static func tint(_ pixels: inout [UInt8], _ color: RenderColor) {
        func part(_ value: Double) -> Int { Int((min(1, max(0, value * color.alpha)) * 255).rounded()) }
        let (r, g, b, a) = (part(color.red), part(color.green), part(color.blue), part(1))
        for place in stride(from: 0, to: pixels.count, by: 4) where pixels[place + 3] > 0 {
            let cover = Int(pixels[place + 3])
            guard Int(max(pixels[place], pixels[place + 1], pixels[place + 2])) * 8 < cover else { continue }
            pixels[place] = UInt8(r * cover / 255)
            pixels[place + 1] = UInt8(g * cover / 255)
            pixels[place + 2] = UInt8(b * cover / 255)
            pixels[place + 3] = UInt8(a * cover / 255)
        }
    }

    private nonisolated static func image(_ key: Key, pointSize: Double) -> NSImage? {
        var configuration = NSImage.SymbolConfiguration(
            pointSize: pointSize, weight: RenderTextLayout.nsWeight(key.weight), scale: key.scale.native)
        func color(_ color: RenderColor) -> NSColor { NSColor(cgColor: color.cgColor) ?? .black }
        let tint = key.tint ?? .black
        switch key.colors {
        case .monochrome: break
        case .hierarchical: configuration = configuration.applying(.init(hierarchicalColor: color(tint)))
        case let .palette(colors): configuration = configuration.applying(.init(paletteColors: (colors.isEmpty ? [tint] : colors).map(color)))
        case .multicolor: configuration = configuration.applying(.preferringMulticolor())
        }
        let symbol = key.variableValue.map { NSImage(systemSymbolName: key.name, variableValue: $0, accessibilityDescription: nil) }
            ?? NSImage(systemSymbolName: key.name, accessibilityDescription: nil)
        return symbol?.withSymbolConfiguration(configuration)
    }

    private nonisolated static func draw(_ image: NSImage, in bytes: UnsafeMutableRawBufferPointer, width: Int, height: Int, isColored: Bool,
                                         isDark: Bool) {
        guard let context = CGContext(
            data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * (isColored ? 4 : 1),
            space: isColored ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray(),
            bitmapInfo: (isColored ? CGImageAlphaInfo.premultipliedLast : .alphaOnly).rawValue) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        if let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua) {
            appearance.performAsCurrentDrawingAppearance { image.draw(in: whole) }
        } else {
            image.draw(in: whole)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The whole pixels the outline of a symbol takes in its image, from the top left corner. It is drawn `extra` pixels taller.
    nonisolated static func symbolBox(_ key: Key, pointSize: Double, extra: Int = 0) -> CGRect? {
        let plain = Key(name: key.name, weight: key.weight, scale: key.scale, variableValue: nil, colors: .monochrome, tint: nil, isDark: false)
        guard let image = image(plain, pointSize: pointSize) else { return nil }
        let width = Int(image.size.width.rounded(.up)), height = Int(image.size.height.rounded(.up)) + extra
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        // A context with only opacity gets the box of the outline, filled, instead of the outline.
        pixels.withUnsafeMutableBytes { draw(image, in: $0, width: width, height: height, isColored: false, isDark: false) }
        return pixels.withUnsafeBufferPointer { pixels in
            func isInk(_ x: Int, _ y: Int) -> Bool { pixels[y * width + x] > 127 }
            guard let first = pixels.firstIndex(where: { $0 > 127 }), let last = pixels.lastIndex(where: { $0 > 127 }) else { return nil }
            var (left, right) = (first % width, last % width)
            for y in first / width...last / width {
                if let sooner = (0..<left).first(where: { isInk($0, y) }) { left = sooner }
                if let later = (right + 1..<max(right + 1, width)).last(where: { isInk($0, y) }) { right = later }
            }
            return CGRect(x: left, y: first / width, width: right + 1 - left, height: max(1, last / width + 1 - first / width - extra))
        }
    }

    private nonisolated static func half(_ level: Level, channels: Int) -> Level {
        let width = (level.width + 1) / 2, height = (level.height + 1) / 2
        var pixels = [UInt8](repeating: 0, count: width * height * channels)
        level.pixels.withUnsafeBufferPointer { from in
            pixels.withUnsafeMutableBufferPointer { to in
                for y in 0..<height {
                    for x in 0..<width {
                        for channel in 0..<channels {
                            var sum = 2
                            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] where 2 * x + dx < level.width && 2 * y + dy < level.height {
                                sum += Int(from[((2 * y + dy) * level.width + 2 * x + dx) * channels + channel])
                            }
                            to[(y * width + x) * channels + channel] = UInt8(sum / 4)
                        }
                    }
                }
            }
        }
        return Level(width: width, height: height, pixels: pixels)
    }

    /// The symbol with its outline in `ink`, in pixels from the top left corner of an image of `width` by `height`.
    ///
    /// How much of each pixel is covered is told from all the pixels of the model that fall on it.
    func image(ink: CGRect, width: Int, height: Int, tint: RenderColor) -> CGImage? {
        var (level, outline) = (levels[0], outline)
        for next in levels.dropFirst() {
            guard min(outline.width / ink.width, outline.height / ink.height) >= 8 else { break }
            level = next
            outline = CGRect(x: outline.minX / 2, y: outline.minY / 2, width: outline.width / 2, height: outline.height / 2)
        }
        let columns = Self.spans(count: width, step: outline.width / ink.width, start: outline.minX - ink.minX * outline.width / ink.width,
                                 limit: level.width)
        let rows = Self.spans(count: height, step: outline.height / ink.height, start: outline.minY - ink.minY * outline.height / ink.height,
                              limit: level.height)
        var result = [UInt8](repeating: 0, count: width * height * 4)
        var line = [Float](repeating: 0, count: width * channels)
        let color = [tint.red * tint.alpha, tint.green * tint.alpha, tint.blue * tint.alpha, tint.alpha].map { Float(max(0, min(1, $0))) }
        level.pixels.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                for index in line.indices { line[index] = 0 }
                for (offset, rowWeight) in rows[y].weights.enumerated() {
                    let row = (rows[y].first + offset) * level.width
                    for x in 0..<width {
                        for channel in 0..<channels {
                            var sum: Float = 0
                            var place = (row + columns[x].first) * channels + channel
                            for weight in columns[x].weights {
                                sum += weight * Float(pixels[place])
                                place += channels
                            }
                            line[x * channels + channel] += rowWeight * sum
                        }
                    }
                }
                for x in 0..<width {
                    for channel in 0..<4 {
                        let value = channels == 4 ? line[x * 4 + channel] : line[x] * color[channel]
                        result[(y * width + x) * 4 + channel] = UInt8(max(0, min(255, value.rounded())))
                    }
                }
            }
        }
        return Self.image(result, width: width, height: height)
    }

    private static func image(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The symbol turned or slanted: `corner` is where the top left corner of its outline goes in an image of `width` by
    /// `height` pixels, and `across` and `down` go from there to the ones next to it.
    func image(corner: CGPoint, across: CGVector, down: CGVector, width: Int, height: Int, tint: RenderColor) -> CGImage? {
        let area = across.dx * down.dy - across.dy * down.dx
        guard area != 0 else { return nil }
        let long = CGSize(width: hypot(across.dx, across.dy), height: hypot(down.dx, down.dy))
        var (level, outline) = (levels[0], outline)
        for next in levels.dropFirst() {
            guard min(outline.width / long.width, outline.height / long.height) >= 8 else { break }
            level = next
            outline = CGRect(x: outline.minX / 2, y: outline.minY / 2, width: outline.width / 2, height: outline.height / 2)
        }
        // How far a step of a pixel, or a part of one, goes in the model.
        let parts = 4, part = 1 / Double(parts)
        let right = CGVector(dx: down.dy / area * outline.width, dy: -across.dy / area * outline.height)
        let below = CGVector(dx: -down.dx / area * outline.width, dy: across.dx / area * outline.height)
        let start = CGPoint(x: outline.minX - corner.x * right.dx - corner.y * below.dx,
                            y: outline.minY - corner.x * right.dy - corner.y * below.dy)
        let color = [tint.red * tint.alpha, tint.green * tint.alpha, tint.blue * tint.alpha, tint.alpha].map { max(0, min(1, $0)) }
        var result = [UInt8](repeating: 0, count: width * height * 4)
        level.pixels.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                for x in 0..<width {
                    var sums = (0, 0, 0, 0)
                    for row in 0..<parts {
                        for column in 0..<parts {
                            let (u, v) = (Double(x) + (Double(column) + 0.5) * part, Double(y) + (Double(row) + 0.5) * part)
                            let (px, py) = (start.x + u * right.dx + v * below.dx, start.y + u * right.dy + v * below.dy)
                            guard px >= 0, py >= 0, px < Double(level.width), py < Double(level.height) else { continue }
                            let place = (Int(py) * level.width + Int(px)) * channels
                            if channels == 1 { sums.3 += Int(pixels[place]) } else {
                                sums.0 += Int(pixels[place]); sums.1 += Int(pixels[place + 1])
                                sums.2 += Int(pixels[place + 2]); sums.3 += Int(pixels[place + 3])
                            }
                        }
                    }
                    guard sums.3 > 0 else { continue }
                    let place = (y * width + x) * 4, all = parts * parts
                    if channels == 1 {
                        for channel in 0..<4 { result[place + channel] = UInt8((Double(sums.3) / Double(all) * color[channel]).rounded()) }
                    } else {
                        result[place] = UInt8(sums.0 / all); result[place + 1] = UInt8(sums.1 / all)
                        result[place + 2] = UInt8(sums.2 / all); result[place + 3] = UInt8(sums.3 / all)
                    }
                }
            }
        }
        return Self.image(result, width: width, height: height)
    }

    /// Which pixels of the model fall on each of `count` pixels, and how much of these each one covers.
    private static func spans(count: Int, step: Double, start: Double, limit: Int) -> [(first: Int, weights: [Float])] {
        (0..<count).map { index in
            let from = max(0, start + Double(index) * step), to = min(Double(limit), start + Double(index + 1) * step)
            guard to > from else { return (0, []) }
            let first = Int(from), last = min(limit - 1, Int(to.rounded(.up)) - 1)
            return (first, (first...last).map { Float((min(to, Double($0 + 1)) - max(from, Double($0))) / step) })
        }
    }

    /// Whether the model has enough detail for an outline of that size in pixels.
    func suffices(_ size: CGSize) -> Bool { min(outline.width / size.width, outline.height / size.height) >= 3 }
}

extension NativeMacRenderer {
    private struct MetricsKey: Hashable {
        let name: String
        let pointSize: Double
        let weight: Double
        let imageScale: RenderSymbolScale
        let scale: Double
    }

    private nonisolated static let metricsLock = NSLock()
    private nonisolated(unsafe) static var metrics: [MetricsKey: RenderSymbolMetrics?] = [:]

    /// The sizes of a system symbol on a screen of `scale` pixels per point, or `nil` when there is no such symbol.
    nonisolated public static func symbolMetrics(named name: String, pointSize: Double, weight: Double = 400,
                                                 imageScale: RenderSymbolScale = .medium, scale: Double = 1) -> RenderSymbolMetrics? {
        let key = MetricsKey(name: name, pointSize: pointSize, weight: weight, imageScale: imageScale, scale: scale)
        metricsLock.lock()
        defer { metricsLock.unlock() }
        if let known = metrics[key] { return known }
        if metrics.count >= 1024 { metrics.removeAll(keepingCapacity: true) }
        let found = autoreleasepool { measured(key) }
        metrics[key] = .some(found)
        return found
    }

    private nonisolated static func measured(_ key: MetricsKey) -> RenderSymbolMetrics? {
        // A symbol so many times larger takes as many points as this one takes pixels.
        let inPixels = key.pointSize * key.scale, scale = key.scale
        let model = SymbolModel.Key(name: key.name, weight: key.weight, scale: key.imageScale, variableValue: nil, colors: .monochrome,
                                    tint: nil, isDark: false)
        guard inPixels > 0, let image = NSImage(systemSymbolName: key.name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: inPixels, weight: RenderTextLayout.nsWeight(key.weight), scale: key.imageScale.native)),
              let outline = SymbolModel.model(for: model)?.size, let box = SymbolModel.symbolBox(model, pointSize: inPixels) else { return nil }
        let height = image.size.height, baseline = height - image.alignmentRect.minY
        return RenderSymbolMetrics(
            size: CGSize(width: image.alignmentRect.width / scale, height: height / scale), baseline: baseline / scale,
            ink: CGRect(x: (box.minX - image.alignmentRect.minX) / scale, y: box.minY / scale, width: outline.width * key.pointSize, height: outline.height * key.pointSize),
            box: CGSize(width: box.width / scale, height: box.height / scale), boxBaseline: (baseline - box.minY) / scale)
    }
}
#endif
