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
    let textColorResolver: (RenderColor) -> RenderColor
    /// Whether the colors are drawn as they are told.
    private let keepsColors: Bool
    private let shadowOffsetYSign: Double
    /// The colors that the effects which change them work with: those of the screen for what is drawn on it.
    private let effectColorSpace: CGColorSpace

    /// Whether the groups with a shadow that do not change are kept.
    private var keepsLayers = true

    public init(imageResolver: ImageResolver? = nil,
                textColorResolver: ((RenderColor) -> RenderColor)? = nil,
                shadowOffsetYSign: Double = -1, effectColorSpace: CGColorSpace? = nil) {
        self.effectColorSpace = effectColorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        self.imageResolver = imageResolver
        self.textColorResolver = textColorResolver ?? { $0 }
        keepsColors = textColorResolver == nil
        // AppKit window captures use the opposite shadow offset convention to other CGContext targets.
        self.shadowOffsetYSign = shadowOffsetYSign
    }

    private enum Scope { case state, layer, blur, mask, projection, single }

    /// What an offscreen group does to its pixels before they are drawn back.
    private enum Filter {
        case blur(radius: Double)
        case colorMatrix(RenderColorMatrix)
        case mask(CGImage)
        case projection(RenderProjection, origin: CGPoint)
        case filter(RenderFilter, bounds: CGRect)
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
            case .beginLayer, .beginBlend: validation.append(.layer)
            case .beginBlur, .beginColorMatrix, .beginFilter: validation.append(.blur)
            case .beginMask: validation.append(.mask)
            case .beginProjection: validation.append(.projection)
            case .restore: guard validation.popLast() == .state else { throw RenderError.unbalancedState }
            case .endLayer: guard validation.popLast() == .layer else { throw RenderError.unbalancedState }
            case .endBlur, .endColorMatrix, .endFilter: guard validation.popLast() == .blur else { throw RenderError.unbalancedState }
            case .endMask: guard validation.popLast() == .mask else { throw RenderError.unbalancedState }
            case .endProjection: guard validation.popLast() == .projection else { throw RenderError.unbalancedState }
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
        // The clips in force that `context` does not have yet, but for the pixels around them; for each open scope, those
        // there were outside of it, and the context whose state was saved to apply them around it.
        var clips: [RoundedClip] = []
        var outer: [(clips: [RoundedClip], context: CGContext?, reachesAll: Bool, isPlain: Bool)] = []
        // Whether what is drawn is mixed in a way that also changes where it is not.
        var reachesAll = false
        // Whether each thing goes over what there is as it comes, neither faded nor mixed in another way.
        var isPlain = true
        // Up to where the list was drawn at once, or found to be better drawn one by one.
        var drawn = 0, looked = 0
        // What else there was in that part, which goes over it.
        var drawnLater: Set<Int> = []
        defer {
            // An error may leave scopes open; those of offscreen contexts are simply dropped with them.
            for index in outer.indices.reversed() {
                if index < scopes.count, scopes[index].context === target {
                    let scope = scopes[index].scope
                    if scope == .layer { target.endTransparencyLayer() }
                    if scope == .layer || scope == .state || scope == .single { target.restoreGState() }
                }
                if outer[index].context === target { target.restoreGState() }
            }
            target.restoreGState()
            target.textMatrix = textMatrix
            target.textPosition = textPosition
        }
        // A missing image leaves its place empty; it is reported once the rest of the frame has been drawn.
        var missingImage = false
        for (index, command) in list.commands.enumerated() {
            if index < drawn, !drawnLater.contains(index) { continue }
            if index >= looked, isPlain {
                let run = RasterizedRun.find(in: list.commands, from: index, area: area)
                looked = run.end
                if run.count >= RasterizedRun.fewest, RasterizedRun.draw(list.commands[index..<looked], in: context, clippedTo: clips) {
                    (drawn, drawnLater) = (looked, run.others)
                    continue
                }
            }
            // In another group the last bit of each pixel would be mixed more than once.
            if keepsLayers, keepsColors, isPlain, clips.isEmpty, scopes.allSatisfy({ $0.scope == .state }),
               case let .beginLayer(opacity, shadow?, _) = command, let end = KeptLayers.end(of: list.commands, from: index),
               let area = list.area(inScopeAt: index, extent: extent) {
                let group = list.commands[index...end]
                let images = images(in: group)
                if KeptLayers.draw(group, images: images, opacity: opacity, shadow: shadow, area: area, in: context, draw: { try drawApart(group, in: $0) }) {
                    (drawn, looked, drawnLater) = (end + 1, end + 1, [])
                    continue
                }
            }
            var clipped: CGContext?
            defer { clipped?.restoreGState() }
            switch command {
            case .fill, .stroke, .text, .glyphs, .image, .control:
                guard !clips.isEmpty else { break }
                let area = area(of: command), margin = pixel(of: context)
                let crossed = clips.filter { clip in area.map { !clip.holds($0, margin: margin) } ?? true }
                guard !crossed.isEmpty else { break }
                context.saveGState()
                clipped = context
                for clip in crossed { context.apply(clip) }
            case .save:
                outer.append((clips, nil, reachesAll, isPlain))
            case .beginLayer, .beginBlend, .beginMask, .beginProjection, .beginBlur, .beginColorMatrix, .beginFilter:
                // What is inside is drawn as one, and may end up elsewhere: the clips are for the whole of it.
                outer.append((clips, clips.isEmpty ? nil : context, reachesAll, isPlain))
                isPlain = true
                guard !clips.isEmpty else { break }
                context.saveGState()
                for clip in clips { context.apply(clip) }
                clips = []
            case .transform:
                for clip in clips { context.apply(clip) }
                clips = []
            case .clip, .clipAliased, .clipToMask, .opacity, .blend, .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter:
                break
            }
            switch command {
            case let .fill(path, paint, rule):
                guard !path.elements.isEmpty else { continue }
                if case let .color(color) = paint {
                    context.setFillColor(color.cgColor)
                    context.addPath(path.cgPath)
                    context.fillPath(using: rule == .evenOdd ? .evenOdd : .winding)
                    continue
                }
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
                let cap: CGLineCap = switch style.lineCap { case .butt: .butt; case .round: .round; case .square: .square }
                let join: CGLineJoin = switch style.lineJoin { case .miter: .miter; case .round: .round; case .bevel: .bevel }
                context.setLineCap(cap)
                context.setLineJoin(join)
                context.setMiterLimit(style.miterLimit)
                context.setLineDash(phase: style.dashPhase, lengths: style.dash.map { CGFloat($0) })
                context.addPath(path.cgPath)
                if case let .color(color) = paint {
                    context.setStrokeColor(color.cgColor)
                    context.strokePath()
                    context.restoreGState()
                    continue
                }
                context.replacePathWithStrokedPath()
                context.clip()
                do { try draw(paint, in: context) }
                catch { context.restoreGState(); throw error }
                context.restoreGState()
            case let .text(text, rect):
                let clip = context.boundingBoxOfClipPath
                if !clip.isInfinite && !clip.intersects(rect.cgRect.insetBy(dx: -text.reach, dy: -text.reach))
                    && !clip.intersects(extent(of: text, in: rect).cgRect) {
                    continue
                }
                draw(text, in: rect, context: context)
            case let .glyphs(glyphs, place):
                draw(glyphs, at: CGPoint(x: place.x, y: place.y), in: context)
            case let .control(control, rect):
                let clip = context.boundingBoxOfClipPath
                if !clip.isInfinite && !clip.intersects(rect.cgRect.insetBy(dx: -RenderControl.reach, dy: -RenderControl.reach)) { continue }
                draw(control, in: rect, context: context)
            case let .image(image, rect):
                let clip = context.boundingBoxOfClipPath
                if !clip.isInfinite && !clip.intersects(CGRect(x: rect.x - 12, y: rect.y - 12, width: rect.width + 24, height: rect.height + 24)) {
                    continue
                }
                var rect = rect
                var given = imageResolver?(image.source)
                var isInPixels = false
                if given == nil, let drawn = Self.symbol(image, in: rect, matrix: context.ctm, resolvingColors: textColorResolver) { (given, rect, isInPixels) = drawn }
                guard let native = given ?? resolve(image, size: rect, matrix: context.ctm) else {
                    missingImage = true
                    continue
                }
                context.saveGState()
                context.interpolationQuality = switch image.interpolation {
                case .nearest: .none
                case .low: .low
                case .medium: .medium
                case .high: .high
                }
                if !image.isAntialiased { context.setShouldAntialias(false) }
                if isInPixels { context.concatenate(context.ctm.inverted()) }
                // CGImage rows are y-up when drawn; flip locally to preserve a top-left image origin.
                context.translateBy(x: rect.x, y: rect.y + rect.height)
                context.scaleBy(x: 1, y: -1)
                let destination = CGRect(x: 0, y: 0, width: rect.width, height: rect.height)
                if image.symbolInk == nil, given != nil, case let .systemSymbol(_, _, tint?, .monochrome) = image.source {
                    // The symbols found here come in their color already.
                    context.clip(to: destination, mask: native)
                    context.setFillColor(textColorResolver(tint).cgColor)
                    context.fill(destination)
                } else if let tint = image.tint {
                    // A stencil: the image picks where the color goes.
                    context.beginTransparencyLayer(in: destination, auxiliaryInfo: nil)
                    Self.draw(native, image.slices, in: destination, context: context)
                    context.setBlendMode(.sourceIn)
                    context.setFillColor(textColorResolver(tint).cgColor)
                    context.fill(destination)
                    context.endTransparencyLayer()
                } else { Self.draw(native, image.slices, in: destination, context: context) }
                context.restoreGState()
            case .save: context.saveGState(); scopes.append((.state, context))
            case .restore: context.restoreGState(); scopes.removeLast()
            case let .transform(t):
                context.concatenate(CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty))
            case let .clip(path, rule):
                if context.ctm.b == 0, context.ctm.c == 0, let clip = RoundedClip(path) {
                    context.clip(to: clip.bounds(in: context))
                    clips.append(clip)
                    continue
                }
                context.addPath(path.cgPath)
                context.clip(using: rule == .evenOdd ? .evenOdd : .winding)
            case let .clipAliased(path, rule):
                context.setShouldAntialias(false)
                context.addPath(path.cgPath)
                context.clip(using: rule == .evenOdd ? .evenOdd : .winding)
                context.setShouldAntialias(true)
            case let .opacity(alpha):
                context.setAlpha(alpha)
                isPlain = false
            case let .blend(mode):
                context.setBlendMode(mode.cgBlendMode)
                reachesAll = mode.reachesAll
                isPlain = false
            case let .clipToMask(mask, bounds):
                let (image, device) = try stencil(of: mask, bounds: bounds, in: context)
                let ctm = context.ctm
                context.concatenate(ctm.inverted())
                context.clip(to: device, mask: image)
                context.concatenate(ctm)
            case let .beginLayer(alpha, shadow, bounds):
                context.saveGState()
                context.setAlpha(alpha)
                if let shadow {
                    let ctm = context.ctm
                    // The shadow turns and grows with what casts it, but its offset is in the coordinates of the target.
                    let flip = ctm.a * ctm.d - ctm.b * ctm.c < 0 ? -1.0 : 1
                    let x = shadow.offset.x * ctm.a + shadow.offset.y * ctm.c, y = shadow.offset.x * ctm.b + shadow.offset.y * ctm.d
                    // Bitmaps of our own grow upwards, as the device coordinates.
                    context.setShadow(offset: CGSize(width: x, height: context === target ? y * flip * shadowOffsetYSign : y),
                                      blur: shadow.blur * hypot(ctm.a, ctm.b), color: shadow.color.cgColor)
                }
                let isOnlyFaded = shadow == nil && !reachesAll
                if isOnlyFaded, bounds == nil, isSingle(at: index, in: list, context: context) {
                    // One drawing is faded or mixed the same by itself.
                    scopes.append((.single, context))
                    isPlain = false
                    continue
                }
                reachesAll = false
                // The whole of it is mixed, also where nothing was drawn.
                if let bounds = bounds ?? (isOnlyFaded ? list.area(inScopeAt: index, extent: extent) : nil) {
                    context.beginTransparencyLayer(in: context.pixels(around: bounds.cgRect), auxiliaryInfo: nil)
                } else {
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                }
                scopes.append((.layer, context))
            case let .beginBlend(mode):
                reachesAll = false
                context.saveGState()
                context.setBlendMode(mode.cgBlendMode)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                scopes.append((.layer, context))
            case .endLayer:
                if scopes.removeLast().scope == .layer { context.endTransparencyLayer() }
                context.restoreGState()
            case let .beginMask(mask, bounds):
                reachesAll = false
                let frame = try beginMask(mask, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.mask, context))
                context = frame.offscreen
            case let .beginProjection(transform, bounds):
                reachesAll = false
                let frame = try beginOffscreen(.projection(transform, origin: bounds.cgRect.origin),
                                               spread: 0, bounds: bounds, in: context, clipsInput: false)
                blurs.append(frame)
                scopes.append((.projection, context))
                context = frame.offscreen
            case let .beginBlur(radius, bounds):
                reachesAll = false
                let frame = try beginBlur(radius: radius, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.blur, context))
                context = frame.offscreen
            case let .beginColorMatrix(matrix, bounds):
                reachesAll = false
                let frame = try beginOffscreen(.colorMatrix(matrix), spread: 0, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.blur, context))
                context = frame.offscreen
            case let .beginFilter(filter, bounds):
                reachesAll = false
                let frame = try beginFilter(filter, bounds: bounds, in: context)
                blurs.append(frame)
                scopes.append((.blur, context))
                context = frame.offscreen
            case .endBlur, .endColorMatrix, .endMask, .endProjection, .endFilter:
                let frame = blurs.removeLast()
                scopes.removeLast()
                context = frame.parent
                endOffscreen(frame)
            }
            switch command {
            case .restore, .endLayer, .endMask, .endProjection, .endBlur, .endColorMatrix, .endFilter:
                let around = outer.removeLast()
                around.context?.restoreGState()
                clips = around.clips
                reachesAll = around.reachesAll
                isPlain = around.isPlain
            default: break
            }
        }
        if missingImage { throw RenderError.imageUnavailable }
    }

    /// The images that the resolver gives for those in `commands`.
    private func images(in commands: ArraySlice<RenderCommand>) -> [CGImage?] {
        guard let imageResolver else { return [] }
        return commands.flatMap { command -> [CGImage?] in
            switch command {
            case let .image(image, _): [imageResolver(image.source)]
            case let .beginMask(mask, _), let .clipToMask(mask, _): images(in: mask.commands[...])
            default: []
            }
        }
    }

    /// Draws a group in a bitmap of our own.
    private func drawApart(_ group: ArraySlice<RenderCommand>, in bitmap: CGContext) throws {
        var renderer = NativeMacRenderer(imageResolver: imageResolver, effectColorSpace: effectColorSpace)
        renderer.keepsLayers = false
        try renderer.render(RenderDisplayList(commands: Array(group)), in: bitmap)
    }

    /// Has everything drawn again from what it is told by, as when the appearance of the system changes.
    public static func forgetDrawings() { KeptLayers.forget() }

    /// Where `list` draws something else than `old`, as ``RenderDisplayList/changes(from:in:pixelScale:extent:)`` tells it.
    public func changes(in list: RenderDisplayList, from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double) -> [RenderRect] {
        list.changes(from: old, in: bounds, pixelScale: pixelScale, extent: extent)
    }

    /// As `changes(in:from:in:pixelScale:)`, where `isWhole` says what is drawn whole or not at all.
    func changes(in list: RenderDisplayList, from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double,
                 isWhole: (RenderCommand) -> Bool) -> [RenderRect] {
        list.changes(from: old, in: bounds, pixelScale: pixelScale, extent: extent, isWhole: isWhole)
    }

    /// Detects a clipped scroll update whose pixels can be blitted before repainting only the exposed strips.
    func scrollUpdate(in list: RenderDisplayList, from old: RenderDisplayList, in bounds: RenderRect, pixelScale: Double,
                      isWhole: (RenderCommand) -> Bool) -> RenderScrollUpdate? {
        list.scrollUpdate(from: old, in: bounds, pixelScale: pixelScale, extent: extent, isWhole: isWhole)
    }

    /// What of `list` draws in any of `rects`, along with what applies to it.
    func part(of list: RenderDisplayList, in rects: [RenderRect]) -> RenderDisplayList {
        list.part(in: rects, extent: extent)
    }

    /// How far what is in the group that opens at `index` of `list` draws.
    func area(ofScopeAt index: Int, in list: RenderDisplayList) -> RenderRect? {
        list.area(inScopeAt: index, extent: extent)
    }

    /// What of `list` draws in `area`: the whole list when it is very long.
    func part(of list: RenderDisplayList, in area: RenderRect) -> RenderDisplayList {
        list.commands.count > 4000 ? list : list.part(in: area, extent: extent)
    }

    /// Draws `list` again in `area`, which is on whole pixels, over what there was.
    public func render(_ list: RenderDisplayList, onlyIn area: RenderRect, of target: CGContext) throws {
        target.saveGState()
        defer { target.restoreGState() }
        target.clip(to: area.cgRect)
        target.clear(area.cgRect)
        // For very large lists (e.g. heavy canvases), scanning & copying every command in `part(in:)` costs more than
        // letting the CGContext clip and `RasterizedRun`'s visible-clip culling handle it directly.
        if list.commands.count > 4000 {
            try render(list, in: target)
        } else {
            try render(list.part(in: area, extent: extent), in: target)
        }
    }

    /// Where `text` draws when it is set in `rect`: its letters may go past it.
    func extent(of text: RenderText, in rect: RenderRect) -> RenderRect {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return rect }
        let ink = layout(for: text, in: rect).ink
        guard !ink.isNull, !ink.isInfinite else { return rect }
        let left = min(0, ink.minX) - 1, top = min(0, ink.minY) - 1
        return RenderRect(x: rect.x + left, y: rect.y + top, width: max(rect.width, ink.maxX) + 1 - left, height: max(rect.height, ink.maxY) + 1 - top)
    }

    /// Whether the layer that begins at `index` has nothing more than a drawing that is mixed only once with what is behind.
    private func isSingle(at index: Int, in list: RenderDisplayList, context: CGContext) -> Bool {
        guard index + 2 < list.commands.count, case .endLayer = list.commands[index + 2] else { return false }
        switch list.commands[index + 1] {
        case let .control(_, rect): return Self.isKept(rect, in: context)
        case .fill(_, .color, _): return true
        default: return false
        }
    }

    /// The size of a pixel of `context`.
    private func pixel(of context: CGContext) -> Double {
        let scale = min(abs(context.ctm.a), abs(context.ctm.d))
        return scale > 0 ? 1 / scale : 1
    }

    /// Where `command` draws, or `nil` when it could be anywhere.
    private func area(of command: RenderCommand) -> CGRect? {
        switch command {
        case let .fill(path, _, _):
            return path.cgPath.boundingBox
        case let .stroke(path, _, style):
            // Sharp corners reach further than half of the width.
            return path.cgPath.boundingBox.insetBy(dx: -style.width * max(1, style.miterLimit), dy: -style.width * max(1, style.miterLimit))
        case let .image(_, rect):
            return rect.cgRect
        case let .control(_, rect):
            return rect.cgRect.insetBy(dx: -RenderControl.reach, dy: -RenderControl.reach)
        case let .text(text, rect):
            guard text.runs.isEmpty else { return nil }
            return layout(for: text, in: rect).ink.offsetBy(dx: rect.x, dy: rect.y)
        default:
            return nil
        }
    }

    /// Opens an offscreen bitmap that covers `bounds` and the spread of the blur, in the device pixels of `context`, with
    /// the same transform and clip-free state.
    private func beginBlur(radius: Double, bounds: RenderRect, in context: CGContext) throws -> BlurFrame {
        let ctm = context.ctm
        let pixels = max(0, radius) * max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        return try beginOffscreen(.blur(radius: pixels), spread: ceil(pixels * 3), bounds: bounds, in: context)
    }

    /// Opens an offscreen bitmap with room for what the filter takes from around and an empty edge.
    private func beginFilter(_ filter: RenderFilter, bounds: RenderRect, in context: CGContext) throws -> BlurFrame {
        let ctm = context.ctm, scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        var bounds = bounds
        if case let .shadow(_, _, options) = filter, options.contains(.inverted) {
            // It is seen everywhere.
            let all = context.boundingBoxOfClipPath
            bounds = RenderRect(x: all.minX, y: all.minY, width: all.width, height: all.height)
        }
        return try beginOffscreen(.filter(filter, bounds: bounds.cgRect), spread: ceil(filter.reach * scale) + 1, bounds: bounds, in: context)
    }

    private func beginMask(_ mask: RenderDisplayList, bounds: RenderRect, in parent: CGContext) throws -> BlurFrame {
        let device = deviceBounds(bounds, spread: 0, in: parent, clipsInput: true)
        let stencil = try bitmap(device)
        try draw(mask, bounds: bounds, over: device, of: parent, in: stencil)
        guard let image = stencil.makeImage() else { throw RenderError.bitmapCreationFailed }
        return try beginOffscreen(.mask(image), spread: 0, bounds: bounds, in: parent)
    }

    /// How opaque a mask is at each device pixel, as the grays of an image to clip with, and where it goes.
    private func stencil(of mask: RenderDisplayList, bounds: RenderRect, in parent: CGContext) throws -> (CGImage, CGRect) {
        let device = deviceBounds(bounds, spread: 0, in: parent, clipsInput: true)
        guard let stencil = CGContext(data: nil, width: Int(device.width), height: Int(device.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { throw RenderError.bitmapCreationFailed }
        try draw(mask, bounds: bounds, over: device, of: parent, in: stencil)
        guard let provider = stencil.makeImage()?.dataProvider,
              let image = CGImage(width: stencil.width, height: stencil.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                  bytesPerRow: stencil.bytesPerRow, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw RenderError.bitmapCreationFailed }
        return (image, device)
    }

    private func draw(_ mask: RenderDisplayList, bounds: RenderRect, over device: CGRect, of parent: CGContext,
                      in stencil: CGContext) throws {
        stencil.translateBy(x: -device.minX, y: -device.minY)
        stencil.concatenate(parent.ctm)
        stencil.translateBy(x: bounds.x, y: bounds.y)
        do { try render(mask, in: stencil) }
        catch RenderError.imageUnavailable { /* Missing images contribute transparent mask pixels. */ }
    }

    /// Opens an offscreen bitmap that covers the input in device pixels.
    private func beginOffscreen(_ filter: Filter, spread: Double, bounds: RenderRect,
                                in context: CGContext, clipsInput: Bool = true) throws -> BlurFrame {
        let device = deviceBounds(bounds, spread: spread, in: context, clipsInput: clipsInput)
        let offscreen = try bitmap(device)
        offscreen.translateBy(x: -device.minX, y: -device.minY)
        offscreen.concatenate(context.ctm)
        return BlurFrame(parent: context, offscreen: offscreen, device: device, filter: filter)
    }

    private func deviceBounds(_ bounds: RenderRect, spread: Double, in context: CGContext, clipsInput: Bool) -> CGRect {
        let ctm = context.ctm
        var device = bounds.cgRect.applying(ctm).insetBy(dx: -spread, dy: -spread).integral
        if clipsInput {
            let visible = context.boundingBoxOfClipPath.applying(ctm).insetBy(dx: -spread, dy: -spread).integral
            device = device.intersection(visible)
        }
        // What is not seen goes to a pixel outside of the target.
        return device.isNull || device.isEmpty ? CGRect(x: -1, y: -1, width: 1, height: 1) : device
    }

    private func bitmap(_ device: CGRect) throws -> CGContext {
        guard device.width.isFinite, device.height.isFinite, device.width <= 32768, device.height <= 32768,
              let bitmap = CGContext(data: nil, width: Int(device.width), height: Int(device.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: effectColorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RenderError.bitmapCreationFailed
        }
        return bitmap
    }

    /// Draws the result back into the parent bitmap in device coordinates.
    private func endOffscreen(_ frame: BlurFrame) {
        if case let .mask(stencil) = frame.filter {
            let source = frame.offscreen
            source.saveGState()
            source.concatenate(source.ctm.inverted())
            source.setBlendMode(.destinationIn)
            source.setAlpha(1)
            source.draw(stencil, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
            source.restoreGState()
        }
        guard let drawn = frame.offscreen.makeImage() else { return }
        var result = drawn
        var destination = frame.device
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
        case .mask:
            filter = nil
        case let .filter(change, bounds):
            return end(change, over: bounds, of: frame, input: input)
        case let .projection(projection, origin):
            guard let output = project(input, from: frame.device, using: projection, origin: origin, in: frame.parent)
            else { return }
            destination = output.extent.integral.intersection(frame.parent.boundingBoxOfClipPath.applying(frame.parent.ctm).integral)
            guard !destination.isEmpty, destination.width <= 32768, destination.height <= 32768,
                  let projected = valueContext.createCGImage(output, from: destination, format: .RGBA8,
                                                              colorSpace: effectColorSpace) else { return }
            result = projected
            filter = nil
        }
        if let filter, let output = filter.outputImage?.cropped(to: input.extent),
           let filtered = valueContext.createCGImage(output, from: input.extent, format: .RGBA8,
                                                                   colorSpace: effectColorSpace) {
            result = filtered
        }
        let parent = frame.parent
        parent.saveGState()
        parent.concatenate(parent.ctm.inverted())
        parent.draw(result, in: destination)
        parent.restoreGState()
    }

    /// Draws in the parent what `filter` makes of a group.
    private func end(_ filter: RenderFilter, over bounds: CGRect, of frame: BlurFrame, input: CIImage) {
        let parent = frame.parent, space = effectColorSpace
        func put(_ image: CGImage, in area: CGRect, of context: CGContext, blend: CGBlendMode? = nil) {
            context.saveGState()
            context.concatenate(context.ctm.inverted())
            if let blend { context.setBlendMode(blend) }
            context.draw(image, in: area)
            context.restoreGState()
        }
        func run(_ use: ShaderRunner.Use, _ shader: RenderShader) -> CGImage? {
            ShaderRunner.shared?.run(shader, as: use, on: frame.offscreen, over: frame.device, transform: parent.ctm, space: space, images: image)
        }
        /// Draws only where the group is, or as far around as it reaches.
        func putInside(_ image: CGImage, reach: RenderPoint) {
            parent.saveGState()
            parent.clip(to: bounds.insetBy(dx: -abs(reach.x), dy: -abs(reach.y)))
            put(image, in: frame.device, of: parent)
            parent.restoreGState()
        }
        switch filter {
        case let .color(shader):
            // Without the function the colors stay as they are.
            if let result = run(.color, shader) { putInside(result, reach: RenderPoint(x: 0, y: 0)) }
            else if let drawn = frame.offscreen.makeImage() { put(drawn, in: frame.device, of: parent) }
        case let .distortion(shader, reach):
            if let result = run(.distortion, shader) { putInside(result, reach: reach) }
        case let .layer(shader, reach):
            if let result = run(.layer, shader) { putInside(result, reach: reach) }
        case let .alphaThreshold(min, max, color):
            Self.threshold(frame.offscreen, from: min, to: max, color: color.components(in: space))
            if let result = frame.offscreen.makeImage() { put(result, in: frame.device, of: parent) }
        case let .shadow(shadow, blend, options):
            let ctm = parent.ctm, color = shadow.color.components(in: space)
            let isInverted = options.contains(.inverted)
            func vector(_ alpha: Double) -> CIVector { CIVector(x: 0, y: 0, z: 0, w: alpha) }
            var cast = input.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": vector(0), "inputGVector": vector(0), "inputBVector": vector(0),
                "inputAVector": vector(isInverted ? -color[3] : color[3]),
                "inputBiasVector": CIVector(x: color[0], y: color[1], z: color[2], w: isInverted ? color[3] : 0),
            ])
            if isInverted { cast = cast.cropped(to: input.extent).clampedToExtent() }
            let blur = shadow.blur / 2 * max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
            if blur > 0 { cast = cast.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur]) }
            let offset = shadow.offset
            cast = cast.transformed(by: CGAffineTransform(translationX: offset.x * ctm.a + offset.y * ctm.c, y: offset.x * ctm.b + offset.y * ctm.d))
            guard let drawn = frame.offscreen.makeImage(),
                  let under = valueContext.createCGImage(cast.cropped(to: input.extent), from: input.extent, format: .RGBA8, colorSpace: space)
            else { return }
            guard !options.contains(.only), let both = try? bitmap(frame.device) else { return put(under, in: frame.device, of: parent) }
            let area = CGRect(origin: .zero, size: frame.device.size)
            if options.contains(.above) {
                both.draw(drawn, in: area)
                both.setBlendMode(blend.cgBlendMode)
                both.draw(under, in: area)
            } else {
                both.draw(under, in: area)
                both.draw(drawn, in: area)
            }
            if let result = both.makeImage() { put(result, in: frame.device, of: parent) }
        }
    }

    /// Gives `color` to the pixels of `bitmap` that are as opaque as from `low` to `high`, and none to the others.
    private static func threshold(_ bitmap: CGContext, from low: Double, to high: Double, color: [Double]) {
        guard let data = bitmap.data else { return }
        let pixels = data.assumingMemoryBound(to: UInt32.self), width = bitmap.width, row = bitmap.bytesPerRow / 4
        let parts = [color[0] * color[3], color[1] * color[3], color[2] * color[3], color[3]].map { UInt32((min(max($0, 0), 1) * 255).rounded()) }
        let painted = parts[0] | parts[1] << 8 | parts[2] << 16 | parts[3] << 24
        /// How much of a pixel whose opacity goes on like this is on that side of `limit`: its edge is as smooth as another.
        func part(_ distance: Float, _ change: Float) -> Float { change > 0 ? min(max(distance / change + 0.5, 0), 1) : distance >= 0 ? 1 : 0 }
        let first = Float(low * 255), last = Float(high * 255), height = bitmap.height
        var opacities = [Float](repeating: 0, count: width * 2)
        // The change is that of each square of four pixels.
        for top in stride(from: 0, to: height, by: 2) {
            let lines = [pixels + top * row, pixels + min(top + 1, height - 1) * row]
            for x in 0..<width {
                opacities[x] = Float(lines[0][x] >> 24)
                opacities[width + x] = Float(lines[1][x] >> 24)
            }
            for line in 0..<min(2, height - top) {
                for x in 0..<width {
                    let alpha = opacities[line * width + x], left = x & ~1, right = min(left + 1, width - 1)
                    let across = abs(opacities[line * width + right] - opacities[line * width + left])
                    let change = across + abs(opacities[width + x] - opacities[x])
                    let shown = min(part(alpha - first, change), last >= 255 ? 1 : part(last - alpha, change))
                    if shown <= 0 { lines[line][x] = 0; continue }
                    if shown >= 1 { lines[line][x] = painted; continue }
                    let factor = UInt32(shown * 256)
                    lines[line][x] = (((painted & 0xff00ff) * factor) >> 8) & 0xff00ff | (((painted >> 8) & 0xff00ff) * factor) & 0xff00ff00
                }
            }
        }
    }

    /// Fills the clip with the colors of `shader`.
    private func draw(_ shader: RenderShader, in context: CGContext) {
        let ctm = context.ctm, device = context.boundingBoxOfClipPath.applying(ctm).integral
        guard !device.isEmpty, let image = ShaderRunner.shared?.run(shader, as: .fill, on: nil, over: device, transform: ctm,
                                                                    space: effectColorSpace, images: image) else { return }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.draw(image, in: device)
        context.restoreGState()
    }

    /// The pixels of an image that a shader takes.
    func image(_ list: RenderDisplayList, _ width: Double, _ height: Double, _ scale: Double) -> CGImage? {
        if list.commands.count == 1, case let .image(image, _) = list.commands[0], case let .bitmap(bitmap) = image.source,
           image.tint == nil, CFGetTypeID(bitmap.native) == CGImage.typeID {
            return (bitmap.native as! CGImage)
        }
        return try? image(list, width: width, height: height, scale: scale)
    }

    private func project(_ image: CIImage, from box: CGRect, using projection: RenderProjection, origin: CGPoint,
                         in context: CGContext) -> CIImage? {
        let ctm = context.ctm
        let inverse = ctm.inverted()
        var parameters: [String: Any] = [kCIInputImageKey: image]
        let corners: [(String, CGPoint)] = [
            ("inputTopLeft", CGPoint(x: box.minX, y: box.maxY)),
            ("inputTopRight", CGPoint(x: box.maxX, y: box.maxY)),
            ("inputBottomLeft", CGPoint(x: box.minX, y: box.minY)),
            ("inputBottomRight", CGPoint(x: box.maxX, y: box.minY)),
        ]
        for (key, corner) in corners {
            let point = corner.applying(inverse)
            let x = point.x - origin.x, y = point.y - origin.y
            let depth = x * projection.xPerspective + y * projection.yPerspective + projection.depth
            guard depth > 0.001 else { return nil }
            let t = projection.affine
            let projected = CGPoint(x: (t.a * x + t.c * y + t.tx) / depth + origin.x,
                                    y: (t.b * x + t.d * y + t.ty) / depth + origin.y).applying(ctm)
            guard projected.x.isFinite, projected.y.isFinite else { return nil }
            parameters[key] = CIVector(cgPoint: projected)
        }
        return CIFilter(name: "CIPerspectiveTransform", parameters: parameters)?.outputImage
    }

    private static var valueContexts: [(space: CGColorSpace, context: CIContext)] = []

    /// The effects act on the values of the colors themselves, not on linear light.
    private var valueContext: CIContext {
        if let known = Self.valueContexts.first(where: { $0.space == effectColorSpace }) { return known.context }
        let new = CIContext(options: [.useSoftwareRenderer: false, .workingColorSpace: effectColorSpace])
        Self.valueContexts = Self.valueContexts.suffix(3) + [(effectColorSpace, new)]
        return new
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
        case let .radialGradient(stops, center, start, end, heightScale):
            guard start.isFinite, end.isFinite, start >= 0, end > start, heightScale.isFinite, heightScale > 0 else {
                throw RenderError.invalidGradient
            }
            let gradient = try gradient(stops)
            context.saveGState()
            defer { context.restoreGState() }
            if heightScale != 1 {
                context.translateBy(x: 0, y: center.y)
                context.scaleBy(x: 1, y: heightScale)
                context.translateBy(x: 0, y: -center.y)
            }
            context.drawRadialGradient(gradient, startCenter: center.cgPoint, startRadius: start,
                                       endCenter: center.cgPoint, endRadius: end,
                                       options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        case let .shader(shader):
            draw(shader, in: context)
        case let .conicGradient(stops, center, angle):
            guard angle.isFinite else { throw RenderError.invalidGradient }
            try drawConic(stops, center: center, angle: angle, in: context)
        }
    }

    /// Fills the clip with thin wedges around `center`, each in the color of the gradient at its middle.
    /// Core Graphics has no conic gradient that this SDK exposes, so the wedges stand for one.
    private func drawConic(_ stops: [RenderGradientStop], center: RenderPoint, angle: Double, in context: CGContext) throws {
        guard !stops.isEmpty, stops.allSatisfy({ $0.location.isFinite && (0...1).contains($0.location) }) else {
            throw RenderError.invalidGradient
        }
        let bounds = context.boundingBoxOfClipPath
        let corners = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                       CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)]
        let reach = corners.map { hypot($0.x - center.x, $0.y - center.y) }.max() ?? 0
        guard reach.isFinite, reach > 0 else { return }
        // The same wedges for about any clip: the pixels between two of them would go to one or the other.
        let radius = exp2(log2(reach).rounded(.up))
        func color(at t: Double) -> RenderColor {
            guard let after = stops.firstIndex(where: { $0.location >= t }) else { return stops[stops.count - 1].color }
            guard after > 0 else { return stops[0].color }
            let lower = stops[after - 1], upper = stops[after]
            let span = upper.location - lower.location
            let f = span > 0 ? (t - lower.location) / span : 1
            func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * f }
            return RenderColor(red: mix(lower.color.red, upper.color.red), green: mix(lower.color.green, upper.color.green),
                               blue: mix(lower.color.blue, upper.color.blue), alpha: mix(lower.color.alpha, upper.color.alpha))
        }
        let wedges = 360
        let step = 2 * Double.pi / Double(wedges)
        context.saveGState()
        context.setShouldAntialias(false)
        for index in 0..<wedges {
            let start = angle + Double(index) * step
            // Without antialiasing, wedges that share an edge cover each pixel once, so translucent colors leave no seams.
            let end = start + step
            let c = color(at: (Double(index) + 0.5) / Double(wedges))
            context.setFillColor(c.cgColor)
            context.beginPath()
            context.move(to: center.cgPoint)
            context.addLine(to: CGPoint(x: center.x + radius * cos(start), y: center.y + radius * sin(start)))
            context.addLine(to: CGPoint(x: center.x + radius * cos(end), y: center.y + radius * sin(end)))
            context.closePath()
            context.fillPath()
        }
        context.restoreGState()
    }

    private func gradient(_ stops: [RenderGradientStop]) throws -> CGGradient {
        guard !stops.isEmpty, stops.allSatisfy({ $0.location.isFinite && (0...1).contains($0.location) }),
              zip(stops, stops.dropFirst()).allSatisfy({ $0.location <= $1.location }) else {
            throw RenderError.invalidGradient
        }
        let stops = stops.count == 1 ? [RenderGradientStop(color: stops[0].color, location: 0),
                                       RenderGradientStop(color: stops[0].color, location: 1)] : stops
        // Mixed in extended sRGB, which is sRGB for its colors, and does not cut the wider ones.
        guard let gradient = CGGradient(colorsSpace: RenderColor.extendedSRGB,
                                        colors: stops.map { $0.color.cgColor } as CFArray,
                                        locations: stops.map { CGFloat($0.location) }) else { throw RenderError.invalidGradient }
        return gradient
    }

    private struct ControlBitmapKey: Hashable {
        let control: RenderControl
        let width: Int
        let height: Int
        let scale: Int
        let accent: UInt32
    }

    private struct CachedControlBitmap {
        let image: CGImage
        /// Where it goes from the corner of the control, in points.
        let place: CGRect
    }

    private static let controlBitmapCache = DrawingCache<ControlBitmapKey, CachedControlBitmap>(limit: 32 << 20)

    /// Caches the packed sRGB system accent color for light and dark appearances, invalidating only when macOS
    /// posts `NSColor.systemColorsDidChangeNotification`.
    internal final class SystemAccentCache: @unchecked Sendable {
        static let shared = SystemAccentCache()
        private let lock = NSLock()
        private var light: UInt32?
        private var dark: UInt32?
        private var observer: NSObjectProtocol?
        /// Optional test hook overriding the accent lookup to verify caching and invalidation without changing system settings.
        internal var provider: ((Bool) -> UInt32)?

        init() {
            observer = NotificationCenter.default.addObserver(
                forName: NSColor.systemColorsDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.invalidate()
            }
        }

        internal func invalidate() {
            lock.lock()
            light = nil
            dark = nil
            lock.unlock()
        }

        internal func key(isDark: Bool) -> UInt32 {
            lock.lock()
            if let cached = isDark ? dark : light {
                lock.unlock()
                return cached
            }
            let override = provider
            lock.unlock()

            let computed = override?(isDark) ?? Self.compute(isDark: isDark)

            lock.lock()
            if isDark { dark = computed } else { light = computed }
            lock.unlock()
            return computed
        }

        private static func compute(isDark: Bool) -> UInt32 {
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
            var packed: UInt32 = 0
            appearance.performAsCurrentDrawingAppearance {
                if let srgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                    let r = UInt32(max(0, min(255, Int((srgb.redComponent * 255).rounded()))))
                    let g = UInt32(max(0, min(255, Int((srgb.greenComponent * 255).rounded()))))
                    let b = UInt32(max(0, min(255, Int((srgb.blueComponent * 255).rounded()))))
                    let a = UInt32(max(0, min(255, Int((srgb.alphaComponent * 255).rounded()))))
                    packed = (r << 24) | (g << 16) | (b << 8) | a
                }
            }
            return packed
        }
    }

    internal static var systemAccentCache: SystemAccentCache { SystemAccentCache.shared }

    /// Packs the system accent color (in sRGB under the control's appearance) so cache entries invalidate if it changes.
    private static func systemAccentKey(isDark: Bool) -> UInt32 {
        SystemAccentCache.shared.key(isDark: isDark)
    }

    /// Whether what a control draws in `rect` is kept as an image. Rasterizing offscreen also keeps AppKit's
    /// CoreUI bezels from distorting when drawn inside a rotated `CGContext` (e.g. `rotationEffect`).
    private static func isKept(_ rect: RenderRect, in context: CGContext) -> Bool {
        rect.width > 0 && rect.height > 0 && rect.width <= 600 && rect.height <= 200
    }

    /// Returns the cached AppKit rasterization of `control` for `rect` under `matrix`, along with where it goes in
    /// local coordinates and whether it lands 1:1 on device pixels.
    func controlPicture(of control: RenderControl, in rect: RenderRect, matrix: CGAffineTransform)
        -> (image: CGImage, place: RenderRect, isExact: Bool)? {
        guard rect.width > 0, rect.height > 0, rect.width <= 600, rect.height <= 200 else { return nil }
        let rawScale = hypot(Double(matrix.a), Double(matrix.b))
        let scale = rawScale <= 1.05 ? 1.0 : 2.0
        guard let cached = cachedControlBitmap(control, in: rect, scale: scale) else { return nil }
        let place = RenderRect(x: rect.x + cached.place.minX, y: rect.y + cached.place.minY,
                               width: cached.place.width, height: cached.place.height)
        let isExact = matrix.b == 0 && matrix.c == 0
            && abs(Double(matrix.a) - scale) < 0.001 && abs(Double(matrix.d) - scale) < 0.001
            && abs((place.x * Double(matrix.a) + Double(matrix.tx)) - (place.x * Double(matrix.a) + Double(matrix.tx)).rounded()) < 0.001
            && abs((place.y * Double(matrix.d) + Double(matrix.ty)) - (place.y * Double(matrix.d) + Double(matrix.ty)).rounded()) < 0.001
        return (cached.image, place, isExact)
    }

    private func cachedControlBitmap(_ control: RenderControl, in rect: RenderRect, scale: Double) -> CachedControlBitmap? {
        let key = ControlBitmapKey(
            control: control,
            width: Int((rect.width * 4).rounded()),
            height: Int((rect.height * 4).rounded()),
            scale: Int((scale * 100).rounded()),
            accent: control.tint == nil ? Self.systemAccentKey(isDark: control.isDark) : 0
        )
        if let hit = Self.controlBitmapCache[key] { return hit }
        let margin = RenderControl.reach
        let totalW = rect.width + margin * 2
        let totalH = rect.height + margin * 2
        let pixelW = max(1, Int(ceil(totalW * scale)))
        let pixelH = max(1, Int(ceil(totalH * scale)))
        guard let offscreen = CGContext(
            data: nil, width: pixelW, height: pixelH, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        offscreen.translateBy(x: 0, y: CGFloat(pixelH))
        offscreen.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        drawControlDirect(control, in: RenderRect(x: margin, y: margin, width: rect.width, height: rect.height), context: offscreen)
        guard let (image, place) = offscreen.drawnPart() else { return nil }
        let entry = CachedControlBitmap(image: image, place: CGRect(
            x: place.minX / scale - margin, y: place.minY / scale - margin,
            width: place.width / scale, height: place.height / scale))
        Self.controlBitmapCache.keep(entry, for: key, cost: image.byteCount)
        return entry
    }

    /// Draws `control` with AppKit's own cells and controls, caching the rasterized bitmap by state and size
    /// so repeated frames avoid allocating and tearing down AppKit views.
    private func draw(_ control: RenderControl, in rect: RenderRect, context: CGContext) {
        guard rect.width > 0, rect.height > 0 else { return }
        let ctm = context.ctm
        // AppKit/CoreUI only ships @1x and @2x macOS control assets; fractional scales like 1.3 or 1.6 distort
        // button bezels (stretching height and shrinking width). Rasterize at integer 1x or 2x and let CG scale it.
        let rawScale = hypot(Double(ctm.a), Double(ctm.b))
        let scale = rawScale <= 1.05 ? 1.0 : 2.0
        if Self.isKept(rect, in: context), let cached = cachedControlBitmap(control, in: rect, scale: scale) {
            context.saveGState()
            context.translateBy(x: rect.x + cached.place.minX, y: rect.y + cached.place.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(cached.image, in: CGRect(origin: .zero, size: cached.place.size))
            context.restoreGState()
            return
        }

        drawControlDirect(control, in: rect, context: context)
    }

    /// Draws the bezel of a button with `draw`, which is shaded when the button is on in a window that is not key: AppKit
    /// only draws it so in a window of the screen.
    private func shadingIfInactive(_ control: RenderControl, in rect: RenderRect, context: CGContext, draw: () -> Void) {
        guard control.isOn, control.isEnabled, !control.isActive else { return draw() }
        context.saveGState()
        defer { context.restoreGState() }
        if control.isDark {
            // There the bezel is a veil of white, twice as thick when the button is on.
            draw()
            draw()
            context.setAlpha(0.46)
            draw()
        } else {
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            draw()
            context.setBlendMode(.sourceAtop)
            context.setFillColor(gray: 0, alpha: 0.1)
            context.fill(CGRect(x: rect.x - 8, y: rect.y - 8, width: rect.width + 16, height: rect.height + 16))
            context.endTransparencyLayer()
        }
    }

    private func drawControlDirect(_ control: RenderControl, in rect: RenderRect, context: CGContext) {
        guard rect.width > 0, rect.height > 0 else { return }
        let appearance = NSAppearance(named: control.isDark ? .darkAqua : .aqua) ?? NSAppearance.currentDrawing()
        let graphics = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        defer { NSGraphicsContext.restoreGraphicsState() }
        // A view outside any window draws as in the key window; one in a window that is not key, as inactive.
        let view = control.isActive ? ControlCanvas.active : ControlCanvas.inactive
        appearance.performAsCurrentDrawingAppearance {
            // Only one of its bezels grows with what is in it.
            let isTall = control.kind == .pushButton && rect.height > control.size.pushButtonHeight
            switch control.kind {
            case .pushButton:
                // A prominent button has the accent, or its tint, as the color of its bezel, and one that is on, a bezel
                // of its own: the cell of a button keeps that color, which a cell alone has no place for.
                let button = NSButton(title: "", target: nil, action: nil)
                button.setIsOn(control)
                button.bezelStyle = isTall ? .flexiblePush : .push
                button.controlSize = control.size.appKit
                button.isEnabled = control.isEnabled
                if control.isProminent {
                    button.bezelColor = control.tint.map {
                        NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: $0.alpha)
                    } ?? .controlAccentColor
                }
                guard let cell = button.cell as? NSButtonCell else { return }
                cell.isHighlighted = control.isPressed
                // The cell keeps margins around its bezel: the rectangle is where the bezel itself goes.
                let margins = control.size.pushButtonMargins
                let frame = isTall ? control.size.tallButtonFrame(rect)
                    : NSRect(x: rect.x - margins.horizontal, y: rect.y + margins.top,
                             width: rect.width + 2 * margins.horizontal, height: rect.height)
                view.addSubview(button)
                defer { button.removeFromSuperview() }
                shadingIfInactive(control, in: rect, context: context) { cell.drawBezel(withFrame: frame, in: view) }
            case .circularButton:
                let button = NSButton(title: "", target: nil, action: nil)
                button.setIsOn(control)
                button.bezelStyle = .circular
                button.controlSize = control.size.appKit
                button.isEnabled = control.isEnabled
                if control.isProminent {
                    button.bezelColor = control.tint.map {
                        NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: $0.alpha)
                    } ?? .controlAccentColor
                }
                guard let cell = button.cell as? NSButtonCell else { return }
                cell.isHighlighted = control.isPressed
                view.addSubview(button)
                defer { button.removeFromSuperview() }
                // The cell keeps three points around the circle.
                let frame = NSRect(x: rect.x - 3, y: rect.y - 3, width: rect.width + 6, height: rect.height + 6)
                shadingIfInactive(control, in: rect, context: context) { cell.drawBezel(withFrame: frame, in: view) }
            case .checkbox, .radio:
                let cell = NSButtonCell(textCell: "")
                cell.setButtonType(control.kind == .radio ? .radio : .switch)
                cell.imagePosition = .imageOnly
                cell.controlSize = control.size.appKit
                cell.allowsMixedState = control.isMixed
                cell.state = control.isMixed ? .mixed : control.isOn ? .on : .off
                cell.isEnabled = control.isEnabled
                cell.isHighlighted = control.isPressed
                // The cell is larger than the box it draws, which sits in its middle.
                let size = cell.cellSize
                let frame = NSRect(x: rect.x + (rect.width - size.width) / 2,
                                   y: rect.y + (rect.height - size.height) / 2 + control.size.stepperOffset,
                                   width: size.width, height: size.height)
                cell.draw(withFrame: frame, in: view)
            case .slider:
                // A slider draws through its view, which also keeps its fill color.
                let slider = NSSlider(value: min(1, max(0, control.value)), minValue: 0, maxValue: 1, target: nil, action: nil)
                slider.appearance = appearance
                slider.controlSize = control.size.appKit
                slider.isEnabled = control.isEnabled
                if control.tickMarks > 1 {
                    slider.numberOfTickMarks = control.tickMarks
                    slider.allowsTickMarkValuesOnly = true
                    slider.tickMarkPosition = .below
                }
                if let tint = control.tint {
                    slider.trackFillColor = NSColor(srgbRed: tint.red, green: tint.green, blue: tint.blue, alpha: tint.alpha)
                }
                guard let cell = slider.cell as? NSSliderCell else { return }
                cell.isHighlighted = control.isPressed
                // The cell is taller than its bar, which sits in its middle.
                let height = cell.cellSize.height
                slider.frame = NSRect(x: 0, y: 0, width: rect.width, height: height)
                view.addSubview(slider)
                defer { slider.removeFromSuperview() }
                context.saveGState()
                context.translateBy(x: rect.x, y: rect.y + (rect.height - height) / 2 + control.size.sliderOffset)
                slider.displayIgnoringOpacity(slider.bounds, in: graphics)
                context.restoreGState()
            case .stepper:
                // A stepper draws through its view, at its own size, which fills the rectangle.
                let stepper = NSStepper(frame: NSRect(x: 0, y: 0, width: rect.width, height: rect.height))
                stepper.appearance = appearance
                stepper.controlSize = control.size.appKit
                stepper.isEnabled = control.isEnabled
                // AppKit's NSStepperCell.isHighlighted always highlights the bottom arrow regardless of which
                // half was clicked; Stepper renders the exact pressed half overlay itself.
                stepper.cell?.isHighlighted = false
                view.addSubview(stepper)
                defer { stepper.removeFromSuperview() }
                context.saveGState()
                context.translateBy(x: rect.x, y: rect.y + control.size.stepperOffset)
                stepper.displayIgnoringOpacity(stepper.bounds, in: graphics)
                context.restoreGState()
            case .switch:
                let toggle = NSSwitch(frame: NSRect(x: 0, y: 0, width: rect.width, height: rect.height))
                toggle.appearance = appearance
                toggle.controlSize = control.size.appKit
                toggle.state = control.isOn ? .on : .off
                toggle.isEnabled = control.isEnabled
                view.addSubview(toggle)
                defer { toggle.removeFromSuperview() }
                context.saveGState()
                // The switch draws a point above its frame; this puts it where AppKit shows it in a window.
                context.translateBy(x: rect.x, y: rect.y + 1)
                toggle.displayIgnoringOpacity(toggle.bounds, in: graphics)
                context.restoreGState()
            case .textField, .textFieldRounded:
                // A text field bezel is drawn by hand: a real NSTextField leaves only its shadow outside an on screen
                // window, and SwiftUI sizes its fields tighter than the AppKit intrinsic metrics anyway.
                drawTextField(control, in: rect, context: context)
            case .segmentedPicker:
                let count = max(1, control.segments)
                let momentary = control.selectedSegment < 0
                let segmented = NSSegmentedControl(labels: Array(repeating: "", count: count),
                                                   trackingMode: momentary ? .momentary : .selectOne,
                                                   target: nil, action: nil)
                segmented.segmentStyle = .rounded
                segmented.controlSize = control.size.appKit
                segmented.isEnabled = control.isEnabled
                if !momentary {
                    segmented.selectedSegment = min(control.selectedSegment, count - 1)
                }
                let margins = control.size.segmentedMargins
                let widths = control.segmentWidths.count == count
                    ? control.segmentWidths
                    : Array(repeating: ((rect.width + 1 - 2 * margins.ends) / Double(count)).rounded(.down), count: count)
                for index in 0..<count {
                    // A cell adds the line to a segment, and three and two points to those at the ends.
                    let atEnds = (index == 0 ? 1.0 : 0) + (index == count - 1 ? 1 : 0)
                    segmented.setWidth(max(1, widths[index] - 1 + atEnds * (margins.left + margins.ends - 3)), forSegment: index)
                }
                guard let cell = segmented.cell as? NSSegmentedCell else { return }
                let frame = NSRect(x: rect.x - margins.left, y: rect.y + margins.top,
                                   width: rect.width + margins.left * 2, height: rect.height)
                view.addSubview(segmented)
                defer { segmented.removeFromSuperview() }
                cell.draw(withFrame: frame, in: view)
            case .popupButton, .pullDownButton:
                let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: rect.width, height: rect.height),
                                          pullsDown: control.kind == .pullDownButton)
                popup.controlSize = control.size.appKit
                popup.isEnabled = control.isEnabled
                popup.addItem(withTitle: "")
                guard let cell = popup.cell as? NSPopUpButtonCell else { return }
                cell.isHighlighted = control.isPressed
                if !control.showsIndicator { cell.arrowPosition = .noArrow }
                var margins = control.kind == .pullDownButton ? control.size.pullDownMargins : control.size.popupMargins
                // Without its arrow the cell draws its border further in.
                if !control.showsIndicator { margins.left += 4; margins.right += 3 }
                let frame = NSRect(x: rect.x - margins.left, y: rect.y + margins.top,
                                   width: rect.width + margins.left + margins.right, height: rect.height)
                view.addSubview(popup)
                defer { popup.removeFromSuperview() }
                cell.draw(withFrame: frame, in: view)
            }
        }
        if let tint = control.tint, control.showsAccent,
           control.kind == .checkbox || control.kind == .radio || control.kind == .switch || control.kind == .popupButton || control.kind == .pullDownButton {
            recolor(control, in: rect, with: tint, context: context)
        }
    }

    /// Draws the bezel of a line text field with the colors measured from SwiftUI on the Mac over five backgrounds. A real
    /// NSTextField leaves only its shadow outside an on screen window, so the bezel is drawn by hand: in the light
    /// appearance a white field inside a shadow, darker at the bottom; in the dark one a translucent field with a line
    /// around, a shadow at the top and a lighter bottom edge. What is around it leaves a point free at its sides.
    private func drawTextField(_ control: RenderControl, in rect: RenderRect, context: CGContext) {
        let isRounded = control.kind == .textFieldRounded, isEnabled = control.isEnabled
        let corner: Double = switch control.size {
        case .mini: 3
        case .small: 4
        case .regular: 5
        case .large: 6
        }
        func shade(_ value: Double, _ alpha: Double) -> CGColor {
            CGColor(srgbRed: value, green: value, blue: value, alpha: alpha)
        }
        func outline(_ rect: CGRect, radius: Double) -> CGPath {
            let radius = isRounded ? max(0, min(radius, rect.width / 2, rect.height / 2)) : 0
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        func fill(_ paths: CGPath..., with color: CGColor) {
            for path in paths { context.addPath(path) }
            context.setFillColor(color)
            context.fillPath(using: .evenOdd)
        }
        let outer = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        guard control.isDark else {
            let field = outer.insetBy(dx: 1, dy: 1), white = outline(field, radius: corner)
            let border = isEnabled ? 0.079 : 0.02, bottom = isEnabled ? 0.24 : 0.107
            if isRounded {
                fill(outline(outer, radius: corner + 1), white, with: shade(0, border))
                // The shadow is the field again, a point lower.
                context.saveGState()
                context.addRect(outer.insetBy(dx: -1, dy: -1))
                context.addPath(white)
                context.clip(using: .evenOdd)
                fill(outline(field.offsetBy(dx: 0, dy: 1), radius: corner), with: shade(0, 1 - (1 - bottom) / (1 - border)))
                context.restoreGState()
            } else {
                context.setFillColor(shade(0, border))
                context.fill([CGRect(x: field.minX, y: outer.minY, width: field.width, height: 1),
                              CGRect(x: outer.minX, y: field.minY, width: 1, height: field.height),
                              CGRect(x: field.maxX, y: field.minY, width: 1, height: field.height)])
                context.setFillColor(shade(0, bottom))
                context.fill(CGRect(x: field.minX, y: field.maxY, width: field.width, height: 1))
                // The corners are barely rounded: their pixel takes a lighter wash of the border.
                context.setFillColor(shade(0, isEnabled ? 0.047 : 0.012))
                for x in [outer.minX, field.maxX] {
                    for y in [outer.minY, field.maxY] { context.fill(CGRect(x: x, y: y, width: 1, height: 1)) }
                }
            }
            fill(white, with: shade(1, isEnabled ? 1 : 0.502))
            return
        }
        // All of a disabled one is drawn fainter.
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(isEnabled ? 1 : 0.455)
        context.beginTransparencyLayer(in: outer, auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        let field = outer.insetBy(dx: 1, dy: 0), all = outline(field, radius: corner)
        func rows(_ from: Double, _ amounts: [Double], step: Double, in place: CGRect, _ value: Double) {
            for (index, amount) in amounts.enumerated() {
                context.setFillColor(shade(value, amount))
                context.fill(CGRect(x: place.minX, y: from + step * Double(index), width: place.width, height: 1))
            }
        }
        context.addPath(all)
        context.clip()
        context.setFillColor(shade(1, 0.051))
        context.fill(field)
        let top = Double(field.minY), last = Double(field.maxY) - 1
        // The shadow of the top.
        rows(top + 1, [0.056, 0.013], step: 1, in: field, 0)
        // The line around, darker at the top and white at the bottom.
        context.addPath(all)
        context.addPath(outline(field.insetBy(dx: 1, dy: 1), radius: corner - 1))
        context.clip(using: .evenOdd)
        let shadow = isRounded ? [0.097, 0.03, 0.06, 0.063, 0.042, 0.025] : [0.097, 0.028, 0.045]
        let light = isRounded ? [0.219, 0.219, 0.219, 0.17, 0.092, 0.063] : [0.219]
        rows(top, shadow, step: 1, in: field, 0)
        rows(top, isRounded ? [0.103, 0.08, 0.08, 0.09, 0.07, 0.061] : [0.103], step: 1, in: field, 1)
        rows(last, light, step: -1, in: field, 1)
        let start = top + (isRounded ? 6 : 1), end = last - Double(light.count) + 1
        if end > start {
            let middle = CGRect(x: field.minX, y: start, width: field.width, height: end - start)
            for (value, amount) in [(0.0, 0.0123), (1.0, 0.058)] {
                context.setFillColor(shade(value, amount))
                context.fill(middle)
            }
        }
    }

    /// AppKit draws controls in the system accent color only. A tint takes its place: over the part in the accent, the
    /// hue and saturation of the tint replace those of the drawing, which keeps its lightness, so white stays white.
    private func recolor(_ control: RenderControl, in rect: RenderRect, with tint: RenderColor, context: CGContext) {
        let bounds = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        let shape: CGRect
        let radius: Double
        switch control.kind {
        case .pushButton, .slider, .stepper, .textField, .textFieldRounded, .segmentedPicker:
            shape = bounds
            radius = 5
        case .checkbox:
            shape = bounds
            radius = min(rect.width, rect.height) * 0.22
        case .radio, .circularButton:
            shape = bounds
            radius = min(rect.width, rect.height) / 2
        case .switch:
            // Cover the full switch capsule (including top edge) while excluding the circular knob
            // so the knob stays neutral white/light-gray instead of picking up the tint color.
            let capsule = CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2,
                                 cornerHeight: bounds.height / 2, transform: nil)
            let knobInset = 1.5
            let knobDiameter = max(1, bounds.height - knobInset * 2)
            let knobX = control.isOn ? (bounds.maxX - knobDiameter - knobInset) : (bounds.minX + knobInset)
            let knobRect = CGRect(x: knobX, y: bounds.minY + knobInset, width: knobDiameter, height: knobDiameter)
            let mask = CGMutablePath()
            mask.addPath(capsule)
            mask.addEllipse(in: knobRect)
            context.saveGState()
            context.addPath(mask)
            context.clip(using: .evenOdd)
            context.setBlendMode(.color)
            context.setFillColor(tint.cgColor)
            context.fill(bounds)
            context.restoreGState()
            return
        case .popupButton, .pullDownButton:
            // Only the chevron badge at the trailing edge carries the accent color.
            let badge = min(rect.width, rect.height)
            shape = CGRect(x: bounds.maxX - badge, y: bounds.minY, width: badge, height: bounds.height)
            radius = 4
        }
        context.saveGState()
        context.addPath(CGPath(roundedRect: shape, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.setBlendMode(.color)
        context.setFillColor(tint.cgColor)
        context.fill(shape)
        context.restoreGState()
    }

    private struct TextLayoutCacheKey: Hashable {
        let text: RenderText
        let resolvedColor: RenderColor
        let width: Int
        let height: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.width == rhs.width && lhs.height == rhs.height && lhs.resolvedColor == rhs.resolvedColor && lhs.text == rhs.text
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(text.string)
            hasher.combine(text.fontSize)
            hasher.combine(text.weight)
            hasher.combine(text.runs.count)
            hasher.combine(resolvedColor)
            hasher.combine(width)
            hasher.combine(height)
        }
    }

    private final class CachedTextLayout {
        struct UnderlineKey: Hashable {
            let line, gradient, scale, x, y: Int
        }
        let lines: RenderTextLayout.Lines
        /// The pictures of the lines under the letters of each line, for the pixels they fall on; nil when it has none.
        var underlines: [UnderlineKey: CGImage?] = [:]
        /// Cached strips keyed by `Int((scale * 100).rounded())`.
        var stripsByScale: [Int: [RenderTextLayout.Strip]] = [:]
        let layout: RenderTextLayout
        /// Where the text is drawn, from its corner.
        let ink: CGRect
        let color: CGColor
        /// Its letters as runs of glyphs, for what draws them itself.
        lazy var glyphRuns = layout.glyphRuns(of: lines, color: color)
        lazy var gradientFills = layout.gradientFills(of: lines)
        lazy var inlinePictures = layout.inlinePictures(of: lines)
        lazy var underlinePasses: [[Int]] = lines.map { layout.underlineGradients(in: $0.line) }
        lazy var lineWidths: [Double] = lines.map { CTLineGetTypographicBounds($0.line, nil, nil, nil) }

        func strips(for scale: Double) -> [RenderTextLayout.Strip] {
            let key = Int((scale * 100).rounded())
            if let kept = stripsByScale[key] { return kept }
            let made = layout.strips(of: lines, color: color, scale: scale)
            stripsByScale[key] = made
            return made
        }

        init(_ layout: RenderTextLayout, width: Double, color: CGColor) {
            self.layout = layout
            self.color = color
            lines = layout.lines(width: width)
            ink = layout.ink(of: lines)
        }
    }

    /// The letters of `text` laid out in `rect` as they are drawn here, from the corner of `rect`, and the width they are
    /// cut at; nil when the text has more than letters.
    func glyphRuns(of text: RenderText, in rect: RenderRect) -> (runs: [RenderTextLayout.GlyphRun], cut: Double?)? {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return ([], nil) }
        return layout(for: text, in: rect).glyphRuns
    }

    /// The inline images of `text` laid out in `rect`, from the corner of `rect`.
    func inlinePictures(of text: RenderText, in rect: RenderRect) -> [RenderTextLayout.InlinePicture] {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty, text.runs.contains(where: { $0.image != nil }) else { return [] }
        let found = layout(for: text, in: rect)
        return found.layout.inlinePictures(of: found.lines)
    }

    /// The gradients over the letters of `text` laid out in `rect`, from the corner of `rect`.
    func gradientFills(of text: RenderText, in rect: RenderRect) -> [(index: Int, paint: RenderPaint, area: CGRect)] {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty, text.gradient != nil || text.runs.contains(where: { $0.gradient != nil })
        else { return [] }
        let found = layout(for: text, in: rect)
        return found.layout.gradientFills(of: found.lines)
    }

    /// What goes with the letters of `text` laid out in `rect`, as it is drawn here under `matrix`: the backgrounds and the
    /// lines through them, from the corner of `rect`, and the pictures of the lines under them of each line, where they
    /// go. Nil when the lines under them cannot be drawn so.
    func decorations(of text: RenderText, in rect: RenderRect, matrix: CGAffineTransform)
        -> (strips: [RenderTextLayout.Strip], underlines: [(line: Int, gradient: Int, image: CGImage, place: RenderRect)])? {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty,
              text.isUnderlined || text.isStrikethrough
                || text.runs.contains(where: { $0.background != nil || $0.isUnderlined == true || $0.isStrikethrough == true })
        else { return ([], []) }
        let found = layout(for: text, in: rect)
        let scale = max(hypot(matrix.a, matrix.b), hypot(matrix.c, matrix.d))
        let strips = found.layout.strips(of: found.lines, color: found.color, scale: scale)
        guard text.isUnderlined || text.runs.contains(where: { $0.isUnderlined == true }) else { return (strips, []) }
        guard scale > 0 else { return nil }
        let isAxisAligned = matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0
        var underlines: [(line: Int, gradient: Int, image: CGImage, place: RenderRect)] = []
        for (number, shown) in found.lines.enumerated() {
            let passes = found.layout.underlineGradients(in: shown.line)
            guard !passes.isEmpty else { continue }
            let phase: (x: Double, y: Double)
            let left: Double, top: Double
            if isAxisAligned {
                // In the pixels they fall on: whole ones, and the part of one the line starts at.
                let x = matrix.a * (rect.x + shown.origin.x) + matrix.tx, y = matrix.d * (rect.y + shown.origin.y) + matrix.ty
                phase = (x: x - x.rounded(.down), y: y - y.rounded(.down))
                left = (x.rounded(.down) - 2 - matrix.tx) / matrix.a
                top = (y.rounded(.down) - 2 - matrix.ty) / matrix.d
            } else {
                phase = (0, 0)
                left = rect.x + shown.origin.x - 2 / scale
                top = rect.y + shown.origin.y - 2 / scale
            }
            for gradient in passes {
                let key = CachedTextLayout.UnderlineKey(line: number, gradient: gradient, scale: Int((scale * 100).rounded()),
                                                        x: Int((phase.x * 16).rounded()), y: Int((phase.y * 16).rounded()))
                let image: CGImage
                if let kept = found.underlines[key] {
                    guard let kept else { continue }
                    image = kept
                } else {
                    // Lines under letters that cannot be drawn alone are drawn with them, apart.
                    guard let alone = found.layout.underlines(of: found.lines, line: number, color: found.color, gradient: gradient),
                          let picture = Self.picture(of: alone, width: CTLineGetTypographicBounds(shown.line, nil, nil, nil),
                                                     below: shown.bottom - shown.origin.y, scale: scale,
                                                     phase: (Double(key.x) / 16, Double(key.y) / 16)) else { return nil }
                    found.underlines[key] = picture
                    image = picture
                }
                underlines.append((number, gradient, image, RenderRect(x: left, y: top, width: Double(image.width) / scale,
                                                                       height: Double(image.height) / scale)))
            }
        }
        return (strips, underlines)
    }

    /// Single-lookup text layout data for Skia: resolves `layout(for:in:)` once and computes only what the text uses.
    func textDrawing(of text: RenderText, in rect: RenderRect, matrix: CGAffineTransform) -> (
        runs: [RenderTextLayout.GlyphRun],
        cut: Double?,
        gradients: [(index: Int, paint: RenderPaint, area: CGRect)],
        inlinePictures: [RenderTextLayout.InlinePicture],
        strips: [RenderTextLayout.Strip],
        underlines: [(line: Int, gradient: Int, image: CGImage, place: RenderRect)]
    )? {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else {
            return ([], nil, [], [], [], [])
        }
        let found = layout(for: text, in: rect)
        guard let laid = found.glyphRuns else { return nil }
        let hasRuns = !text.runs.isEmpty
        let hasGradients = text.gradient != nil || (hasRuns && text.runs.contains(where: { $0.gradient != nil }))
        let gradients = hasGradients ? found.gradientFills : []
        let hasInlines = hasRuns && text.runs.contains(where: { $0.image != nil })
        let inlinePictures = hasInlines ? found.inlinePictures : []
        let hasUnderlines = text.isUnderlined || (hasRuns && text.runs.contains(where: { $0.isUnderlined == true }))
        let hasDecorations = hasUnderlines || text.isStrikethrough
            || (hasRuns && text.runs.contains(where: { $0.background != nil || $0.isStrikethrough == true }))
        guard hasDecorations else {
            return (laid.runs, laid.cut, gradients, inlinePictures, [], [])
        }
        let scale = max(hypot(matrix.a, matrix.b), hypot(matrix.c, matrix.d))
        let strips = found.strips(for: scale)
        guard hasUnderlines else {
            return (laid.runs, laid.cut, gradients, inlinePictures, strips, [])
        }
        guard scale > 0 else { return nil }
        let isAxisAligned = matrix.b == 0 && matrix.c == 0 && matrix.a > 0 && matrix.d > 0
        let allPasses = found.underlinePasses
        var underlines: [(line: Int, gradient: Int, image: CGImage, place: RenderRect)] = []
        for (number, shown) in found.lines.enumerated() {
            let passes = allPasses[number]
            guard !passes.isEmpty else { continue }
            let phase: (x: Double, y: Double)
            let left: Double, top: Double
            if isAxisAligned {
                let x = matrix.a * (rect.x + shown.origin.x) + matrix.tx, y = matrix.d * (rect.y + shown.origin.y) + matrix.ty
                phase = (x: x - x.rounded(.down), y: y - y.rounded(.down))
                left = (x.rounded(.down) - 2 - matrix.tx) / matrix.a
                top = (y.rounded(.down) - 2 - matrix.ty) / matrix.d
            } else {
                phase = (0, 0)
                left = rect.x + shown.origin.x - 2 / scale
                top = rect.y + shown.origin.y - 2 / scale
            }
            let scaleKey = Int((scale * 100).rounded())
            let pxKey = Int((phase.x * 16).rounded()), pyKey = Int((phase.y * 16).rounded())
            for gradient in passes {
                let key = CachedTextLayout.UnderlineKey(line: number, gradient: gradient, scale: scaleKey, x: pxKey, y: pyKey)
                let image: CGImage
                if let kept = found.underlines[key] {
                    guard let kept else { continue }
                    image = kept
                } else {
                    guard let alone = found.layout.underlines(of: found.lines, line: number, color: found.color, gradient: gradient),
                          let picture = Self.picture(of: alone, width: found.lineWidths[number],
                                                     below: shown.bottom - shown.origin.y, scale: scale,
                                                     phase: (Double(key.x) / 16, Double(key.y) / 16)) else { return nil }
                    found.underlines[key] = picture
                    image = picture
                }
                underlines.append((number, gradient, image, RenderRect(x: left, y: top, width: Double(image.width) / scale,
                                                                       height: Double(image.height) / scale)))
            }
        }
        return (laid.runs, laid.cut, gradients, inlinePictures, strips, underlines)
    }

    /// `line` drawn in a bitmap at `scale`, standing on a baseline 2 pixels and `phase.y` of one from its top, and starting
    /// 2 pixels and `phase.x` of one from its left: as wide as `width` and as deep as `below` under the baseline.
    private static func picture(of line: CTLine, width: Double, below: Double, scale: Double, phase: (x: Double, y: Double)) -> CGImage? {
        let pixels = (width: Int((width * scale).rounded(.up)) + 6, height: Int((max(below, 1) * scale + 3).rounded(.up)) + 4)
        guard scale > 0, pixels.width < 16384, pixels.height < 4096,
              let bitmap = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: pixels.width * 4,
                                     space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.scaleBy(x: scale, y: scale)
        // The y axis goes up.
        bitmap.textPosition = CGPoint(x: (2 + phase.x) / scale, y: (Double(pixels.height) - 2 - phase.y) / scale)
        CTLineDraw(line, bitmap)
        return bitmap.makeImage()
    }

    /// The picture of `image` as it is drawn here in `rect` under `matrix`, and where it goes: `rect`, or the pixels a
    /// symbol drawn for the very pixels it falls on takes, when `isExact`; those of the target, after `matrix`, when it is
    /// also `isInDevice`, as for symbols turned. Nil for symbols and named images this renderer is given.
    func picture(of image: RenderImage, in rect: RenderRect, matrix: CGAffineTransform)
        -> (image: CGImage, place: RenderRect, isExact: Bool, isInDevice: Bool)? {
        switch image.source {
        case .encoded, .file, .bitmap:
            return (imageResolver?(image.source) ?? Self.decoded(image.source)).map { ($0, rect, false, false) }
        case .named, .systemSymbol:
            guard imageResolver?(image.source) == nil else { return nil }
            if let (drawn, place, isInPixels) = Self.symbol(image, in: rect, matrix: matrix, resolvingColors: textColorResolver) {
                return (drawn, place, true, isInPixels)
            }
            return resolve(image, size: rect, matrix: matrix).map { ($0, rect, false, false) }
        }
    }

    /// `color` as this renderer draws it.
    func resolved(_ color: RenderColor) -> RenderColor { textColorResolver(color) }

    /// So many texts.
    private static let textLayoutCache = DrawingCache<TextLayoutCacheKey, CachedTextLayout>(limit: 4096)

    /// The lines of `text` as they are drawn in `rect`.
    private func layout(for text: RenderText, in rect: RenderRect) -> CachedTextLayout {
        let resolvedColor = textColorResolver(text.color)
        func build() -> CachedTextLayout {
            // Only made when it is laid out.
            let color = resolvedColor.cgColor
            let (layout, width) = RenderTextLayout.placed(text, width: rect.width, height: rect.height, color: color,
                                                          resolve: textColorResolver)
            return CachedTextLayout(layout, width: width, color: color)
        }
        // The colors of the parts are not in the key.
        guard keepsColors || text.runs.isEmpty else { return build() }
        let key = TextLayoutCacheKey(
            text: text,
            resolvedColor: resolvedColor,
            width: Int((rect.width * 4).rounded()),
            height: Int((rect.height * 4).rounded())
        )
        if let cached = Self.textLayoutCache[key] { return cached }
        let layout = build()
        Self.textLayoutCache.keep(layout, for: key, cost: 1)
        return layout
    }

    private func draw(_ text: RenderText, in rect: RenderRect, context: CGContext) {
        guard rect.width > 0, rect.height > 0, !text.string.isEmpty else { return }
        let found = layout(for: text, in: rect)
        context.saveGState()
        context.translateBy(x: rect.x, y: rect.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        found.layout.draw(found.lines, in: context, color: textColorResolver(text.color).cgColor) { paint, context in
            try? draw(paint, in: context)
        }
        context.restoreGState()
    }

    /// A part of an image cut in slices: the pixels it takes, where it goes from the upper left corner of the rectangle,
    /// with y down, and the size of each tile when it repeats.
    struct ImagePart {
        var source: CGRect
        var area: CGRect
        var tile: CGSize?
    }

    /// The parts of an image of `width` by `height` pixels that fill a rectangle of `size`, keeping or repeating the
    /// parts `slices` say.
    static func parts(width: Int, height: Int, _ slices: RenderImage.Slices, size: CGSize) -> [ImagePart] {
        guard slices.width > 0, slices.height > 0 else { return [] }
        /// Where each of the three parts of a side starts and ends, in the image and in the rectangle.
        func spans(_ first: Double, _ last: Double, natural: Double, length: Double) -> [(from: ClosedRange<Double>, to: ClosedRange<Double>)] {
            let start = min(max(first, 0), natural), end = max(natural - max(last, 0), start)
            // Edges that do not fit share the room there is.
            let edges = start + natural - end
            let scale = edges > length && edges > 0 ? length / edges : 1
            let low = start * scale, high = max(length - (natural - end) * scale, low)
            return [(0...start, 0...low), (start...end, low...high), (end...natural, high...length)]
        }
        let columns = spans(slices.left, slices.right, natural: slices.width, length: size.width)
        let rows = spans(slices.top, slices.bottom, natural: slices.height, length: size.height)
        let scaleX = Double(width) / slices.width, scaleY = Double(height) / slices.height
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        var parts: [ImagePart] = []
        for row in rows {
            for column in columns {
                let cut = CGRect(x: column.from.lowerBound * scaleX, y: row.from.lowerBound * scaleY,
                                 width: (column.from.upperBound - column.from.lowerBound) * scaleX,
                                 height: (row.from.upperBound - row.from.lowerBound) * scaleY)
                let w = column.to.upperBound - column.to.lowerBound, h = row.to.upperBound - row.to.lowerBound
                guard cut.width > 0, cut.height > 0, w > 0, h > 0 else { continue }
                // Whole pixels, as a picture is cut.
                let source = cut.integral.intersection(whole)
                guard !source.isEmpty else { continue }
                parts.append(ImagePart(source: source, area: CGRect(x: column.to.lowerBound, y: row.to.lowerBound, width: w, height: h),
                                       tile: slices.tiles ? CGSize(width: column.from.upperBound - column.from.lowerBound,
                                                                   height: row.from.upperBound - row.from.lowerBound) : nil))
            }
        }
        return parts
    }

    /// Draws an image in a rectangle whose origin is at its bottom, keeping or repeating the parts its slices say.
    private static func draw(_ image: CGImage, _ slices: RenderImage.Slices?, in rect: CGRect, context: CGContext) {
        guard let slices, slices.width > 0, slices.height > 0 else { return context.draw(image, in: rect) }
        for part in parts(width: image.width, height: image.height, slices, size: rect.size) {
            guard let cut = image.cropping(to: part.source) else { continue }
            // The rows of the image go down and the ones of the context up.
            let area = CGRect(x: rect.minX + part.area.minX, y: rect.maxY - part.area.maxY,
                              width: part.area.width, height: part.area.height)
            guard let tile = part.tile else { context.draw(cut, in: area); continue }
            context.saveGState()
            context.clip(to: area)
            // The first tile is at the top left corner.
            context.draw(cut, in: CGRect(x: area.minX, y: area.maxY - tile.height, width: tile.width, height: tile.height),
                         byTiling: true)
            context.restoreGState()
        }
    }

    private struct SymbolCacheKey: Hashable {
        let name: String
        let pointSize: UInt64
        let tint: RenderColor?
        let mode: RenderSymbolMode
        let weight: Double?
        let scale: RenderSymbolScale
        let variableValue: Double?
        let width: Int
        let height: Int
        let scaleX: Int
        let scaleY: Int
    }

    private static let symbolImageCache = DrawingCache<SymbolCacheKey, CGImage>(limit: 16 << 20)

    private struct NamedCacheKey: Hashable {
        let name: String
        let bundlePath: String?
        let width, height, scaleX, scaleY: Int
    }
    private static let namedImageCache = DrawingCache<NamedCacheKey, CGImage>(limit: 16 << 20)
    private static let decodedImageCache = DrawingCache<RenderImage.Source, CGImage>(limit: 32 << 20)

    private struct OutlineKey: Hashable {
        let model: SymbolModel.Key
        let tint: RenderColor
        let place: [Int32]
    }

    private nonisolated static let outlineLock = NSLock()
    private nonisolated static let outlineCache = DrawingCache<OutlineKey, CGImage>(limit: 24 << 20)

    /// A symbol drawn for the very pixels it falls on, and where that image goes: in the space of the context, or in the
    /// pixels of the device for one that is turned.
    private nonisolated static func symbol(_ image: RenderImage, in rect: RenderRect, matrix: CGAffineTransform,
                                           resolvingColors resolved: (RenderColor) -> RenderColor) -> (CGImage, RenderRect, isInPixels: Bool)? {
        guard let part = image.symbolInk, image.slices == nil,
              case let .systemSymbol(name, _, tint, mode) = image.source else { return nil }
        let ink = CGRect(x: rect.x + part.x * rect.width, y: rect.y + part.y * rect.height,
                         width: part.width * rect.width, height: part.height * rect.height)
        let scale = CGSize(width: hypot(matrix.a, matrix.b), height: hypot(matrix.c, matrix.d))
        let pixels = CGSize(width: ink.width * scale.width, height: ink.height * scale.height)
        guard pixels.width > 0, pixels.height > 0, pixels.width < 4096, pixels.height < 4096 else { return nil }
        let color = resolved(tint ?? .black)
        let colors: RenderSymbolMode = if case let .palette(all) = mode { .palette(all.map(resolved)) } else { mode }
        let model = SymbolModel.Key(name: name, weight: image.symbolWeight ?? 400, scale: image.symbolScale, variableValue: image.symbolVariableValue,
                                    colors: colors, tint: mode == .hierarchical || mode == .multicolor ? color : nil, isDark: image.isDark)
        // Places closer than a part of a pixel nobody tells apart share their image.
        func step(_ value: Double) -> Int32 { Int32((value * 32).rounded()) }
        func drawn(_ place: [Int32], _ draw: (SymbolModel) -> CGImage?) -> CGImage? {
            let key = OutlineKey(model: model, tint: color, place: place)
            outlineLock.lock()
            defer { outlineLock.unlock() }
            if let known = Self.outlineCache[key] { return known }
            guard var source = SymbolModel.model(for: model) else { return nil }
            if !source.suffices(pixels), let large = source.enlarged(model, for: pixels) { source = large }
            guard let made = draw(source) else { return nil }
            Self.outlineCache.keep(made, for: key, cost: made.byteCount)
            return made
        }
        guard matrix.b == 0, matrix.c == 0 else {
            let bounds = ink.applying(matrix).insetBy(dx: 0.01, dy: 0.01).integral
            let origin = CGPoint(x: ink.minX, y: ink.minY).applying(matrix)
            let corner = CGPoint(x: origin.x - bounds.minX, y: origin.y - bounds.minY)
            let across = CGVector(dx: matrix.a * ink.width, dy: matrix.b * ink.width)
            let down = CGVector(dx: matrix.c * ink.height, dy: matrix.d * ink.height)
            guard let turned = drawn([corner.x, corner.y, across.dx, across.dy, down.dx, down.dy].map { step($0) }, {
                $0.image(corner: corner, across: across, down: down, width: Int(bounds.width), height: Int(bounds.height), tint: color)
            }) else { return nil }
            return (turned, RenderRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), true)
        }
        /// The part of a pixel before the outline, along an axis of the context that may go against the one of the device.
        func start(_ from: Double, _ factor: Double, _ offset: Double) -> Double {
            let place = from * factor + offset
            return factor > 0 ? place - place.rounded(.down) : place.rounded(.up) - place
        }
        let place = [step(start(ink.minX, matrix.a, matrix.tx)), step(start(ink.minY, matrix.d, matrix.ty)),
                     max(1, step(pixels.width)), max(1, step(pixels.height))]
        let outline = CGRect(x: Double(place[0]) / 32, y: Double(place[1]) / 32, width: Double(place[2]) / 32, height: Double(place[3]) / 32)
        let width = (outline.maxX - 0.01).rounded(.up), height = (outline.maxY - 0.01).rounded(.up)
        guard let upright = drawn(place, { $0.image(ink: outline, width: Int(width), height: Int(height), tint: color) }) else { return nil }
        return (upright, RenderRect(x: ink.minX - outline.minX / scale.width, y: ink.minY - outline.minY / scale.height,
                                    width: width / scale.width, height: height / scale.height), false)
    }

    /// Draws a symbol of colors already resolved in a rectangle whose y axis goes down.
    nonisolated static func draw(_ image: RenderImage, in rect: CGRect, in context: CGContext) {
        guard let (drawn, place, isInPixels) = symbol(image, in: RenderRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height),
                                                      matrix: context.ctm, resolvingColors: { $0 }) else { return }
        context.saveGState()
        if isInPixels { context.concatenate(context.ctm.inverted()) }
        context.translateBy(x: place.x, y: place.y + place.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: place.width, height: place.height))
        context.restoreGState()
    }

    /// Resolves images that can be drawn at any size for the pixels `size` covers in `context`.
    /// The picture of a file, of data or of a bitmap, decoded once.
    private static func decoded(_ source: RenderImage.Source) -> CGImage? {
        switch source {
        case let .encoded(data):
            if let cached = decodedImageCache[source] { return cached }
            guard let decoded = CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { return nil }
            decodedImageCache.keep(decoded, for: source, cost: max(1, decoded.bytesPerRow * decoded.height))
            return decoded
        case let .file(url):
            if let cached = decodedImageCache[source] { return cached }
            guard let decoded = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { return nil }
            decodedImageCache.keep(decoded, for: source, cost: max(1, decoded.bytesPerRow * decoded.height))
            return decoded
        case let .bitmap(bitmap):
            return CFGetTypeID(bitmap.native) == CGImage.typeID ? unsafeDowncast(bitmap.native, to: CGImage.self) : nil
        case .named, .systemSymbol:
            return nil
        }
    }

    private func resolve(_ image: RenderImage, size: RenderRect, matrix ctm: CGAffineTransform) -> CGImage? {
        let sx = max(1, hypot(ctm.a, ctm.b))
        let sy = max(1, hypot(ctm.c, ctm.d))
        let scale = NSAffineTransform()
        scale.scaleX(by: sx, yBy: sy)
        func rasterized(_ image: NSImage?) -> CGImage? {
            var proposed = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            return image?.cgImage(forProposedRect: &proposed, context: nil, hints: [.ctm: scale])
        }
        /// The shape of `mask` filled with a color, at the same pixels.
        func tinted(_ mask: CGImage, _ color: RenderColor) -> CGImage? {
            let area = CGRect(x: 0, y: 0, width: mask.width, height: mask.height)
            guard let bitmap = try? bitmap(area) else { return nil }
            bitmap.clip(to: area, mask: mask)
            bitmap.setFillColor(color.cgColor)
            bitmap.fill(area)
            return bitmap.makeImage()
        }
        let weight = image.symbolWeight
        switch image.source {
        case .encoded, .file, .bitmap:
            return Self.decoded(image.source)
        case let .named(name, bundlePath):
            // Kept, so that what draws it again does not make it again.
            let key = NamedCacheKey(name: name, bundlePath: bundlePath, width: Int((size.width * 4).rounded()),
                                    height: Int((size.height * 4).rounded()), scaleX: Int((sx * 100).rounded()),
                                    scaleY: Int((sy * 100).rounded()))
            if let cached = Self.namedImageCache[key] { return cached }
            let bundle = bundlePath.flatMap(Bundle.init(path:)) ?? .main
            let image = bundle.image(forResource: NSImage.Name(name)) ?? NSImage(named: NSImage.Name(name))
            guard let cg = rasterized(image) else { return nil }
            Self.namedImageCache.keep(cg, for: key, cost: cg.byteCount)
            return cg
        case let .systemSymbol(name, pointSize, tint, mode):
            let resolvedTint = tint.map(textColorResolver)
            let key = SymbolCacheKey(
                name: name,
                pointSize: pointSize.bitPattern,
                tint: resolvedTint,
                mode: mode,
                weight: weight,
                scale: image.symbolScale,
                variableValue: image.symbolVariableValue,
                width: Int((size.width * 4).rounded()),
                height: Int((size.height * 4).rounded()),
                scaleX: Int((sx * 100).rounded()),
                scaleY: Int((sy * 100).rounded())
            )
            if let cached = Self.symbolImageCache[key] {
                return cached
            }
            func nsColor(_ color: RenderColor) -> NSColor {
                let resolved = textColorResolver(color)
                return NSColor(srgbRed: resolved.red, green: resolved.green, blue: resolved.blue, alpha: resolved.alpha)
            }
            var configuration = NSImage.SymbolConfiguration(
                pointSize: pointSize, weight: RenderTextLayout.nsWeight(weight ?? 400), scale: image.symbolScale.native)
            switch mode {
            case .monochrome: break
            case .hierarchical:
                configuration = configuration.applying(.init(hierarchicalColor: nsColor(tint ?? .black)))
            case let .palette(colors):
                configuration = configuration.applying(.init(paletteColors: (colors.isEmpty ? [tint ?? .black] : colors).map(nsColor)))
            case .multicolor:
                configuration = configuration.applying(.preferringMulticolor())
            }
            let symbol = image.symbolVariableValue.map {
                NSImage(systemSymbolName: name, variableValue: $0, accessibilityDescription: nil)
            } ?? NSImage(systemSymbolName: name, accessibilityDescription: nil)
            let image = symbol?.withSymbolConfiguration(configuration)
            guard var cg = rasterized(image) else { return nil }
            // The other modes already carry their colors in the image.
            if mode == .monochrome, let resolvedTint { cg = tinted(cg, resolvedTint) ?? cg }
            Self.symbolImageCache.keep(cg, for: key, cost: cg.byteCount)
            return cg
        }
    }
}

