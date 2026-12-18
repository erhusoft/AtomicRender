/// Coordinates are logical points, with the origin at the top left and positive y downward.
public struct RenderPoint: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct RenderRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// The affine transform x' = ax + cy + tx, y' = bx + dy + ty.
public struct RenderTransform: Equatable, Sendable {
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

    public var elements: [Element]
    public init(elements: [Element] = []) { self.elements = elements }

    public static func rect(_ r: RenderRect) -> Self {
        Self(elements: [.move(.init(x: r.x, y: r.y)), .line(.init(x: r.x + r.width, y: r.y)),
                        .line(.init(x: r.x + r.width, y: r.y + r.height)),
                        .line(.init(x: r.x, y: r.y + r.height)), .close])
    }

    public static func ellipse(in r: RenderRect) -> Self {
        let cx = r.x + r.width / 2, cy = r.y + r.height / 2
        let rx = r.width / 2, ry = r.height / 2, k = 0.5522847498307936
        return Self(elements: [
            .move(.init(x: cx + rx, y: cy)),
            .cubic(control1: .init(x: cx + rx, y: cy + k * ry), control2: .init(x: cx + k * rx, y: cy + ry), end: .init(x: cx, y: cy + ry)),
            .cubic(control1: .init(x: cx - k * rx, y: cy + ry), control2: .init(x: cx - rx, y: cy + k * ry), end: .init(x: cx - rx, y: cy)),
            .cubic(control1: .init(x: cx - rx, y: cy - k * ry), control2: .init(x: cx - k * rx, y: cy - ry), end: .init(x: cx, y: cy - ry)),
            .cubic(control1: .init(x: cx + k * rx, y: cy - ry), control2: .init(x: cx + rx, y: cy - k * ry), end: .init(x: cx + rx, y: cy)), .close,
        ])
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
