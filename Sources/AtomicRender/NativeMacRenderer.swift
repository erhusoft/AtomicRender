#if os(macOS)
import AppKit
import CoreGraphics
import CoreText
import CoreImage
import ImageIO

/// Executes top-left, y-down drawing commands into a caller-owned native CGContext.
/// The caller establishes the CTM (including display scale); render preserves its graphics state.
@MainActor public struct NativeMacRenderer {
    public typealias ImageResolver = (RenderImage.Source) -> CGImage?
    private let imageResolver: ImageResolver?
    private let textColorResolver: (RenderColor) -> RenderColor
    private let shadowOffsetYSign: Double

    public init(imageResolver: ImageResolver? = nil,
                textColorResolver: @escaping (RenderColor) -> RenderColor = { $0 },
                shadowOffsetYSign: Double = -1) {
        self.imageResolver = imageResolver
        self.textColorResolver = textColorResolver
        // AppKit window captures use the opposite shadow offset convention to other CGContext targets.
        self.shadowOffsetYSign = shadowOffsetYSign
    }

    private enum Scope { case state, layer, blur }

    /// What an offscreen group does to its pixels before they are drawn back.
    private enum Filter {
        case blur(radius: Double)
        case colorMatrix(RenderColorMatrix)
    }

    /// A group being drawn apart: the context to return to, and where the result goes in its device pixels.
    private struct BlurFrame {
        let parent: CGContext
        let offscreen: CGContext
        let device: CGRect
        let filter: Filter
    }

