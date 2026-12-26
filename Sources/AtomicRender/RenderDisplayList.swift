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

public struct RenderGradientStop: Hashable, Sendable {
    public var color: RenderColor
    public var location: Double
    public init(color: RenderColor, location: Double) { self.color = color; self.location = location }
}

public enum RenderPaint: Hashable, Sendable {
    case color(RenderColor)
    /// Locations are in [0, 1], ordered nondecreasingly; endpoints are in drawing coordinates.
    case linearGradient(stops: [RenderGradientStop], start: RenderPoint, end: RenderPoint)
    /// In circles, or in ellipses `heightScale` times as tall as they are wide.
    case radialGradient(stops: [RenderGradientStop], center: RenderPoint, startRadius: Double, endRadius: Double, heightScale: Double = 1)
    /// Turns around `center`, clockwise on screen, starting at `angle` radians from the positive x axis.
    case conicGradient(stops: [RenderGradientStop], center: RenderPoint, angle: Double)
    /// The colors a function of the app gives. Without it, or when it takes other arguments, nothing is painted.
    indirect case shader(RenderShader)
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

public struct RenderText: Hashable, Sendable {
    public enum Alignment: Equatable, Sendable { case leading, center, trailing }
    public enum Design: Equatable, Sendable { case `default`, serif, rounded, monospaced }
    public enum Truncation: Equatable, Sendable { case head, middle, tail }
    /// The text styles of the system, whose lines have a height of their own.
    public enum Style: Equatable, Sendable {
        case largeTitle, title, title2, title3, headline, subheadline, body, callout, footnote, caption, caption2
    }
    /// How a line under or through a text is drawn.
    public struct LineStyle: Hashable, Sendable {
        public enum Pattern: Hashable, Sendable { case solid, dot, dash, dashDot, dashDotDot }
        public var pattern: Pattern
        /// The color of the line; nil is the text's.
        public var color: RenderColor?

        public init(pattern: Pattern = .solid, color: RenderColor? = nil) {
            self.pattern = pattern
            self.color = color
        }
    }
    /// How far apart the lines of a font are.
    public enum Leading: Equatable, Sendable { case standard, tight, loose }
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
    /// The text style the font is, when it is one of its size.
    public var style: Style? = nil
    public var leading: Leading = .standard
    public var lowercaseSmallCaps = false
    public var uppercaseSmallCaps = false
    public var isUnderlined = false
    public var isStrikethrough = false
    /// How the lines under and through the text are drawn, when not solid in its color.
    public var underlineStyle: LineStyle? = nil
    public var strikethroughStyle: LineStyle? = nil
    /// How wide the letters of the system font are: 0 is the standard width, -0.3 compressed and 0.2 expanded.
    public var width: Double = 0
    /// The size of the font whose lines the text keeps, when its letters are smaller than those.
    public var lineFontSize: Double? = nil
    /// Extra space after each character, in points.
    public var kerning: Double = 0
    /// Extra space between lines, in points.
    public var lineSpacing: Double = 0
    /// The most lines shown; the last one shown ends with an ellipsis when the text does not fit.
    public var lineLimit: Int? = nil
    /// The room there is for the lines; those past it are not shown, but for the first.
    public var maxHeight: Double? = nil
    public var truncation: Truncation = .tail
    /// Digits all take the same width.
    public var monospacedDigit = false
    /// BCP-47 language tag from `typesettingLanguage`, when explicitly set.
    public var language: String? = nil
    /// How small the text may become, as a fraction of `fontSize`, to fit its width before it is truncated.
    public var minimumScaleFactor: Double = 1
    /// Whether the characters may come a little closer to fit before the text shrinks or is truncated.
    public var allowsTightening = false
    /// The pixels in a point of where the text is shown: its lines stand on whole ones.
    public var displayScale: Double = 1
    /// What colors the letters in place of `color`: all those that no part gives a color to, as one.
    public var gradient: RenderTextGradient? = nil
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

/// A gradient over letters. Its points are told in the rectangle those letters take, from 0 to 1.
public struct RenderTextGradient: Hashable, Sendable {
    public var paint: RenderPaint
    /// Whether the radii are parts of the sides of the rectangle too, which makes ellipses of the circles.
    public var isElliptical: Bool
    /// What it goes over in place of the letters, from the top left corner of the text.
    public var bounds: RenderRect?

    public init(_ paint: RenderPaint, isElliptical: Bool = false) {
        self.paint = paint
        self.isElliptical = isElliptical
    }

