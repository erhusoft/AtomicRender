#if os(macOS)
import CoreGraphics
import Foundation

/// The shadows of shapes, small, to draw them at any size: one is smooth, so that it looks the same as if it had been
/// blurred at that size, which takes much longer and has to be done again whenever the size changes.
enum KeptShadows {
    struct Shadow {
        var mask: RasterMask
        /// Where all of it is drawn, for a shadow that is not moved from its shape.
        var place: CGRect
    }

    /// The path from its corner on, in parts of the blur: those that only differ in the place or in the size share theirs.
    private struct Key: Hashable {
        var numbers: [Int32]
        var rule: RenderFillRule
    }

    private static let masks = DrawingCache<Key, RasterMask>(limit: 16 << 20)
    /// How wide the blur is in what is kept, and how far around the shape it goes, in pixels.
    private static let blur = 8.0, reach = 14.0
    /// Larger ones are not kept, in pixels.
    private static let largest = 2_000_000.0

    /// The shadow of `path`, which is inside of `bounds`; `nil` when it cannot be had this way.
    static func shadow(of path: RenderPath, rule: RenderFillRule, blur: Double, bounds: CGRect, space: CGColorSpace) -> Shadow? {
        guard blur > 0, bounds.width.isFinite, bounds.height.isFinite else { return nil }
        let scale = Self.blur / blur
        let width = (bounds.width * scale).rounded(.up) + 2 * reach, height = (bounds.height * scale).rounded(.up) + 2 * reach
        guard width * height <= largest else { return nil }
        let place = CGRect(x: bounds.minX - reach / scale, y: bounds.minY - reach / scale, width: width / scale, height: height / scale)
        var key = Key(numbers: [], rule: rule)
        key.numbers.reserveCapacity(path.elements.count * 5)
        func add(_ kind: Int32, _ points: RenderPoint...) {
            key.numbers.append(kind)
            for point in points {
                key.numbers.append(Int32(((point.x - bounds.minX) * scale * 64).rounded()))
                key.numbers.append(Int32(((point.y - bounds.minY) * scale * 64).rounded()))
            }
        }
        for element in path.elements {
            switch element {
            case let .move(point): add(0, point)
            case let .line(point): add(1, point)
            case let .quad(control, end): add(2, control, end)
            case let .cubic(control1, control2, end): add(3, control1, control2, end)
            case .close: add(4)
            }
        }
        if let mask = masks[key] { return Shadow(mask: mask, place: place) }
        guard let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: Int(width) * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Only the shadow is in the image: what casts it stays beside.
        let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1), beside = width + 64
        context.setShadow(offset: CGSize(width: beside, height: 0), blur: Self.blur, color: black)
        context.setFillColor(black)
        context.translateBy(x: -beside, y: height)
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -place.minX, y: -place.minY)
        context.addPath(path.cgPath)
        context.fillPath(using: rule == .evenOdd ? .evenOdd : .winding)
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let mask = RasterMask(width: Int(width), height: Int(height)) { pixels[$0 * 4 + 3] }
        masks.keep(mask, for: key, cost: Int(width * height) + key.numbers.count * 4)
        return Shadow(mask: mask, place: place)
    }
}
#endif