private extension CGContext {
    func apply(_ clip: RoundedClip) {
        addPath(clip.path)
        self.clip()
    }

    /// The whole pixels that `rect` touches, and one more around them.
    func pixels(around rect: CGRect) -> CGRect {
        guard !rect.isEmpty else { return rect }
        return convertToUserSpace(convertToDeviceSpace(rect).insetBy(dx: -1, dy: -1).integral)
    }

    /// What was drawn on a bitmap, with a pixel around it, and where that is from its upper left corner: a clear pixel when
    /// nothing was.
    func drawnPart() -> (image: CGImage, place: CGRect)? {
        guard let data else { return nil }
        var left = width, top = height, right = -1, bottom = -1
        for y in 0..<height {
            let row = (data + y * bytesPerRow).assumingMemoryBound(to: UInt32.self)
            guard let first = (0..<width).first(where: { row[$0] != 0 }) else { continue }
            left = min(left, first)
            right = max(right, (first..<width).last { row[$0] != 0 }!)
            top = min(top, y)
            bottom = y
        }
        if bottom < 0 { (left, top, right, bottom) = (0, 0, 0, 0) }
        left = max(left - 1, 0); top = max(top - 1, 0); right = min(right + 1, width - 1); bottom = min(bottom + 1, height - 1)
        let columns = right - left + 1, rows = bottom - top + 1
        var pixels = Data(capacity: columns * rows * 4)
        for y in top...bottom { pixels.append((data + y * bytesPerRow + left * 4).assumingMemoryBound(to: UInt8.self), count: columns * 4) }
        guard let colorSpace, let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                                  space: colorSpace, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return (image, CGRect(x: left, y: top, width: columns, height: rows))
    }
}

