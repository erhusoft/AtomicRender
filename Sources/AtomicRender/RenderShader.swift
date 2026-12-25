import Foundation

/// A function of the app that says the color of each pixel, or where to take it from, with the arguments it is called with.
public struct RenderShader: Hashable, Sendable {
    /// Where the function is compiled.
    public enum Library: Hashable, Sendable {
        /// The library of the app.
        case main
        /// The library of the bundle at a path.
        case bundle(String)
        case file(URL)
        case data(Data)
    }

    public enum Argument: Hashable, Sendable {
        /// From one to four numbers.
        case floats([Float])
        /// The numbers and how many there are, which are two arguments.
        case floatArray([Float])
        case color(RenderColor)
        /// The colors and how many there are.
        case colorArray([RenderColor])
        /// A drawing of a size in points, as an image with `scale` pixels to a point. A bitmap alone goes as it is.
        case image(RenderDisplayList, width: Double, height: Double, scale: Double)
        /// The bytes and how many there are.
        case data(Data)
        /// The rectangle that the function is over, as its corner and its size.
        case boundingRect
    }

    public var library: Library
    public var name: String
    public var arguments: [Argument]
    /// From the positions the function is told to the current coordinates.
    public var place = RenderTransform()
    /// What it is over, in the positions it is told.
    public var box = RenderRect(x: 0, y: 0, width: 0, height: 0)
    /// What multiplies the opacity of the colors it gives.
    public var opacity = 1.0

    public init(library: Library, name: String, arguments: [Argument] = []) {
        self.library = library; self.name = name; self.arguments = arguments
    }

    /// The shader with its positions counted from the corner of `rect`, and over all of it.
    public func over(_ rect: RenderRect) -> RenderShader {
        var shader = self
        shader.place = RenderTransform(tx: rect.x, ty: rect.y)
        shader.box = RenderRect(x: 0, y: 0, width: rect.width, height: rect.height)
        return shader
    }
}

/// What changes a drawing as a whole.
public enum RenderFilter: Equatable, Sendable {
    /// Each pixel gets the color that the shader gives for its place and the color it has.
    case color(RenderShader)
    /// Each pixel is taken from the place the shader says, which is not further than `reach`.
    case distortion(RenderShader, reach: RenderPoint)
    /// Each pixel gets the color that the shader gives for its place, from those that are not further than `reach`.
    case layer(RenderShader, reach: RenderPoint)
    /// What is as opaque as from `min` to `max` gets a color, and the rest goes away.
    case alphaThreshold(min: Double, max: Double, color: RenderColor)
    case shadow(RenderShadow, blend: RenderBlendMode = .normal, options: ShadowOptions = [])

    public struct ShadowOptions: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// The shadow goes over what casts it.
        public static let above = ShadowOptions(rawValue: 1)
        /// Only the shadow is drawn.
        public static let only = ShadowOptions(rawValue: 2)
        /// What is empty casts the shadow.
        public static let inverted = ShadowOptions(rawValue: 4)
    }

    /// How far around what it is applied to its result goes, and what it needs of what is around.
    public var reach: Double {
        switch self {
        case .color, .alphaThreshold: 0
        case let .distortion(_, reach), let .layer(_, reach): max(abs(reach.x), abs(reach.y))
        case let .shadow(shadow, _, _): shadow.blur * 1.5 + max(abs(shadow.offset.x), abs(shadow.offset.y))
        }
    }

    /// Whether the area it is over is all that it draws in.
    var isBounded: Bool {
        switch self {
        case .color, .distortion, .layer: true
        case .alphaThreshold, .shadow: false
        }
    }
}

extension RenderDisplayList: Hashable {
    public func hash(into hasher: inout Hasher) { hasher.combine(commands.count) }
}
