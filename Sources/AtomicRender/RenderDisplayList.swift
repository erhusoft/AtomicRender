import Foundation

/// Unpremultiplied sRGB components. The executor converts to its native destination color space.
public struct RenderColor: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }
    public static let black = Self(red: 0, green: 0, blue: 0)
    public static let white = Self(red: 1, green: 1, blue: 1)
}

public struct RenderGradientStop: Equatable, Sendable {
    public var color: RenderColor
    public var location: Double
    public init(color: RenderColor, location: Double) { self.color = color; self.location = location }
}

public enum RenderPaint: Equatable, Sendable {
    case color(RenderColor)
    /// Locations are in [0, 1], ordered nondecreasingly; endpoints are in drawing coordinates.
    case linearGradient(stops: [RenderGradientStop], start: RenderPoint, end: RenderPoint)
    case radialGradient(stops: [RenderGradientStop], center: RenderPoint, startRadius: Double, endRadius: Double)
}

public enum RenderFillRule: Equatable, Sendable { case nonZero, evenOdd }

public struct RenderStroke: Equatable, Sendable {
    public var width: Double
    public var miterLimit: Double
    public var dash: [Double]
    public var dashPhase: Double
    public init(width: Double = 1, miterLimit: Double = 10, dash: [Double] = [], dashPhase: Double = 0) {
        self.width = width; self.miterLimit = miterLimit; self.dash = dash; self.dashPhase = dashPhase
    }
}

public struct RenderText: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable { case leading, center, trailing }
    public var string: String
    /// Nil selects the platform's system font; named fonts remain explicit resource references.
    public var fontName: String?
    public var fontSize: Double
    public var isBold: Bool
    public var isItalic: Bool
    public var color: RenderColor
    public var alignment: Alignment

    /// Text wraps at the width of the destination rectangle. A rectangle less than 1.5 times the font size tall holds
    /// a single line, which does not wrap. Text is not clipped.
    public init(_ string: String, fontName: String? = nil, fontSize: Double = 16,
                isBold: Bool = false, isItalic: Bool = false, color: RenderColor = .black,
                alignment: Alignment = .leading) {
        self.string = string; self.fontName = fontName; self.fontSize = fontSize
        self.isBold = isBold; self.isItalic = isItalic; self.color = color; self.alignment = alignment
    }
}

public struct RenderImage: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case encoded(Data)
        case file(URL)
        case named(String, bundlePath: String?)
        case systemSymbol(String, pointSize: Double, tint: RenderColor?)
    }
    public enum Interpolation: Equatable, Sendable { case nearest, high }
    public var source: Source
    public var interpolation: Interpolation
    /// Images stretch to the destination rectangle; the first image row appears at its top.
    public init(source: Source, interpolation: Interpolation = .high) {
        self.source = source; self.interpolation = interpolation
    }
}

public struct RenderShadow: Equatable, Sendable {
    public var offset: RenderPoint
    public var blur: Double
    public var color: RenderColor
    public init(offset: RenderPoint, blur: Double, color: RenderColor) {
        self.offset = offset; self.blur = blur; self.color = color
    }
}

/// Resolved visual data only: no views, attributes, event handlers or animation closures.
public enum RenderCommand: Equatable, Sendable {
    case fill(RenderPath, paint: RenderPaint, rule: RenderFillRule = .nonZero)
    case stroke(RenderPath, paint: RenderPaint, style: RenderStroke)
    case text(RenderText, in: RenderRect)
    case image(RenderImage, in: RenderRect)
    case save
    case restore
    case transform(RenderTransform)
    case clip(RenderPath, rule: RenderFillRule = .nonZero)
    case opacity(Double)
    /// Opacity and shadow apply to the group as a whole. Must be closed by endLayer.
    case beginLayer(opacity: Double = 1, shadow: RenderShadow? = nil)
    case endLayer
    /// What follows, up to the matching endBlur, is drawn apart and blurred with this radius. `bounds` is the region
    /// it covers before blurring, in the current coordinates; the blur may spread up to three radii beyond it.
    case beginBlur(radius: Double, bounds: RenderRect)
    case endBlur
}

public struct RenderDisplayList: Equatable, Sendable {
    public var commands: [RenderCommand]
    public init(commands: [RenderCommand] = []) { self.commands = commands }
}

public enum RenderError: Error, Equatable {
    case unbalancedState
    case invalidGradient
    case imageUnavailable
    case invalidBitmapSize
    case bitmapCreationFailed
}
