/// Coordinates are logical points, with the origin at the top left and positive y downward.
public struct RenderPoint: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct RenderRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// The affine transform x' = ax + cy + tx, y' = bx + dy + ty.
public struct RenderTransform: Hashable, Sendable {
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double
    public var tx: Double
    public var ty: Double

    public init(a: Double = 1, b: Double = 0, c: Double = 0, d: Double = 1, tx: Double = 0, ty: Double = 0) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }
}

/// A projective transform in local, top-left coordinates.
public struct RenderProjection: Equatable, Sendable {
    public var affine: RenderTransform
    public var xPerspective: Double
    public var yPerspective: Double
    public var depth: Double

    public init(affine: RenderTransform, xPerspective: Double, yPerspective: Double, depth: Double = 1) {
        self.affine = affine
        self.xPerspective = xPerspective
        self.yPerspective = yPerspective
        self.depth = depth
    }
}

public struct RenderPath: Equatable, Sendable {
    public enum Element: Equatable, Sendable {
        case move(RenderPoint)
        case line(RenderPoint)
        case quad(control: RenderPoint, end: RenderPoint)
        case cubic(control1: RenderPoint, control2: RenderPoint, end: RenderPoint)
        case close
    }

    /// Compact inline geometry for the most frequent canvas primitives, avoiding per-primitive `[Element]` heap allocations.
    public enum Primitive: Equatable, Sendable {
        case ellipse(RenderRect)
        case line(RenderPoint, RenderPoint)
    }

    private enum Storage: Equatable, Sendable {
        case primitive(Primitive)
        case elements([Element])
    }

    private var storage: Storage

    public var primitive: Primitive? {
        if case let .primitive(p) = storage { return p }
        return nil
    }

    public var elements: [Element] {
        get {
            switch storage {
            case .elements(let list): return list
            case .primitive(.line(let a, let b)): return [.move(a), .line(b)]
            case .primitive(.ellipse(let r)): return Self.ellipseElements(in: r)
            }
        }
        set {
            storage = .elements(newValue)
        }
    }