private extension RenderPoint { var cgPoint: CGPoint { CGPoint(x: x, y: y) } }
private extension RenderRect { var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) } }
extension RenderColor {
    /// In extended sRGB: the colors of wider gamuts, as Display P3, have parts below 0 or above 1, which plain sRGB would
    /// cut.
    var cgColor: CGColor {
        CGColor(colorSpace: Self.extendedSRGB, components: [red, green, blue, alpha])
            ?? CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
    static let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)!
}
extension RenderPath {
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
private extension RenderBlendMode {
    var cgBlendMode: CGBlendMode {
        switch self {
        case .normal: .normal
        case .multiply: .multiply
        case .screen: .screen
        case .overlay: .overlay
        case .darken: .darken
        case .lighten: .lighten
        case .colorDodge: .colorDodge
        case .colorBurn: .colorBurn
        case .softLight: .softLight
        case .hardLight: .hardLight
        case .difference: .difference
        case .exclusion: .exclusion
        case .hue: .hue
        case .saturation: .saturation
        case .color: .color
        case .luminosity: .luminosity
        case .sourceAtop: .sourceAtop
        case .destinationOver: .destinationOver
        case .destinationOut: .destinationOut
        case .plusDarker: .plusDarker
        case .plusLighter: .plusLighter
        case .sourceIn: .sourceIn
        case .sourceOut: .sourceOut
        case .destinationIn: .destinationIn
        case .destinationAtop: .destinationAtop
        case .xor: .xor
        case .copy: .copy
        case .clear: .clear
        }
    }
}

/// The views AppKit cells are drawn for: flipped, as the renderer's drawing is.
private final class ControlCanvas: NSView {
    override var isFlipped: Bool { true }

