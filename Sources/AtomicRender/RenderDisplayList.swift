import Foundation

/// Unpremultiplied sRGB components. The executor converts to its native destination color space.
public struct RenderColor: Hashable, Sendable {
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
    /// Turns around `center`, clockwise on screen, starting at `angle` radians from the positive x axis.
    case conicGradient(stops: [RenderGradientStop], center: RenderPoint, angle: Double)
}

public enum RenderFillRule: Equatable, Sendable { case nonZero, evenOdd }

public struct RenderStroke: Equatable, Sendable {
    /// How the open ends of a stroke are drawn.
    public enum LineCap: Equatable, Sendable { case butt, round, square }
    /// How the corners of a stroke are drawn.
    public enum LineJoin: Equatable, Sendable { case miter, round, bevel }

    public var width: Double
    public var lineCap: LineCap
    public var lineJoin: LineJoin
    public var miterLimit: Double
    public var dash: [Double]
    public var dashPhase: Double
    public init(width: Double = 1, lineCap: LineCap = .butt, lineJoin: LineJoin = .miter, miterLimit: Double = 10,
                dash: [Double] = [], dashPhase: Double = 0) {
        self.width = width; self.lineCap = lineCap; self.lineJoin = lineJoin
        self.miterLimit = miterLimit; self.dash = dash; self.dashPhase = dashPhase
    }
}

public struct RenderText: Equatable, Sendable {
    public enum Alignment: Equatable, Sendable { case leading, center, trailing }
    public enum Design: Equatable, Sendable { case `default`, serif, rounded, monospaced }
    public enum Truncation: Equatable, Sendable { case head, middle, tail }
    public var string: String
    /// Nil selects the platform's system font; named fonts remain explicit resource references.
    public var fontName: String?
    public var fontSize: Double
    public var isBold: Bool
    public var isItalic: Bool
    public var color: RenderColor
    public var alignment: Alignment
    /// The weight from 100 (ultra light) to 900 (black); nil is regular, or bold when `isBold`.
    public var weight: Double? = nil
    /// The family of the system font, when no named font is used.
    public var design: Design = .default
    public var isUnderlined = false
    public var isStrikethrough = false
    /// Extra space after each character, in points.
    public var kerning: Double = 0
    /// Extra space between lines, in points.
    public var lineSpacing: Double = 0
    /// The most lines shown; the last one shown ends with an ellipsis when the text does not fit.
    public var lineLimit: Int? = nil
    public var truncation: Truncation = .tail
    /// Digits all take the same width.
    public var monospacedDigit = false
    /// How small the text may become, as a fraction of `fontSize`, to fit its width before it is truncated.
    public var minimumScaleFactor: Double = 1
    /// Whether the characters may come a little closer to fit before the text shrinks or is truncated.
    public var allowsTightening = false
    /// Parts of the text set differently from the rest, in order and not overlapping.
    public var runs: [RenderTextRun] = []

    /// Text wraps at the width of the destination rectangle. A rectangle less than 1.5 times the font size tall holds
    /// a single line, which does not wrap. Text is not clipped.
    public init(_ string: String, fontName: String? = nil, fontSize: Double = 16,
                isBold: Bool = false, isItalic: Bool = false, color: RenderColor = .black,
                alignment: Alignment = .leading) {
        self.string = string; self.fontName = fontName; self.fontSize = fontSize
        self.isBold = isBold; self.isItalic = isItalic; self.color = color; self.alignment = alignment
    }
}

/// A part of a text set differently from the rest. What it leaves `nil` is as the whole text has it.
public struct RenderTextRun: Hashable, Sendable {
    /// Where the part starts and how long it is, in UTF-16 code units of the text's string.
    public var location: Int
    public var length: Int
    public var fontName: String?
    public var fontSize: Double?
    /// The weight from 100 to 900.
    public var weight: Double?
    public var isItalic: Bool?
    public var color: RenderColor?
    /// A color filled behind the part's letters.
    public var background: RenderColor?
    public var isUnderlined: Bool?
    public var isStrikethrough: Bool?
    /// Extra space after each character, in points.
    public var kerning: Double?
    /// How far the part's letters are raised above the line, in points.
    public var baselineOffset: Double?

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

/// How the layers of a system symbol are colored.
public enum RenderSymbolMode: Equatable, Sendable {
    /// Every layer in the tint.
    case monochrome
    /// Each layer in the tint, the less important ones fainter.
    case hierarchical
    /// The layers in these colors, in order.
    case palette([RenderColor])
    /// The symbol's own colors.
    case multicolor
}

public struct RenderImage: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case encoded(Data)
        case file(URL)
        case named(String, bundlePath: String?)
        case systemSymbol(String, pointSize: Double, tint: RenderColor?, mode: RenderSymbolMode = .monochrome)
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

/// Compositing modes for a group and the pixels behind it.
public enum RenderBlendMode: String, Equatable, Sendable {
    case normal, multiply, screen, overlay, darken, lighten, colorDodge, colorBurn
    case softLight, hardLight, difference, exclusion, hue, saturation, color, luminosity
    case sourceAtop, destinationOver, destinationOut, plusDarker, plusLighter
}

/// Resolved visual data only: no views, attributes, event handlers or animation closures.
public enum RenderCommand: Equatable, Sendable {
    case fill(RenderPath, paint: RenderPaint, rule: RenderFillRule = .nonZero)
    case stroke(RenderPath, paint: RenderPaint, style: RenderStroke)
    case text(RenderText, in: RenderRect)
    /// The bezel of a native control, filling the rectangle as the platform's own control of that size would.
    case control(RenderControl, in: RenderRect)
    case image(RenderImage, in: RenderRect)
    case save
    case restore
    case transform(RenderTransform)
    case clip(RenderPath, rule: RenderFillRule = .nonZero)
    case clipAliased(RenderPath, rule: RenderFillRule = .nonZero)
    case opacity(Double)
    /// Opacity and shadow apply to the group as a whole. Must be closed by endLayer.
    case beginLayer(opacity: Double = 1, shadow: RenderShadow? = nil)
    case endLayer
    case beginBlend(RenderBlendMode)
    /// The mask uses local coordinates relative to the bounds.
    case beginMask(RenderDisplayList, bounds: RenderRect)
    case endMask
    case beginProjection(RenderProjection, bounds: RenderRect)
    case endProjection
    /// What follows, up to the matching endBlur, is drawn apart and blurred with this radius. `bounds` is the region
    /// it covers before blurring, in the current coordinates; the blur may spread up to three radii beyond it.
    case beginBlur(radius: Double, bounds: RenderRect)
    case endBlur
    /// What follows, up to the matching endColorMatrix, is drawn apart and recolored with this matrix. `bounds` is the
    /// region it covers, in the current coordinates.
    case beginColorMatrix(RenderColorMatrix, bounds: RenderRect)
    case endColorMatrix
}

/// A 4×5 matrix that maps each straight (not premultiplied) color to a new one: every output component is the dot
/// product of its row with (red, green, blue, alpha, 1). Components are in 0...1.
public struct RenderColorMatrix: Equatable, Sendable {
    public var r: [Double]
    public var g: [Double]
    public var b: [Double]
    public var a: [Double]

