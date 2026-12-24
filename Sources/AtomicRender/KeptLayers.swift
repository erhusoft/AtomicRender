#if os(macOS)
import AppKit
import CoreGraphics

/// The groups with a shadow that were drawn the same more than once, kept as images: to blur the shadow takes much longer
/// than to draw one of these, and what changes behind a panel has all of the panel drawn again.
@MainActor enum KeptLayers {
    private struct Key: Hashable {
        var count: Int
        var area: RenderRect
        var opacity: Double
        var offset: RenderPoint
        var blur: Double
        var color: RenderColor
        /// How it is turned and sized, and the part of a pixel where it starts.
        var place: [Double]
        var space: CFHashCode
        /// The controls look different in each.
        var appearance: NSAppearance.Name
    }

    private struct Layer {
        var commands: [RenderCommand]
        /// What its images were: others may come to have the same name.
        var images: [CGImage?]
        /// Missing until it is drawn for the second time: one that is different in every frame is not worth it.
        var image: CGImage?
    }

    private static let layers = DrawingCache<Key, Layer>(limit: 64 << 20)
    /// Larger ones are not kept, in pixels.
    private static let largest = 6_000_000.0
    /// Whether they are kept at all; tests compare with how they are drawn each time.
    static var isEnabled = true
    /// How many images were made.
    private(set) static var made = 0

    /// Where the group that starts at `start` ends.
    static func end(of commands: [RenderCommand], from start: Int) -> Int? {
        var depth = 0
        for index in start..<commands.count {
            if commands[index].opensScope { depth += 1 } else if commands[index].closesScope {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    /// Draws a group with a shadow from its image, or returns `false` when there is none.
    /// - Parameters:
    ///   - images: Those in the group, in order.
    ///   - area: Where what is in the group is drawn.
    ///   - draw: Draws the group in another context, in the same coordinates.
    static func draw(_ commands: ArraySlice<RenderCommand>, images: [CGImage?], opacity: Double, shadow: RenderShadow, area: RenderRect,
                     in context: CGContext, draw: (CGContext) throws -> Void) -> Bool {
        let ctm = context.ctm, scale = max(hypot(ctm.a, ctm.b), hypot(ctm.c, ctm.d))
        // On a canvas that grows downwards, as that of a view: on the others the shadows go the other way.
        guard isEnabled, ctm.a * ctm.d - ctm.b * ctm.c < 0, area.width > 0, area.height > 0, let space = context.colorSpace, space.model == .rgb, !CGColorSpaceUsesExtendedRange(space)
        else { return false }
        let reach = (shadow.blur * 1.5 + hypot(shadow.offset.x, shadow.offset.y)) * scale + 2
        let place = CGRect(x: area.x, y: area.y, width: area.width, height: area.height).applying(ctm).insetBy(dx: -reach, dy: -reach).integral
        guard place.width * place.height <= largest else { return false }
        let key = Key(count: commands.count, area: area, opacity: opacity, offset: shadow.offset, blur: shadow.blur, color: shadow.color,
                      place: [ctm.a, ctm.b, ctm.c, ctm.d, ctm.tx - ctm.tx.rounded(.down), ctm.ty - ctm.ty.rounded(.down)],
                      space: CFHash(space), appearance: NSAppearance.currentDrawing().name)
        guard let known = layers[key], known.commands.count == commands.count, known.images.count == images.count,
              zip(known.images, images).allSatisfy({ $0 === $1 }), zip(known.commands, commands).allSatisfy({ $0 == $1 }) else {
            layers.keep(Layer(commands: Array(commands), images: images), for: key, cost: commands.count * 256)
            return false
        }
        var image = known.image
        if image == nil {
            guard let bitmap = CGContext(data: nil, width: Int(place.width), height: Int(place.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            bitmap.translateBy(x: -place.minX, y: -place.minY)
            bitmap.concatenate(ctm)
            do { try draw(bitmap) } catch { return false }
            guard let drawn = bitmap.makeImage() else { return false }
            image = drawn
            made += 1
            layers.keep(Layer(commands: known.commands, images: images, image: drawn), for: key, cost: drawn.byteCount + commands.count * 256)
        }
        guard let image else { return false }
        context.saveGState()
        context.concatenate(ctm.inverted())
        context.interpolationQuality = .none
        context.draw(image, in: place)
        context.restoreGState()
        return true
    }

    /// Lets go of all of them: the same things look different.
    static func forget() { layers.releaseMemory() }
}
#endif