    /// Outside any window, so that controls look as in the key window.
    @MainActor static let active = ControlCanvas(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000))

    /// The window that holds ``inactive``: a view does not keep its window.
    @MainActor private static let inactiveWindow: NSWindow = {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 1000), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = ControlCanvas(frame: NSRect(x: 0, y: 0, width: 1000, height: 1000))
        return window
    }()

    /// In a window that is never shown, and so never key, so that controls look inactive.
    @MainActor static var inactive: ControlCanvas { inactiveWindow.contentView as! ControlCanvas }
}

extension NSButton {
    /// Makes it stay down, as the toggle that `control` is. In a window that is not key it is only shaded.
    fileprivate func setIsOn(_ control: RenderControl) {
        guard control.isOn, control.isActive || !control.isEnabled else { return }
        setButtonType(.pushOnPushOff)
        state = .on
    }
}

extension RenderControl.Size {
    var appKit: NSControl.ControlSize {
        switch self {
        case .mini: .mini
        case .small: .small
        case .regular: .regular
        case .large: .large
        }
    }

    /// How far below the middle of its cell a slider's bar is drawn, so that it sits in the middle of its rectangle.
    var sliderOffset: Double {
        switch self {
        case .mini, .small: 0
        case .regular, .large: 2
        }
    }

