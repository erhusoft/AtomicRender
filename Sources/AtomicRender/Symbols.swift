#if os(macOS)
import CoreGraphics
#elseif os(Windows)
import AtomicGraphics
#endif

/// How large a system symbol is, and where in it something is drawn.
public struct RenderSymbolMetrics: Sendable {
    /// The size of its image, with the space it keeps around.
    public let size: CGSize
    /// How far below the top of the image the line that letters next to it stand on is.
    public let baseline: Double
    /// Where the outline is in the image.
    public let ink: CGRect
    /// The room the outline takes by itself, in whole pixels, and how far below its top the baseline is.
    public let box: CGSize
    public let boxBaseline: Double
}

/// The symbols of the system, measured as they are drawn: those of SF Symbols on the Mac, and on Windows the icons of
/// its own font that take their place.
public enum RenderSymbols {
    /// The sizes of a system symbol on a screen of `scale` pixels per point, or `nil` when there is no such symbol.
    /// On Windows the icons have one weight of their own, so `weight` changes nothing there, and the outline fills
    /// the whole image.
    nonisolated public static func metrics(named name: String, pointSize: Double, weight: Double = 400,
                                           imageScale: RenderSymbolScale = .medium, scale: Double = 1) -> RenderSymbolMetrics? {
        #if os(macOS)
        return NativeMacRenderer.symbolMetrics(named: name, pointSize: pointSize, weight: weight, imageScale: imageScale, scale: scale)
        #elseif os(Windows)
        guard let found = WindowsSymbols.metrics(named: name, pointSize: pointSize, scale: imageScale) else { return nil }
        let size = CGSize(width: found.width, height: found.height)
        return RenderSymbolMetrics(size: size, baseline: found.baseline, ink: CGRect(origin: .zero, size: size),
                                   box: size, boxBaseline: found.baseline)
        #else
        return nil
        #endif
    }
}