    public init(elements: [Element] = []) { self.storage = .elements(elements) }
    private init(primitive: Primitive) { self.storage = .primitive(primitive) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs.storage, rhs.storage) {
        case let (.primitive(a), .primitive(b)): return a == b
        case let (.elements(a), .elements(b)): return a == b
        default: return lhs.elements == rhs.elements
        }
    }

    public static func rect(_ r: RenderRect) -> Self {
        Self(elements: [.move(.init(x: r.x, y: r.y)), .line(.init(x: r.x + r.width, y: r.y)),
                        .line(.init(x: r.x + r.width, y: r.y + r.height)),
                        .line(.init(x: r.x, y: r.y + r.height)), .close])
    }

    public static func line(from a: RenderPoint, to b: RenderPoint) -> Self {
        Self(primitive: .line(a, b))
    }

    public static func ellipse(in r: RenderRect) -> Self {
        Self(primitive: .ellipse(r))
    }

    private static func ellipseElements(in r: RenderRect) -> [Element] {
        let cx = r.x + r.width / 2, cy = r.y + r.height / 2
        let rx = r.width / 2, ry = r.height / 2, k = 0.5522847498307936
        return [
            .move(.init(x: cx + rx, y: cy)),
            .cubic(control1: .init(x: cx + rx, y: cy + k * ry), control2: .init(x: cx + k * rx, y: cy + ry), end: .init(x: cx, y: cy + ry)),
            .cubic(control1: .init(x: cx - k * rx, y: cy + ry), control2: .init(x: cx - rx, y: cy + k * ry), end: .init(x: cx - rx, y: cy)),
            .cubic(control1: .init(x: cx - rx, y: cy - k * ry), control2: .init(x: cx - k * rx, y: cy - ry), end: .init(x: cx, y: cy - ry)),
            .cubic(control1: .init(x: cx + k * rx, y: cy - ry), control2: .init(x: cx + rx, y: cy - k * ry), end: .init(x: cx + rx, y: cy)), .close,
        ]
    }

    /// The radius of each corner of a rectangle.
    public struct Corners: Equatable, Sendable {
        public var topLeft, topRight, bottomRight, bottomLeft: Double

        public init(topLeft: Double, topRight: Double, bottomRight: Double, bottomLeft: Double) {
            self.topLeft = topLeft; self.topRight = topRight
            self.bottomRight = bottomRight; self.bottomLeft = bottomLeft
        }

        public init(all radius: Double) {
            self.init(topLeft: radius, topRight: radius, bottomRight: radius, bottomLeft: radius)
        }

        /// The radii that fit in a rectangle: on a side too short for its two corners the smaller one stays as it is,
        /// up to half of the side.
        func fitting(width: Double, height: Double) -> Corners {
            func fit(_ a: Double, _ b: Double, _ side: Double) -> (Double, Double) {
                let (a, b, half) = (max(0, a), max(0, b), side / 2)
                if a + b <= side { return (a, b) }
                return a <= half ? (a, side - a) : b <= half ? (side - b, b) : (half, half)
            }
            let top = fit(topLeft, topRight, width), bottom = fit(bottomLeft, bottomRight, width)
            let left = fit(topLeft, bottomLeft, height), right = fit(topRight, bottomRight, height)
            return Corners(topLeft: min(top.0, left.0), topRight: min(top.1, right.0),
                           bottomRight: min(bottom.1, right.1), bottomLeft: min(bottom.0, left.1))
        }
    }

    /// A rectangle with rounded corners as SwiftUI traces it: clockwise from the middle of its right side.
    ///
    /// The corners of the continuous style bend little by little, starting half a radius before the circular ones, or at
    /// the middle of the side when there is no room for that.
    public static func rounded(_ r: RenderRect, corners: Corners, continuous: Bool) -> Self {
        let left = r.x, top = r.y, right = r.x + r.width, bottom = r.y + r.height
        let c = corners.fitting(width: r.width, height: r.height)
        // What is left straight of each side goes half to each of its corners.
        let topRoom = (r.width - c.topLeft - c.topRight) / 2, bottomRoom = (r.width - c.bottomLeft - c.bottomRight) / 2
        let leftRoom = (r.height - c.topLeft - c.bottomLeft) / 2, rightRoom = (r.height - c.topRight - c.bottomRight) / 2
        var elements: [Element] = [.move(.init(x: right, y: top + c.topRight + rightRoom))]
        elements.reserveCapacity(continuous ? 18 : 10)

        /// Adds the side that ends at a corner, and the corner.
        /// - Parameters:
        ///   - incoming: Points back along the side that arrives; `outgoing` along the one that leaves.
        ///   - before, after: How much longer than the radius the bend may be along those sides.
        func corner(_ x: Double, _ y: Double, _ radius: Double, incoming: (Double, Double), outgoing: (Double, Double),
                    before: Double, after: Double) {
            let q = radius
            func point(_ a: Double, _ b: Double) -> RenderPoint {
                .init(x: x + a * incoming.0 + b * outgoing.0, y: y + a * incoming.1 + b * outgoing.1)
            }
            guard q > 0 else { return elements.append(.line(point(0, 0))) }
            guard continuous else {
                let k = q * (1 - 0.5522847498307936)
                elements.append(.line(point(q, 0)))
                elements.append(.cubic(control1: point(k, 0), control2: point(0, k), end: point(0, q)))
                return
            }
            /// Where the bend starts and its two control points along a side with `spare` room for it.
            func bend(_ spare: Double) -> (start: Double, near: Double, far: Double) {
                let share = min(1, max(0, spare / q / 0.52866471))
                return (min(q + spare, 1.52866471 * q), (0.96 + share * 0.12849296) * q, (0.82 + share * 0.04840682) * q)
            }
            let (a, b) = (bend(before), bend(after))
            let (long, short, middle, inner) = (0.63149399 * q, 0.07491100 * q, 0.37282392 * q, 0.16905899 * q)
            elements.append(.line(point(a.start, 0)))
            elements.append(.cubic(control1: point(a.near, 0), control2: point(a.far, 0), end: point(long, short)))
            elements.append(.cubic(control1: point(middle, inner), control2: point(inner, middle), end: point(short, long)))
            elements.append(.cubic(control1: point(0, b.far), control2: point(0, b.near), end: point(0, b.start)))
        }
        corner(right, bottom, c.bottomRight, incoming: (0, -1), outgoing: (-1, 0), before: rightRoom, after: bottomRoom)
        corner(left, bottom, c.bottomLeft, incoming: (1, 0), outgoing: (0, -1), before: bottomRoom, after: leftRoom)
        corner(left, top, c.topLeft, incoming: (0, 1), outgoing: (1, 0), before: leftRoom, after: topRoom)
        corner(right, top, c.topRight, incoming: (-1, 0), outgoing: (0, 1), before: topRoom, after: rightRoom)
        elements.append(.close)
        return Self(elements: elements)
    }

    /// A rectangle with corners of the continuous style.
    public static func continuousRoundedRect(_ r: RenderRect, radius: Double) -> Self {
        min(radius, r.width, r.height) > 0 ? .rounded(r, corners: .init(all: radius), continuous: true) : .rect(r)
    }

    public static func roundedRect(_ r: RenderRect, radius: Double) -> Self {
        let q = max(0, min(radius, min(r.width, r.height) / 2)), k = 0.5522847498307936
        let x = r.x, y = r.y, right = x + r.width, bottom = y + r.height
        guard q > 0 else { return .rect(r) }
        return Self(elements: [
            .move(.init(x: x + q, y: y)), .line(.init(x: right - q, y: y)),
            .cubic(control1: .init(x: right - q + k * q, y: y), control2: .init(x: right, y: y + q - k * q), end: .init(x: right, y: y + q)),
            .line(.init(x: right, y: bottom - q)),
            .cubic(control1: .init(x: right, y: bottom - q + k * q), control2: .init(x: right - q + k * q, y: bottom), end: .init(x: right - q, y: bottom)),
            .line(.init(x: x + q, y: bottom)),
            .cubic(control1: .init(x: x + q - k * q, y: bottom), control2: .init(x: x, y: bottom - q + k * q), end: .init(x: x, y: bottom - q)),
            .line(.init(x: x, y: y + q)),
            .cubic(control1: .init(x: x, y: y + q - k * q), control2: .init(x: x + q - k * q, y: y), end: .init(x: x + q, y: y)), .close,
        ])
    }
}