    /// How far a stepper is moved for its arrows to sit where AppKit shows them in a window.
    var stepperOffset: Double {
        switch self {
        case .small: 1
        case .mini, .regular, .large: 0
        }
    }

    /// How far a push button cell draws its bezel inside the frame it is given.
    var pushButtonMargins: (horizontal: Double, top: Double) {
        switch self {
        case .mini: (2, 1)
        case .small: (6, 2)
        case .regular: (7, 1)
        case .large: (6, 0)
        }
    }

    /// The height of a push button whose label fits in it.
    var pushButtonHeight: Double {
        switch self {
        case .mini: 13
        case .small: 16
        case .regular: 20
        case .large: 28
        }
    }

    /// The frame for the cell of a taller push button to draw its bezel in `rect`.
    func tallButtonFrame(_ rect: RenderRect) -> NSRect {
        let isMini = self == .mini
        return NSRect(x: rect.x - (isMini ? 2 : 3), y: rect.y - (isMini ? 2 : 3),
                      width: rect.width + (isMini ? 4 : 6), height: rect.height + (isMini ? 4 : 7))
    }

    /// How far an `NSPopUpButtonCell` insets its bezel inside the frame it is given.
    var popupMargins: (left: Double, right: Double, top: Double) {
        switch self {
        case .mini: (2, 3, 1)
        case .small: (3, 4, 1)
        case .regular: (3, 4, 2)
        case .large: (5, 5, 0)
        }
    }

