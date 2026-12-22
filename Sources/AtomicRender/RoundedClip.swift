#if os(macOS)
import CoreGraphics

/// A clip to a rectangle with rounded corners, held back until something is drawn that reaches its edge.
///
/// Core Graphics draws each text inside of a clip that is not a rectangle through a mask of its own, which takes the GPU
/// several times as long as the text. Most of what is inside of a card or a button never gets to its corners.
struct RoundedClip {
    let path: CGPath
    private let rect: CGRect
    private let radius: Double

    /// `nil` unless `path` is a rectangle with four round corners.
    init?(_ path: RenderPath) {
        let e = path.elements
        if e.count == 18 {
            guard let (bounds, corner) = Self.continuous(path) else { return nil }
            self.path = path.cgPath
            rect = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            // A little more than what a circle of the same radius takes: the bend starts sooner.
            radius = min(corner * 1.3, min(bounds.width, bounds.height) / 2)
            return
        }
        guard e.count == 10,
              case let .move(top) = e[0], case let .line(topRight) = e[1], case let .cubic(a1, a2, rightTop) = e[2],
              case let .line(rightBottom) = e[3], case let .cubic(b1, b2, bottomRight) = e[4],
              case let .line(bottomLeft) = e[5], case let .cubic(c1, c2, leftBottom) = e[6],
              case let .line(leftTop) = e[7], case let .cubic(d1, d2, end) = e[8], case .close = e[9] else { return nil }
        let left = leftTop.x, right = rightTop.x, y = top.y, bottom = bottomRight.y
        guard right > left, bottom > y else { return nil }
        func isNear(_ p: RenderPoint, _ x: Double, _ y: Double) -> Bool { abs(p.x - x) < 0.001 && abs(p.y - y) < 0.001 }
        // How far from the corner the control points of a quarter of a circle are, in radii.
        let k = 1 - 0.5522847498307936
        let tl = top.x - left, tr = right - topRight.x, br = right - bottomRight.x, bl = bottomLeft.x - left
        let limit = min(right - left, bottom - y) / 2 + 0.001
        guard [tl, tr, br, bl].allSatisfy({ $0 >= 0 && $0 <= limit }),
              isNear(topRight, right - tr, y), isNear(a1, right - tr * k, y), isNear(a2, right, y + tr * k),
              isNear(rightTop, right, y + tr), isNear(rightBottom, right, bottom - br),
              isNear(b1, right, bottom - br * k), isNear(b2, right - br * k, bottom),
              isNear(bottomLeft, left + bl, bottom), isNear(c1, left + bl * k, bottom),
              isNear(c2, left, bottom - bl * k), isNear(leftBottom, left, bottom - bl), isNear(leftTop, left, y + tl),
              isNear(d1, left, y + tl * k), isNear(d2, left + tl * k, y), isNear(end, left + tl, y) else { return nil }
        self.path = path.cgPath
        rect = CGRect(x: left, y: y, width: right - left, height: bottom - y)
        radius = max(tl, tr, br, bl)
    }

    /// The rectangle and the radius of a path made by `RenderPath.continuousRoundedRect(_:radius:)`.
    private static func continuous(_ path: RenderPath) -> (RenderRect, Double)? {
        let e = path.elements
        guard case let .move(start) = e[0], case let .cubic(_, _, first) = e[2], case let .cubic(_, _, low) = e[4],
              case let .cubic(_, _, side) = e[8] else { return nil }
        let right = start.x, bottom = low.y, left = side.x
        let bounds = RenderRect(x: left, y: 2 * start.y - bottom, width: right - left, height: 2 * (bottom - start.y))
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let radius = (right - first.x) / 0.07491100
        func isNear(_ a: RenderPoint, _ b: RenderPoint) -> Bool { abs(a.x - b.x) < 0.01 && abs(a.y - b.y) < 0.01 }
        let same = zip(e, RenderPath.continuousRoundedRect(bounds, radius: radius).elements).allSatisfy { pair in
            switch pair {
            case let (.move(a), .move(b)), let (.line(a), .line(b)): isNear(a, b)
            case let (.cubic(a1, a2, a3), .cubic(b1, b2, b3)): isNear(a1, b1) && isNear(a2, b2) && isNear(a3, b3)
            case (.close, .close): true
            default: false
            }
        }
        return same ? (bounds, radius) : nil
    }

    /// The whole pixels of `context` that the clip lets something through to.
    func bounds(in context: CGContext) -> CGRect {
        context.convertToUserSpace(context.convertToDeviceSpace(rect).integral)
    }

    /// Whether `area` is all inside, no nearer than `margin` to the edge.
    func holds(_ area: CGRect, margin: Double) -> Bool {
        let area = area.insetBy(dx: -margin, dy: -margin)
        guard rect.contains(area) else { return false }
        // How far each side of the area goes into the corners. The shape has no hollows: holding the four corners of a
        // rectangle, it holds it all.
        let x = max(rect.minX + radius - area.minX, area.maxX - rect.maxX + radius)
        let y = max(rect.minY + radius - area.minY, area.maxY - rect.maxY + radius)
        return x <= 0 || y <= 0 || x * x + y * y <= radius * radius
    }
}
#endif