    public func render(_ list: RenderDisplayList, in target: CGContext) throws {
        // Reject crossed/unclosed scopes before touching the destination.
        var validation: [Scope] = []
        for command in list.commands {
            switch command {
            case .save: validation.append(.state)
            case .beginLayer: validation.append(.layer)
            case .beginBlur, .beginColorMatrix: validation.append(.blur)
            case .restore: guard validation.popLast() == .state else { throw RenderError.unbalancedState }
            case .endLayer: guard validation.popLast() == .layer else { throw RenderError.unbalancedState }
            case .endBlur, .endColorMatrix: guard validation.popLast() == .blur else { throw RenderError.unbalancedState }
            default: break
            }
        }
        guard validation.isEmpty else { throw RenderError.unbalancedState }

        // Drawing goes to `context`, which is an offscreen bitmap while a blur is open.
        var context = target
        target.saveGState()
        let textMatrix = target.textMatrix, textPosition = target.textPosition
        var scopes: [(scope: Scope, context: CGContext)] = []
        var blurs: [BlurFrame] = []
        defer {
            // An error may leave scopes open; those of offscreen contexts are simply dropped with them.
            for (scope, owner) in scopes.reversed() where owner === target && scope != .blur {
                if scope == .layer { target.endTransparencyLayer() }
                target.restoreGState()
            }
            target.restoreGState()
            target.textMatrix = textMatrix
            target.textPosition = textPosition
        }
        // A missing image leaves its place empty; it is reported once the rest of the frame has been drawn.
        var missingImage = false
        for command in list.commands {
            switch command {
            case let .fill(path, paint, rule):
                guard !path.elements.isEmpty else { continue }
                context.saveGState()
                context.addPath(path.cgPath)
                context.clip(using: rule == .evenOdd ? .evenOdd : .winding)
                do { try draw(paint, in: context) }
                catch { context.restoreGState(); throw error }
                context.restoreGState()
            case let .stroke(path, paint, style):
                guard !path.elements.isEmpty else { continue }
                context.saveGState()
                context.setLineWidth(style.width)
                context.setMiterLimit(style.miterLimit)
                context.setLineDash(phase: style.dashPhase, lengths: style.dash.map { CGFloat($0) })
                context.addPath(path.cgPath)
                context.replacePathWithStrokedPath()
                context.clip()
                do { try draw(paint, in: context) }
                catch { context.restoreGState(); throw error }
                context.restoreGState()
            case let .text(text, rect): draw(text, in: rect, context: context)
            case let .image(image, rect):
                guard let native = imageResolver?(image.source) ?? resolve(image.source, size: rect, in: context) else {
                    missingImage = true
                    continue
                }
                context.saveGState()
                context.interpolationQuality = image.interpolation == .nearest ? .none : .high
                // CGImage rows are y-up when drawn; flip locally to preserve a top-left image origin.
                context.translateBy(x: rect.x, y: rect.y + rect.height)
                context.scaleBy(x: 1, y: -1)
                let destination = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
                if case let .systemSymbol(_, _, tint?) = image.source {
                    context.clip(to: destination, mask: native)
                    context.setFillColor(textColorResolver(tint).cgColor)
                    context.fill(destination)
                } else { context.draw(native, in: destination) }
                context.restoreGState()
            case .save: context.saveGState(); scopes.append((.state, context))
            case .restore: context.restoreGState(); scopes.removeLast()
            case let .transform(t):
                context.concatenate(CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty))
            case let .clip(path, rule):
                context.addPath(path.cgPath)
                context.clip(using: rule == .evenOdd ? .evenOdd : .winding)
            case let .opacity(alpha): context.setAlpha(alpha)
            case let .beginLayer(alpha, shadow):
                context.saveGState()
                context.setAlpha(alpha)
                if let shadow {
                    let ctm = context.ctm
                    context.setShadow(offset: CGSize(width: shadow.offset.x * abs(ctm.a), height: shadow.offset.y * abs(ctm.d) * shadowOffsetYSign),
                                      blur: shadow.blur * abs(ctm.a), color: shadow.color.cgColor)
                }
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                scopes.append((.layer, context))
            case .endLayer:
                context.endTransparencyLayer(); context.restoreGState(); scopes.removeLast()
            case let .beginBlur(radius, bounds):
                let frame = try beginBlur(radius: radius, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.blur, context))
                context = frame.offscreen
            case let .beginColorMatrix(matrix, bounds):
                let frame = try beginOffscreen(.colorMatrix(matrix), spread: 0, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.blur, context))
                context = frame.offscreen
            case .endBlur, .endColorMatrix:
                let frame = blurs.removeLast()
                scopes.removeLast()
                context = frame.parent
                endBlur(frame)
            }
        }
        if missingImage { throw RenderError.imageUnavailable }
    }

    /// Opens an offscreen bitmap that covers `bounds` and the spread of the blur, in the device pixels of `context`, with
    /// the same transform and clip-free state.
    private func beginBlur(radius: Double, bounds: RenderRect, in context: CGContext) throws -> BlurFrame {
        let ctm = context.ctm
        let pixels = max(0, radius) * max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        return try beginOffscreen(.blur(radius: pixels), spread: ceil(pixels * 3), bounds: bounds, in: context)
    }

    /// Opens an offscreen bitmap that covers `bounds` grown by `spread` device pixels, with the transform of `context`.
    private func beginOffscreen(_ filter: Filter, spread: Double, bounds: RenderRect,
                                in context: CGContext) throws -> BlurFrame {
        let ctm = context.ctm
        var device = bounds.cgRect.applying(ctm).insetBy(dx: -spread, dy: -spread).integral
        // A clipped context never shows more than its clip, so the bitmap need not be larger.
        let visible = context.boundingBoxOfClipPath.applying(ctm).insetBy(dx: -spread, dy: -spread).integral
        device = device.intersection(visible)
        if device.isNull || device.isEmpty { device = CGRect(x: 0, y: 0, width: 1, height: 1) }
        guard device.width <= 32768, device.height <= 32768,
              let offscreen = CGContext(data: nil, width: Int(device.width), height: Int(device.height),
                                        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RenderError.bitmapCreationFailed
        }
        offscreen.translateBy(x: -device.minX, y: -device.minY)
        offscreen.concatenate(ctm)
        return BlurFrame(parent: context, offscreen: offscreen, device: device, filter: filter)
    }

    /// Blurs what the frame's bitmap holds and draws it in the parent, in the same device pixels.
    private func endBlur(_ frame: BlurFrame) {
        guard let drawn = frame.offscreen.makeImage() else { return }
        var result = drawn
        let input = CIImage(cgImage: drawn)
        let filter: CIFilter?
        switch frame.filter {
        case let .blur(radius):
            filter = radius > 0 ? CIFilter(name: "CIGaussianBlur", parameters: [
                kCIInputImageKey: input, kCIInputRadiusKey: radius,
            ]) : nil
        case let .colorMatrix(matrix):
            let vector = { (row: [Double]) in CIVector(x: row[0], y: row[1], z: row[2], w: row[3]) }
            filter = CIFilter(name: "CIColorMatrix", parameters: [
                kCIInputImageKey: input,
                "inputRVector": vector(matrix.r), "inputGVector": vector(matrix.g),
                "inputBVector": vector(matrix.b), "inputAVector": vector(matrix.a),
                "inputBiasVector": CIVector(x: matrix.r[4], y: matrix.g[4], z: matrix.b[4], w: matrix.a[4]),
            ])
        }
        if let filter {
            if let output = filter.outputImage?.cropped(to: input.extent),
               let blurred = context(for: frame.filter)
                .createCGImage(output, from: input.extent) {
                result = blurred
            }
        }
        let parent = frame.parent
        parent.saveGState()
        parent.concatenate(parent.ctm.inverted())
        parent.draw(result, in: frame.device)
        parent.restoreGState()
    }

    private static let blurContext = CIContext(options: [.useSoftwareRenderer: false])
    /// Color matrices act on the sRGB values themselves, not on linear light.
    private static let sRGBContext = CIContext(options: [
        .useSoftwareRenderer: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    ])

    private func context(for filter: Filter) -> CIContext {
        if case .colorMatrix = filter { return Self.sRGBContext }
        return Self.blurContext
    }

    /// Creates a transparent sRGB bitmap. Its logical size stays fixed when scale changes.
    public func image(_ list: RenderDisplayList, width: Double, height: Double, scale: Double = 1) throws -> CGImage {
        guard width.isFinite, height.isFinite, scale.isFinite, width > 0, height > 0, scale > 0,
              (width * scale).isFinite, (height * scale).isFinite,
              width * scale <= 32768, height * scale <= 32768 else { throw RenderError.invalidBitmapSize }
        guard let context = CGContext(data: nil, width: Int(ceil(width * scale)), height: Int(ceil(height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RenderError.bitmapCreationFailed
        }
        context.translateBy(x: 0, y: Double(context.height))
        context.scaleBy(x: scale, y: -scale)
        try render(list, in: context)
        guard let image = context.makeImage() else { throw RenderError.bitmapCreationFailed }
        return image
    }

    private func draw(_ paint: RenderPaint, in context: CGContext) throws {
        switch paint {
        case let .color(color):
            context.setFillColor(color.cgColor)
            context.fill(context.boundingBoxOfClipPath)
        case let .linearGradient(stops, start, end):
            let gradient = try gradient(stops)
            context.drawLinearGradient(gradient, start: start.cgPoint, end: end.cgPoint,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case let .radialGradient(stops, center, start, end):
            guard start.isFinite, end.isFinite, start >= 0, end > start else { throw RenderError.invalidGradient }
            let gradient = try gradient(stops)
            context.drawRadialGradient(gradient, startCenter: center.cgPoint, startRadius: start,
                                       endCenter: center.cgPoint, endRadius: end,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
    }

    private func gradient(_ stops: [RenderGradientStop]) throws -> CGGradient {
        guard !stops.isEmpty, stops.allSatisfy({ $0.location.isFinite && (0...1).contains($0.location) }),
              zip(stops, stops.dropFirst()).allSatisfy({ $0.location <= $1.location }) else {
            throw RenderError.invalidGradient
        }
        let stops = stops.count == 1 ? [RenderGradientStop(color: stops[0].color, location: 0),
                                       RenderGradientStop(color: stops[0].color, location: 1)] : stops
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                        colors: stops.map { $0.color.cgColor } as CFArray,
                                        locations: stops.map { CGFloat($0.location) }) else { throw RenderError.invalidGradient }
        return gradient
    }

    private func draw(_ text: RenderText, in rect: RenderRect, context: CGContext) {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return }
        var font = text.fontName.flatMap { NSFont(name: $0, size: text.fontSize) }
            ?? NSFont.systemFont(ofSize: text.fontSize)
        if text.isBold { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if text.isItalic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        // The font itself: the system font cannot be asked for by name.
        let ctFont = font as CTFont
        var alignment: CTTextAlignment = text.alignment == .center ? .center : text.alignment == .trailing ? .right : .left
        let paragraph = withUnsafePointer(to: &alignment) {
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: $0)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColorResolver(text.color).cgColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
        ]
        let setter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text.string, attributes: attributes))
        // Layout may have measured with rounding of its own, and Core Text omits a line that does not fit its frame
        // entirely. A rectangle of one line therefore never wraps, and there is always room below.
        var width = rect.width
        if rect.height < text.fontSize * 1.5 {
            let natural = CTFramesetterSuggestFrameSizeWithConstraints(
                setter, CFRange(location: 0, length: 0), nil, CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude), nil)
            width = max(width, ceil(natural.width))
        }
        context.saveGState()
        context.translateBy(x: rect.x, y: rect.y + rect.height)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let path = CGPath(rect: CGRect(x: 0, y: -rect.height, width: width, height: rect.height * 2), transform: nil)
        CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil), context)
        context.restoreGState()
    }

    /// Resolves images that can be drawn at any size for the pixels `size` covers in `context`.
    private func resolve(_ source: RenderImage.Source, size: RenderRect, in context: CGContext) -> CGImage? {
        let ctm = context.ctm
        let scale = NSAffineTransform()
        scale.scaleX(by: max(1, hypot(ctm.a, ctm.b)), yBy: max(1, hypot(ctm.c, ctm.d)))
        func rasterized(_ image: NSImage?) -> CGImage? {
            var proposed = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            return image?.cgImage(forProposedRect: &proposed, context: nil, hints: [.ctm: scale])
        }
        switch source {
        case let .encoded(data):
            return CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        case let .file(url):
            return CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        case let .named(name, bundlePath):
            let bundle = bundlePath.flatMap(Bundle.init(path:)) ?? .main
            let image = bundle.image(forResource: NSImage.Name(name)) ?? NSImage(named: NSImage.Name(name))
            return rasterized(image)
        case let .systemSymbol(name, pointSize, _):
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular))
            return rasterized(image)
        }
    }
}

private extension RenderPoint { var cgPoint: CGPoint { CGPoint(x: x, y: y) } }
private extension RenderRect { var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) } }
private extension RenderColor {
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
}
private extension RenderPath {
    var cgPath: CGPath {
        let path = CGMutablePath()
        for element in elements {
            switch element {
            case let .move(p): path.move(to: p.cgPoint)
            case let .line(p): path.addLine(to: p.cgPoint)
            case let .quad(c, p): path.addQuadCurve(to: p.cgPoint, control: c.cgPoint)
            case let .cubic(c1, c2, p): path.addCurve(to: p.cgPoint, control1: c1.cgPoint, control2: c2.cgPoint)
            case .close: path.closeSubpath()
            }
        }
        return path
    }
}
#endif