    /// The gradient over letters that take `rect`.
    public func paint(in rect: RenderRect) -> RenderPaint {
        func placed(_ point: RenderPoint) -> RenderPoint {
            RenderPoint(x: rect.x + point.x * rect.width, y: rect.y + point.y * rect.height)
        }
        switch paint {
        case .color: return paint
        case let .linearGradient(stops, start, end): return .linearGradient(stops: stops, start: placed(start), end: placed(end))
        case let .radialGradient(stops, center, start, end, heightScale):
            guard isElliptical, rect.width > 0, rect.height > 0 else {
                return .radialGradient(stops: stops, center: placed(center), startRadius: start, endRadius: end, heightScale: heightScale)
            }
            return .radialGradient(stops: stops, center: placed(center), startRadius: start * rect.width,
                                   endRadius: end * rect.width, heightScale: rect.height / rect.width)
        case let .conicGradient(stops, center, angle): return .conicGradient(stops: stops, center: placed(center), angle: angle)
        case let .shader(shader): return .shader(shader.over(rect))
        }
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
    public var design: RenderText.Design?
    /// The text style the part's font is, when it has a size of its own.
    public var style: RenderText.Style?
    public var monospacedDigit: Bool?
    public var isItalic: Bool?
    public var color: RenderColor?
    /// What colors the letters in place of `color`: all those of the text with the same one, together.
    public var gradient: RenderTextGradient?
    /// A color filled behind the part's letters.
    public var background: RenderColor?
    public var isUnderlined: Bool?
    public var isStrikethrough: Bool?
    public var underlineStyle: RenderText.LineStyle?
    public var strikethroughStyle: RenderText.LineStyle?
    public var width: Double?
    /// Extra space after each character, in points.
    public var kerning: Double?
    /// The size of the font whose lines the part has, when its letters are smaller.
    public var lineFontSize: Double?
    /// How far the part's letters are raised above the line, in points.
    public var baselineOffset: Double?
    /// The image drawn in place of the part, which is a single character.
    public var image: Image?
    /// Something the part is told apart by, which does not change how it looks.
    public var tag: Tag?

    public struct Tag: Hashable, @unchecked Sendable {
        public var value: AnyHashable
        public init(_ value: AnyHashable) { self.value = value }
    }

    /// An image in a line of text: a symbol sits in the middle of the letters and the others on the line.
    public struct Image: Hashable, Sendable {
        public var source: RenderImage.Source
        /// The size it is drawn at, or its own.
        public var width: Double?
        public var height: Double?
        /// Pixels per point of where the text is drawn: a symbol is set on them.
        public var scale = 1.0
        /// Whether a symbol is the one for dark views.
        public var isDark = false
        public init(source: RenderImage.Source, width: Double? = nil, height: Double? = nil) {
            self.source = source; self.width = width; self.height = height
        }
    }

    public init(location: Int, length: Int, baselineOffset: Double? = nil) {
        self.location = location
        self.length = length
        self.baselineOffset = baselineOffset
    }
}

/// How the layers of a system symbol are colored.
public enum RenderSymbolMode: Hashable, Sendable {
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
    public enum Source: Hashable, Sendable {
        case encoded(Data)
        case file(URL)
        case named(String, bundlePath: String?)
        case systemSymbol(String, pointSize: Double, tint: RenderColor?, mode: RenderSymbolMode = .monochrome)
        case bitmap(RenderBitmap)
    }
    public enum Interpolation: Equatable, Sendable { case nearest, low, medium, high }
    /// How an image larger or smaller than itself fills its rectangle: the edges within the insets keep their thickness.
    public struct Slices: Equatable, Sendable {
        public var top, left, bottom, right: Double
        /// The size the image has of itself, in the units of the rectangle.
        public var width, height: Double
        /// Whether the middle repeats instead of stretching.
        public var tiles: Bool
        public init(top: Double = 0, left: Double = 0, bottom: Double = 0, right: Double = 0,
                    width: Double, height: Double, tiles: Bool) {
            self.top = top; self.left = left; self.bottom = bottom; self.right = right
            self.width = width; self.height = height; self.tiles = tiles
        }
    }
    public var source: Source
    public var interpolation: Interpolation
    /// The weight of a system symbol, from 100 to 900; nil is the regular one.
    public var symbolWeight: Double?
    /// How large a system symbol is for its point size, which has a drawing for each.
    public var symbolScale = RenderSymbolScale.medium
    /// How much of a variable symbol is on, from 0 to 1; nil draws it whole.
    public var symbolVariableValue: Double?
    /// Where the outline of a system symbol goes, as parts of the rectangle; nil places it as its image has it.
    public var symbolInk: RenderRect?
    /// Whether a system symbol is the one for dark views: some fill what others leave empty, and their own colors change.
    public var isDark = false
    /// The color the image is a stencil for; nil draws its own colors. System symbols have theirs in the source.
    public var tint: RenderColor?
    /// The parts that keep their size, or repeat; nil stretches the whole image.
    public var slices: Slices?
    public var isAntialiased = true
    /// Images stretch to the destination rectangle; the first image row appears at its top.
    public init(source: Source, interpolation: Interpolation = .high, symbolWeight: Double? = nil) {
        self.source = source; self.interpolation = interpolation; self.symbolWeight = symbolWeight
    }
}

/// The three drawings a system symbol has for each point size.
public enum RenderSymbolScale: Hashable, Sendable {
    case small, medium, large
}

/// Pixels that are already decoded. Two are equal only when they are the same ones: comparing the pixels costs too much.
public final class RenderBitmap: Hashable, @unchecked Sendable {
    /// The platform's image: a `CGImage` on Apple's platforms.
    public let native: AnyObject
    public init(native: AnyObject) { self.native = native }
    public static func == (lhs: RenderBitmap, rhs: RenderBitmap) -> Bool { lhs.native === rhs.native }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(native)) }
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
    case sourceIn, sourceOut, destinationIn, destinationAtop, xor, copy, clear
}

/// Resolved visual data only: no views, attributes, event handlers or animation closures.
public enum RenderCommand: Equatable, Sendable {
    case fill(RenderPath, paint: RenderPaint, rule: RenderFillRule = .nonZero)
    case stroke(RenderPath, paint: RenderPaint, style: RenderStroke)
    // The largest ones are kept apart, so that a list of the others, which are most, is not as large.
    indirect case text(RenderText, in: RenderRect)
    /// Some of the letters of a text already set, whose top left corner is at the point.
    case glyphs(RenderGlyphs, at: RenderPoint)
    /// The bezel of a native control, filling the rectangle as the platform's own control of that size would.
    indirect case control(RenderControl, in: RenderRect)
    indirect case image(RenderImage, in: RenderRect)
    case save
    case restore
    case transform(RenderTransform)
    case clip(RenderPath, rule: RenderFillRule = .nonZero)
    case clipAliased(RenderPath, rule: RenderFillRule = .nonZero)
    case opacity(Double)
    /// Opacity and shadow apply to the group as a whole. Must be closed by endLayer.
    /// Nothing is drawn outside of `bounds`, in the current coordinates, but for the shadow. Without them, the backend finds
    /// how far what is inside goes.
    case beginLayer(opacity: Double = 1, shadow: RenderShadow? = nil, bounds: RenderRect? = nil)
    case endLayer
    /// How each of the drawings that follow, up to the matching restore, mixes with what is behind it.
    case blend(RenderBlendMode)
    /// What follows, up to the matching endLayer, is drawn apart and mixed as a whole.
    case beginBlend(RenderBlendMode)
    /// The mask uses local coordinates relative to the bounds.
    case beginMask(RenderDisplayList, bounds: RenderRect)
    /// Lets through what follows, up to the matching restore, as much as the mask is opaque, without drawing it apart.
    case clipToMask(RenderDisplayList, bounds: RenderRect)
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
    /// What follows, up to the matching endFilter, is drawn apart and changed by the filter. `bounds` is the region it
    /// covers, in the current coordinates; the filter may reach further.
    indirect case beginFilter(RenderFilter, bounds: RenderRect)
    case endFilter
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
    /// How far around its place a control may draw.
    static let reach = 8.0

    public enum Kind: Hashable, Sendable {
        /// A rounded push button.
        case pushButton
        /// A round push button.
        case circularButton
        /// The box of a checkbox, without its title.
        case checkbox
        /// The circle of a radio button, without its title.
        case radio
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
    /// Whether a checkbox is ticked, a switch is on or a button stays down.
    public var isOn: Bool
    /// Whether a checkbox stands for several values that are not the same.
    public var isMixed = false
    /// Whether a pull down button has its arrow.
    public var showsIndicator = true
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
    /// The width of every segment of a segmented picker, in points, each with the line after it, that the last one does
    /// not show. Without them, all are alike.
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
        case .pushButton, .circularButton: isProminent || isOn
        case .checkbox, .radio, .switch: isOn
        case .slider, .popupButton, .pullDownButton: true
        case .stepper, .textField, .textFieldRounded, .segmentedPicker: false
        }
    }
}
