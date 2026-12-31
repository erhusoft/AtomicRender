import Foundation
#if os(macOS)
import class CoreGraphics.CGImage
import enum AtomicGraphics.MacImageDecoder
#endif

/// Images made of bytes, decoded as the renderer draws them: with ImageIO on the Mac and with the decoders of Windows
/// there. What is decoded is kept for later frames.
public enum RenderImages {
    /// The size in pixels of an image, once turned as it says, or `nil` when it cannot be decoded.
    ///
    /// On the Mac it answers for images made of bytes; the named ones and the symbols come from the images of AtomicKit.
    nonisolated public static func pixelSize(of source: RenderImage.Source) -> (width: Int, height: Int)? {
        #if os(macOS)
        guard case .encoded(let data) = source, let decoded = decoded(for: data) else { return nil }
        return (decoded.pixelWidth, decoded.pixelHeight)
        #elseif os(Windows)
        return WindowsRenderer.pixelSize(of: source)
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// The pixels of an image made of bytes, as `NativeMacRenderer` draws them.
    nonisolated public static func image(for data: Data) -> CGImage? {
        decoded(for: data)?.image
    }

    /// It lets go of them by itself when there is little memory left.
    private nonisolated(unsafe) static let cache = {
        let cache = NSCache<NSData, MacImageDecoder.DecodedImage>()
        // Room for what a window may show at once: those that do not fit are decoded for every frame.
        cache.totalCostLimit = Int(ProcessInfo.processInfo.physicalMemory / 32)
        return cache
    }()

    private nonisolated static func decoded(for data: Data) -> MacImageDecoder.DecodedImage? {
        let key = data as NSData
        if let found = cache.object(forKey: key) { return found }
        guard let decoded = MacImageDecoder.decode(data) else { return nil }
        cache.setObject(decoded, forKey: key, cost: decoded.image.bytesPerRow * decoded.image.height)
        return decoded
    }
    #endif
}