    /// Rows of five numbers each: four coefficients and a bias.
    public init(r: [Double], g: [Double], b: [Double], a: [Double]) {
        precondition([r, g, b, a].allSatisfy { $0.count == 5 }, "Each row has five numbers")
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    public static let identity = RenderColorMatrix(
        r: [1, 0, 0, 0, 0], g: [0, 1, 0, 0, 0], b: [0, 0, 1, 0, 0], a: [0, 0, 0, 1, 0])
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

/// The bezel of a native control: the platform draws it, so that it looks as its own controls do. Labels are drawn apart.
public struct RenderControl: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// A rounded push button.
        case pushButton
        /// The box of a checkbox, without its title.
        case checkbox
        /// The track and knob of a switch.
        case `switch`
        /// The bar and knob of a horizontal slider, with ``RenderControl/value`` as where the knob is.
        case slider
        /// The pair of arrows of a stepper.
        case stepper
        /// The sunken bezel of a line text field, without its text.
        case textField
        /// The rounded bezel of a line text field in the rounded border style, without its text.
        case textFieldRounded
        /// The track of a segmented picker, with the selected segment raised and the separators beside it.
        case segmentedPicker
        /// The sunken bezel of a pop up button, with its double chevron at the right.
        case popupButton
        /// The bezel of a pull down menu button, with its downward chevron at the right.
        case pullDownButton
    }

    public enum Size: Hashable, Sendable {
        case mini, small, regular, large
    }

    public var kind: Kind
    public var size: Size
    public var isPressed: Bool
    public var isEnabled: Bool
    /// Whether it is in the accent color, as the default button of a window is.
    public var isProminent: Bool
    /// Whether it is drawn for the dark appearance.
    public var isDark: Bool
    /// Whether a checkbox is ticked or a switch is on.
    public var isOn: Bool
    /// Whether its window is the key window of the active app: only then do controls show the accent color.
    public var isActive: Bool
    /// The color that takes the place of the system accent, if any.
    public var tint: RenderColor?
    /// Where a slider's knob is, from 0 at the start of its bar to 1 at the end.
    public var value: Double
    /// How many tick marks a slider has, which its knob stops on; none without.
    public var tickMarks: Int
    /// How many segments a segmented picker has.
    public var segments: Int
    /// Which of a segmented picker's segments is selected, from zero.
    public var selectedSegment: Int
    /// The width of every segment of a segmented picker, in points, filling its inside.
    public var segmentWidths: [Double]

    public init(_ kind: Kind, size: Size = .regular, isOn: Bool = false, isPressed: Bool = false,
                isEnabled: Bool = true, isProminent: Bool = false, isDark: Bool = false, isActive: Bool = true,
                tint: RenderColor? = nil, value: Double = 0, tickMarks: Int = 0,
                segments: Int = 1, selectedSegment: Int = 0, segmentWidths: [Double] = []) {
        self.kind = kind
        self.size = size
        self.isOn = isOn
        self.isPressed = isPressed
        self.isEnabled = isEnabled
        self.isProminent = isProminent
        self.isDark = isDark
        self.isActive = isActive
        self.tint = tint
        self.value = value
        self.tickMarks = tickMarks
        self.segments = segments
        self.selectedSegment = selectedSegment
        self.segmentWidths = segmentWidths
    }

    /// Whether it shows the accent color, which a tint replaces.
    var showsAccent: Bool {
        guard isActive, isEnabled else { return false }
        return switch kind {
        case .pushButton: isProminent
        case .checkbox, .switch: isOn
        case .slider, .popupButton, .pullDownButton: true
        case .stepper, .textField, .textFieldRounded, .segmentedPicker: false
        }
    }
}
