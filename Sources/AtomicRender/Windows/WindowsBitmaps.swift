#if os(Windows)
import AtomicGraphics

extension RenderBitmap {
    /// The pixels of `image`, turned and mirrored from how they are stored to how they are seen, as Direct2D draws
    /// them. `orientation` is the one of EXIF, from 1 to 8.
    public convenience init(_ image: CGImage, orientation: Int = 1) {
        let (width, height) = (image.width, image.height)
        let stored = image._straightRGBA
        let isTurned = orientation >= 5 && orientation <= 8
        let (seenWidth, seenHeight) = isTurned ? (height, width) : (width, height)
        var seen = stored
        if orientation >= 2 && orientation <= 8 {
            seen = [UInt8](repeating: 0, count: stored.count)
            for y in 0..<seenHeight {
                for x in 0..<seenWidth {
                    // The stored pixel that is seen at (x, y), both from the top left.
                    let (u, v): (Int, Int) = switch orientation {
                    case 2: (width - 1 - x, y)
                    case 3: (width - 1 - x, height - 1 - y)
                    case 4: (x, height - 1 - y)
                    case 5: (y, x)
                    case 6: (y, height - 1 - x)
                    case 7: (width - 1 - y, height - 1 - x)
                    default: (width - 1 - y, x)
                    }
                    let (from, to) = ((v * width + u) * 4, (y * seenWidth + x) * 4)
                    for channel in 0..<4 { seen[to + channel] = stored[from + channel] }
                }
            }
        }
        self.init(native: D2DImage(pixels: seen, width: seenWidth, height: seenHeight) ?? D2DImage(pixels: [0, 0, 0, 0], width: 1, height: 1)!)
    }
}
#endif
