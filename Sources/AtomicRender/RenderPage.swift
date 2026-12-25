#if os(macOS)
import AppKit

/// A drawing made with Core Graphics in coordinates that grow downwards, without any transform to tell it.
///
/// It is drawn upside down in the bitmap, whose rows are then taken the other way around. The lengths that no transform
/// changes, as those of a shadow, are in points.
public final class RenderPage {
    public let context: CGContext
    private let bitmap: NSBitmapImageRep
    private let scale: Double

    /// A page of that size in points, with `scale` pixels to each. `transform` goes from what is drawn to the page.
    public init?(width: Double, height: Double, scale: Double, transform: RenderTransform) {
        let wide = (width * scale).rounded(.up), high = (height * scale).rounded(.up)
        guard scale > 0, wide >= 1, high >= 1, wide <= 16384, high <= 16384,
              let plain = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(wide), pixelsHigh: Int(high), bitsPerSample: 8,
                                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 32),
              let bitmap = plain.retagging(with: .sRGB) else { return nil }
        bitmap.size = NSSize(width: wide / scale, height: high / scale)
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext else { return nil }
        self.bitmap = bitmap
        self.context = context
        self.scale = scale
        context.concatenate(CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: transform.tx, ty: transform.ty))
        context.saveGState()
    }

    /// The pixels that were drawn and where they go in the page; `nil` when there are none.
    public func finish() -> (RenderBitmap, RenderRect)? {
        context.restoreGState()
        context.flush()
        guard let data = bitmap.bitmapData else { return nil }
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh, row = bitmap.bytesPerRow
        var left = width, right = -1, first = height, last = -1
        for y in 0..<height {
            let line = UnsafeRawPointer(data + y * row).assumingMemoryBound(to: UInt32.self)
            guard let start = (0..<width).first(where: { line[$0] != 0 }) else { continue }
            var end = width - 1
            while line[end] == 0 { end -= 1 }
            (left, right, first, last) = (min(left, start), max(right, end), min(first, y), y)
        }
        guard last >= 0 else { return nil }
        let wide = right - left + 1, high = last - first + 1
        var pixels = Data(count: wide * high * 4)
        pixels.withUnsafeMutableBytes { target in
            for y in 0..<high { memcpy(target.baseAddress! + y * wide * 4, data + (last - y) * row + left * 4, wide * 4) }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: wide, height: high, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: wide * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return (RenderBitmap(native: image), RenderRect(x: Double(left) / scale, y: Double(height - 1 - last) / scale,
                                                        width: Double(wide) / scale, height: Double(high) / scale))
    }
}
#endif