    /// How far a pull-down `NSPopUpButtonCell` insets its bezel inside the frame it is given.
    var pullDownMargins: (left: Double, right: Double, top: Double) {
        switch self {
        case .mini: (2, 3, 2)
        case .small: (3, 4, 1)
        case .regular: (3, 4, 2)
        case .large: (4, 5, 0)
        }
    }

    /// How far an `NSSegmentedCell` insets its track and adds width overhead beyond the sum of segment widths.
    /// `ends` is the room the large ones have before the first segment and after the last one.
    var segmentedMargins: (left: Double, top: Double, ends: Double) {
        switch self {
        case .mini: (1, 0, 0)
        case .small, .regular: (2, 0, 0)
        case .large: (5, 0, 3)
        }
    }
}
extension RenderBitmap {
    /// The pixels of `image`, turned and mirrored from how they are stored to how they are seen. `orientation` is the
    /// one of EXIF, from 1 to 8.
    public convenience init(_ image: CGImage, orientation: Int = 1) {
        self.init(native: Self.upright(image, orientation))
    }

    private static func upright(_ image: CGImage, _ orientation: Int) -> CGImage {
        let width = Double(image.width), height = Double(image.height)
        // Where a point of the stored image, y up, is once upright.
        let transform: CGAffineTransform
        switch orientation {
        case 2: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
        case 3: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 4: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        case 5: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: height, ty: width)
        case 6: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        case 7: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        default: return image
        }
        let isTurned = orientation >= 5
        guard let context = CGContext(data: nil, width: isTurned ? image.height : image.width,
                                      height: isTurned ? image.width : image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}
#endif
